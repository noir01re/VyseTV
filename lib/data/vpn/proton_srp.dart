import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

class ProtonSrpProofs {
  const ProtonSrpProofs({
    required this.clientEphemeralBase64,
    required this.clientProofBase64,
    required this.expectedServerProofBase64,
  });

  final String clientEphemeralBase64;
  final String clientProofBase64;
  final String expectedServerProofBase64;
}

class ProtonBcrypt {
  const ProtonBcrypt._();

  static const String _alphabet =
      './ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';

  static final Int8List _decodeTable = _buildDecodeTable();

  static const List<int> _magicCiphertext = <int>[
    0x4f727068, // "Orph"
    0x65616e42, // "eanB"
    0x65686f6c, // "ehol"
    0x64657253, // "derS"
    0x63727944, // "cryD"
    0x6f756274, // "oubt"
  ];

  // Initial Blowfish P-array (18 uint32) and S-boxes (4 x 256 uint32) from the
  // fractional hexadecimal digits of pi, computed once and cached.
  static final _BlowfishPiTables _piTables = _BlowfishPiTables.compute();

  static Int8List _buildDecodeTable() {
    final table = Int8List(128)..fillRange(0, 128, -1);
    for (var i = 0; i < _alphabet.length; i++) {
      table[_alphabet.codeUnitAt(i)] = i;
    }
    return table;
  }

  static String encodeBase64(Uint8List bytes) {
    final len = bytes.length;
    if (len == 0) return '';
    final out = StringBuffer();
    var off = 0;
    while (off < len) {
      var c1 = bytes[off++] & 0xff;
      out.write(_alphabet[(c1 >> 2) & 0x3f]);
      c1 = (c1 & 0x03) << 4;
      if (off >= len) {
        out.write(_alphabet[c1 & 0x3f]);
        break;
      }

      final c2 = bytes[off++] & 0xff;
      c1 |= (c2 >> 4) & 0x0f;
      out.write(_alphabet[c1 & 0x3f]);
      c1 = (c2 & 0x0f) << 2;
      if (off >= len) {
        out.write(_alphabet[c1 & 0x3f]);
        break;
      }

      final c3 = bytes[off++] & 0xff;
      c1 |= (c3 >> 6) & 0x03;
      out.write(_alphabet[c1 & 0x3f]);
      out.write(_alphabet[c3 & 0x3f]);
    }
    return out.toString();
  }

  static Uint8List _decodeBase64(String encoded, int maxBytes) {
    final out = Uint8List(maxBytes);
    var outOff = 0;
    var off = 0;
    final len = encoded.length;

    int decodeChar(int codeUnit) {
      if (codeUnit < 0 || codeUnit >= 128) {
        throw const FormatException('Invalid bcrypt base64 character');
      }
      final val = _decodeTable[codeUnit];
      if (val < 0) {
        throw const FormatException('Invalid bcrypt base64 character');
      }
      return val;
    }

    while (off < len - 1 && outOff < maxBytes) {
      final c1 = decodeChar(encoded.codeUnitAt(off++));
      final c2 = decodeChar(encoded.codeUnitAt(off++));
      out[outOff++] = ((c1 << 2) | ((c2 & 0x30) >> 4)) & 0xff;
      if (outOff >= maxBytes || off >= len) break;

      final c3 = decodeChar(encoded.codeUnitAt(off++));
      out[outOff++] = (((c2 & 0x0f) << 4) | ((c3 & 0x3c) >> 2)) & 0xff;
      if (outOff >= maxBytes || off >= len) break;

      final c4 = decodeChar(encoded.codeUnitAt(off++));
      out[outOff++] = (((c3 & 0x03) << 6) | c4) & 0xff;
    }

    if (outOff != maxBytes) {
      throw FormatException(
        'Expected $maxBytes decoded bcrypt bytes, got $outOff',
      );
    }
    return out;
  }

  static String hash(String password, String saltWithPrefix) {
    if (saltWithPrefix.length < 29 ||
        !saltWithPrefix.startsWith(r'$2') ||
        saltWithPrefix[3] != r'$' ||
        saltWithPrefix[6] != r'$') {
      throw const FormatException('Invalid bcrypt salt prefix');
    }

    final minor = saltWithPrefix[2];
    if (minor != 'a' && minor != 'b' && minor != 'y') {
      throw FormatException('Unsupported bcrypt version: \$2$minor\$');
    }

    final cost = int.tryParse(saltWithPrefix.substring(4, 6));
    if (cost == null || cost < 4 || cost > 31) {
      throw const FormatException('Invalid bcrypt cost factor');
    }

    final prefix = saltWithPrefix.substring(0, 29);
    final saltEncoded = saltWithPrefix.substring(7, 29);
    final saltBytes = _decodeBase64(saltEncoded, 16);

    final rawPw = utf8.encode(password);
    final truncatedLen = rawPw.length > 72 ? 72 : rawPw.length;
    // Append NUL terminator for $2a$/$2b$/$2y$ key wrapping; for 72-byte
    // passwords, the 72-byte P-array XOR uses indices 0..71 identically.
    final keyBytes = Uint8List(truncatedLen + 1);
    keyBytes.setRange(0, truncatedLen, rawPw);

    final p = Uint32List.fromList(_piTables.p);
    final s = Uint32List.fromList(_piTables.s);

    _eksKey(p, s, saltBytes, keyBytes);

    final rounds = 1 << cost;
    for (var i = 0; i < rounds; i++) {
      _expandKey(p, s, keyBytes);
      _expandKey(p, s, saltBytes);
    }

    final cdata = Uint32List.fromList(_magicCiphertext);
    for (var round = 0; round < 64; round++) {
      for (var i = 0; i < 6; i += 2) {
        _encipherInPlace(p, s, cdata, i);
      }
    }

    final hashBytes = Uint8List(23);
    for (var i = 0; i < 23; i++) {
      final word = cdata[i >> 2];
      final shift = 24 - ((i & 3) << 3);
      hashBytes[i] = (word >>> shift) & 0xff;
    }

    return '$prefix${encodeBase64(hashBytes)}';
  }

  static String hashPasswordV4(String password, String saltBase64) {
    final saltBytes = base64Decode(saltBase64.trim());
    if (saltBytes.length != 10) {
      throw FormatException(
        'Expected 10-byte SRP salt, got ${saltBytes.length} bytes',
      );
    }

    final salt16 = Uint8List(16);
    salt16.setRange(0, 10, saltBytes);
    salt16.setRange(10, 16, utf8.encode('proton'));

    final saltPrefix = '\$2y\$10\$${encodeBase64(salt16)}';
    return hash(password, saltPrefix);
  }

  static int _streamToWord(Uint8List data, int offset) {
    final len = data.length;
    var idx = offset;
    var word = 0;
    for (var i = 0; i < 4; i++) {
      word = ((word << 8) | data[idx]) & 0xffffffff;
      idx++;
      if (idx == len) idx = 0;
    }
    return word;
  }

  static void _xorKeyIntoP(Uint32List p, Uint8List key) {
    final len = key.length;
    var off = 0;
    for (var i = 0; i < 18; i++) {
      var word = 0;
      for (var b = 0; b < 4; b++) {
        word = ((word << 8) | key[off]) & 0xffffffff;
        off++;
        if (off == len) off = 0;
      }
      p[i] = (p[i] ^ word) & 0xffffffff;
    }
  }

  static int _f(Uint32List s, int x) {
    final a = (x >>> 24) & 0xff;
    final b = (x >>> 16) & 0xff;
    final c = (x >>> 8) & 0xff;
    final d = x & 0xff;
    var y = (s[a] + s[256 + b]) & 0xffffffff;
    y ^= s[512 + c];
    return (y + s[768 + d]) & 0xffffffff;
  }

  static void _encipherInPlace(Uint32List p, Uint32List s, Uint32List buf, int off) {
    var l = buf[off];
    var r = buf[off + 1];

    l ^= p[0];
    for (var i = 1; i <= 16; i += 2) {
      r ^= _f(s, l) ^ p[i];
      l ^= _f(s, r) ^ p[i + 1];
    }
    r ^= p[17];

    buf[off] = r & 0xffffffff;
    buf[off + 1] = l & 0xffffffff;
  }

  static void _eksKey(Uint32List p, Uint32List s, Uint8List salt, Uint8List key) {
    _xorKeyIntoP(p, key);

    final saltWords = Uint32List(4);
    saltWords[0] = _streamToWord(salt, 0);
    saltWords[1] = _streamToWord(salt, 4);
    saltWords[2] = _streamToWord(salt, 8);
    saltWords[3] = _streamToWord(salt, 12);

    final lr = Uint32List(2);
    var saltHalf = 0;

    for (var i = 0; i < 18; i += 2) {
      lr[0] ^= saltWords[saltHalf];
      lr[1] ^= saltWords[saltHalf + 1];
      saltHalf ^= 2;
      _encipherInPlace(p, s, lr, 0);
      p[i] = lr[0];
      p[i + 1] = lr[1];
    }

    for (var i = 0; i < 1024; i += 2) {
      lr[0] ^= saltWords[saltHalf];
      lr[1] ^= saltWords[saltHalf + 1];
      saltHalf ^= 2;
      _encipherInPlace(p, s, lr, 0);
      s[i] = lr[0];
      s[i + 1] = lr[1];
    }
  }

  static void _expandKey(Uint32List p, Uint32List s, Uint8List data) {
    _xorKeyIntoP(p, data);

    final lr = Uint32List(2);
    for (var i = 0; i < 18; i += 2) {
      _encipherInPlace(p, s, lr, 0);
      p[i] = lr[0];
      p[i + 1] = lr[1];
    }
    for (var i = 0; i < 1024; i += 2) {
      _encipherInPlace(p, s, lr, 0);
      s[i] = lr[0];
      s[i + 1] = lr[1];
    }
  }
}

class _BlowfishPiTables {
  const _BlowfishPiTables(this.p, this.s);

  final Uint32List p;
  final Uint32List s;

  static _BlowfishPiTables compute() {
    // 18 P-words + 1024 S-words = 1042 32-bit words = 33,344 fractional bits of pi.
    // Compute with 128 guard bits using Machin's formula:
    // pi = 16 * atan(1/5) - 4 * atan(1/239).
    const totalWords = 18 + 1024;
    const guardBits = 128;
    const precisionBits = totalWords * 32 + guardBits;
    final scale = BigInt.one << precisionBits;

    BigInt atanInv(int x) {
      final bx = BigInt.from(x);
      final bx2 = BigInt.from(x * x);
      var term = scale ~/ bx;
      var sum = term;
      var k = 3;
      var subtract = true;
      while (term > BigInt.zero) {
        term = term ~/ bx2;
        if (term == BigInt.zero) break;
        final contribution = term ~/ BigInt.from(k);
        if (contribution == BigInt.zero) break;
        if (subtract) {
          sum -= contribution;
        } else {
          sum += contribution;
        }
        subtract = !subtract;
        k += 2;
      }
      return sum;
    }

    final piScaled =
        BigInt.from(16) * atanInv(5) - BigInt.from(4) * atanInv(239);
    final frac = piScaled - (BigInt.from(3) << precisionBits);

    // Drop guard bits so the top 33,344 bits are exact words 0..1041.
    final exactBits = frac >> guardBits;
    final hex = exactBits.toRadixString(16).padLeft(totalWords * 8, '0');

    final p = Uint32List(18);
    for (var i = 0; i < 18; i++) {
      p[i] = int.parse(hex.substring(i * 8, (i + 1) * 8), radix: 16);
    }

    final s = Uint32List(1024);
    for (var i = 0; i < 1024; i++) {
      final start = (18 + i) * 8;
      s[i] = int.parse(hex.substring(start, start + 8), radix: 16);
    }

    return _BlowfishPiTables(p, s);
  }
}

class ProtonSrp {
  const ProtonSrp._();

  static const int bitLength = 2048;
  static const int byteLength = 256;

  static const String _pgpSignedHeader = '-----BEGIN PGP SIGNED MESSAGE-----';
  static const String _pgpSignatureHeader = '-----BEGIN PGP SIGNATURE-----';

  static Uint8List extractModulusBytes(String clearsignedModulus) {
    final normalized = clearsignedModulus.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final hasSignedHeader = normalized.contains(_pgpSignedHeader);
    final hasSigHeader = normalized.contains(_pgpSignatureHeader);

    String base64Body;
    if (hasSignedHeader) {
      if (!hasSigHeader) {
        throw const FormatException(
          'Malformed PGP clearsigned modulus: missing signature section',
        );
      }
      final lines = normalized.split('\n');
      var idx = 0;
      while (idx < lines.length && lines[idx].trim() != _pgpSignedHeader) {
        idx++;
      }
      idx++; // move past BEGIN PGP SIGNED MESSAGE
      // Skip armor headers until first blank line.
      while (idx < lines.length && lines[idx].trim().isNotEmpty) {
        idx++;
      }
      if (idx >= lines.length) {
        throw const FormatException(
          'Malformed PGP clearsigned modulus: missing blank line after headers',
        );
      }
      idx++; // move past blank line
      final bodyBuffer = StringBuffer();
      var foundSignature = false;
      while (idx < lines.length) {
        final line = lines[idx];
        if (line.trim() == _pgpSignatureHeader) {
          foundSignature = true;
          break;
        }
        // Handle RFC 4880 dash-escaping if present.
        final unescaped = line.startsWith('- ') ? line.substring(2) : line;
        bodyBuffer.write(unescaped.trim());
        idx++;
      }
      if (!foundSignature) {
        throw const FormatException(
          'Malformed PGP clearsigned modulus: missing signature boundary',
        );
      }
      base64Body = bodyBuffer.toString();
    } else if (hasSigHeader) {
      throw const FormatException(
        'Malformed PGP clearsigned modulus: signature without signed header',
      );
    } else {
      base64Body = normalized.replaceAll(RegExp(r'\s+'), '');
    }

    if (base64Body.isEmpty) {
      throw const FormatException('Empty SRP modulus');
    }

    final Uint8List modulusBytes;
    try {
      modulusBytes = base64Decode(base64Body);
    } on FormatException catch (e) {
      throw FormatException('Invalid base64 SRP modulus: ${e.message}');
    }

    if (modulusBytes.length != byteLength) {
      throw FormatException(
        'Invalid SRP modulus length: expected $byteLength bytes, got ${modulusBytes.length}',
      );
    }

    final n = uintFromLittleEndian(modulusBytes);
    if (n.bitLength != bitLength) {
      throw FormatException(
        'Invalid SRP modulus bit length: expected $bitLength, got ${n.bitLength}',
      );
    }

    if (n % BigInt.from(8) != BigInt.from(3)) {
      throw const FormatException(
        'Invalid SRP modulus: N mod 8 must equal 3 for generator g = 2',
      );
    }

    final nMinusOne = n - BigInt.one;
    if (BigInt.two.modPow(nMinusOne >> 1, n) != nMinusOne) {
      throw const FormatException(
        'Invalid SRP modulus: failed Euler criterion 2^((N-1)/2) mod N == N - 1',
      );
    }

    return modulusBytes;
  }

  static Uint8List expandHash(Uint8List data) {
    final input = Uint8List(data.length + 1);
    input.setRange(0, data.length, data);

    final out = Uint8List(256);
    for (var i = 0; i < 4; i++) {
      input[data.length] = i;
      final digest = sha512.convert(input).bytes;
      out.setRange(i * 64, (i + 1) * 64, digest);
    }
    return out;
  }

  static BigInt uintFromLittleEndian(Uint8List bytes) {
    if (bytes.isEmpty) return BigInt.zero;
    final hex = StringBuffer();
    for (var i = bytes.length - 1; i >= 0; i--) {
      final b = bytes[i];
      if (b < 16) hex.write('0');
      hex.write(b.toRadixString(16));
    }
    return BigInt.parse(hex.toString(), radix: 16);
  }

  static Uint8List uintToLittleEndian(BigInt value, int length) {
    if (value.isNegative) {
      throw ArgumentError.value(value, 'value', 'Must be non-negative');
    }
    if (length < 0) {
      throw ArgumentError.value(length, 'length', 'Must be non-negative');
    }

    final out = Uint8List(length);
    var v = value;
    final mask = BigInt.from(0xff);
    for (var i = 0; i < length; i++) {
      out[i] = (v & mask).toInt();
      v = v >> 8;
    }
    if (v != BigInt.zero) {
      throw ArgumentError('Value does not fit in $length bytes');
    }
    return out;
  }

  static ProtonSrpProofs generateProofs({
    required String password,
    required String saltBase64,
    required String clearsignedModulus,
    required String serverEphemeralBase64,
    int version = 4,
    BigInt? clientSecretOverride,
  }) {
    if (version != 4 && version != 3) {
      throw UnsupportedError('Unsupported SRP version: $version');
    }

    final modulusBytes = extractModulusBytes(clearsignedModulus);
    final n = uintFromLittleEndian(modulusBytes);
    final nMinusOne = n - BigInt.one;
    final g = BigInt.two;
    final gBytes = uintToLittleEndian(g, byteLength);

    final Uint8List rawB;
    try {
      rawB = base64Decode(serverEphemeralBase64.trim());
    } on FormatException catch (e) {
      throw FormatException('Invalid base64 server ephemeral: ${e.message}');
    }
    if (rawB.isEmpty || rawB.length > byteLength) {
      throw FormatException(
        'Invalid server ephemeral length: ${rawB.length} bytes',
      );
    }

    final b = uintFromLittleEndian(rawB);
    if (b <= BigInt.one || b >= nMinusOne) {
      throw const FormatException(
        'Invalid server ephemeral B: must satisfy 1 < B < N - 1',
      );
    }
    final bBytes = uintToLittleEndian(b, byteLength);

    final bcryptHash = ProtonBcrypt.hashPasswordV4(password, saltBase64);
    final bcryptBytes = Uint8List.fromList(ascii.encode(bcryptHash));
    final hashedPassword = expandHash(_concat2(bcryptBytes, modulusBytes));
    final x = uintFromLittleEndian(hashedPassword);

    final k = uintFromLittleEndian(expandHash(_concat2(gBytes, modulusBytes))) % n;
    if (k <= BigInt.one || k >= nMinusOne) {
      throw const FormatException(
        'Invalid SRP multiplier k: must satisfy 1 < k < N - 1',
      );
    }

    final minA = BigInt.from(4096);
    late BigInt a;
    late Uint8List aBytes;
    late BigInt u;

    if (clientSecretOverride != null) {
      if (clientSecretOverride <= minA || clientSecretOverride >= nMinusOne) {
        throw ArgumentError.value(
          clientSecretOverride,
          'clientSecretOverride',
          'Must satisfy 4096 < a < N - 1',
        );
      }
      a = clientSecretOverride;
      final aPub = g.modPow(a, n);
      aBytes = uintToLittleEndian(aPub, byteLength);
      u = uintFromLittleEndian(expandHash(_concat2(aBytes, bBytes)));
      if (u == BigInt.zero) {
        throw StateError('SRP scrambling parameter u is zero');
      }
    } else {
      final rng = Random.secure();
      var found = false;
      for (var attempt = 0; attempt < 64; attempt++) {
        a = _randomClientSecret(rng, minA, nMinusOne);
        final aPub = g.modPow(a, n);
        aBytes = uintToLittleEndian(aPub, byteLength);
        u = uintFromLittleEndian(expandHash(_concat2(aBytes, bBytes)));
        if (u != BigInt.zero) {
          found = true;
          break;
        }
      }
      if (!found) {
        throw StateError('Failed to generate non-zero SRP scrambling parameter u');
      }
    }

    final verifier = g.modPow(x, n);
    final kv = (k * verifier) % n;
    var base = (b - kv) % n;
    if (base.isNegative) base += n;

    final exp = (((u * x) % nMinusOne) + a) % nMinusOne;
    final s = base.modPow(exp, n);
    final sBytes = uintToLittleEndian(s, byteLength);

    final m1 = expandHash(_concat3(aBytes, bBytes, sBytes));
    final m2 = expandHash(_concat3(aBytes, m1, sBytes));

    return ProtonSrpProofs(
      clientEphemeralBase64: base64Encode(aBytes),
      clientProofBase64: base64Encode(m1),
      expectedServerProofBase64: base64Encode(m2),
    );
  }

  static bool verifyServerProof(
    String serverProofBase64,
    String expectedServerProofBase64,
  ) {
    final Uint8List actual;
    final Uint8List expected;
    try {
      actual = base64Decode(serverProofBase64.trim());
      expected = base64Decode(expectedServerProofBase64.trim());
    } on FormatException {
      return false;
    }

    if (actual.isEmpty || actual.length != expected.length) {
      return false;
    }

    var diff = 0;
    for (var i = 0; i < actual.length; i++) {
      diff |= actual[i] ^ expected[i];
    }
    return diff == 0;
  }

  static BigInt _randomClientSecret(Random rng, BigInt minExclusive, BigInt maxExclusive) {
    final buf = Uint8List(byteLength);
    while (true) {
      for (var i = 0; i < byteLength; i++) {
        buf[i] = rng.nextInt(256);
      }
      final candidate = uintFromLittleEndian(buf);
      if (candidate > minExclusive && candidate < maxExclusive) {
        return candidate;
      }
    }
  }

  static Uint8List _concat2(Uint8List a, Uint8List b) {
    final out = Uint8List(a.length + b.length);
    out.setRange(0, a.length, a);
    out.setRange(a.length, out.length, b);
    return out;
  }

  static Uint8List _concat3(Uint8List a, Uint8List b, Uint8List c) {
    final out = Uint8List(a.length + b.length + c.length);
    out.setRange(0, a.length, a);
    out.setRange(a.length, a.length + b.length, b);
    out.setRange(a.length + b.length, out.length, c);
    return out;
  }
}
