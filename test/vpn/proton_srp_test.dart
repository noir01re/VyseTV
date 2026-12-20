import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_srp.dart';

const String _goSrpModulusBody =
    'W2z5HBi8RvsfYzZTS7qBaUxxPhsfHJFZpu3Kd6s1JafNrCCH9rfvPLrfuqocxWPg'
    'WDH2R8neK7PkNvjxto9TStuY5z7jAzWRvFWN9cQhAKkdWgy0JY6ywVn22+HFpF4c'
    'YesHrqFIKUPDMSSIlWjBVmEJZ/MusD44ZT29xcPrOqeZvwtCffKtGAIjLYPZIEbZ'
    'KnDM1Dm3q2K/xS5h+xdhjnndhsrkwm9U9oyA2wxzSXFL+pdfj2fOdRwuR5nW0J2N'
    'Frq3kJjkRmpO/Genq1UW+TEknIWAb6VzJJJA244K/H8cnSx2+nSNZO3bbo6Ys228'
    'ruV9A8m6DhxmS+bihN3ttQ==';

String _wrapClearsigned(String body, {String newline = '\n'}) {
  final lines = <String>[
    '-----BEGIN PGP SIGNED MESSAGE-----',
    'Hash: SHA256',
    '',
    for (var i = 0; i < body.length; i += 64)
      body.substring(i, i + 64 > body.length ? body.length : i + 64),
    '-----BEGIN PGP SIGNATURE-----',
    'Version: ProtonMail',
    '',
    'wsBcBAABCAAQBQJmockSignatureLineHere==',
    '-----END PGP SIGNATURE-----',
  ];
  return lines.join(newline);
}

Uint8List _concat(List<Uint8List> parts) {
  final total = parts.fold<int>(0, (sum, p) => sum + p.length);
  final out = Uint8List(total);
  var off = 0;
  for (final p in parts) {
    out.setRange(off, off + p.length, p);
    off += p.length;
  }
  return out;
}

String _makeJwtWithExp(int expUnixSeconds) {
  final header = base64Url.encode(utf8.encode('{"alg":"HS256","typ":"JWT"}')).replaceAll('=', '');
  final payload = base64Url.encode(utf8.encode('{"exp":$expUnixSeconds,"sub":"vpn"}')).replaceAll('=', '');
  return '$header.$payload.sigpart';
}

Uint8List _buildBinaryStatus(List<({int flags, int load, double capacity})> records, {int version = 0x01000000}) {
  final bytes = Uint8List(4 + records.length * 6);
  final view = ByteData.sublistView(bytes);
  view.setUint32(0, version, Endian.big);
  for (var i = 0; i < records.length; i++) {
    final off = 4 + i * 6;
    view.setUint8(off, records[i].flags);
    view.setUint8(off + 1, records[i].load);
    view.setFloat32(off + 2, records[i].capacity, Endian.little);
  }
  return bytes;
}

void main() {
  group('ProtonBcrypt', () {
    test('matches verified ProtonMail/go-srp test vector', () {
      const salt = r'$2y$10$PTTsDBs/mlLnSk6VmtFghe';
      const expected =
          r'$2y$10$PTTsDBs/mlLnSk6VmtFgheNSiK/lSwtJsrBLLDK3kZYI7193nInqy';
      final actual = ProtonBcrypt.hash('test!!!', salt);
      expect(actual, expected);
      expect(actual.length, 60);
    });

    test('supports \$2a\$ and \$2b\$ prefixes and preserves exact prefix', () {
      const salt2a = r'$2a$04$abcdefghijklmnopqrstuu';
      const salt2b = r'$2b$04$abcdefghijklmnopqrstuu';
      const salt2y = r'$2y$04$abcdefghijklmnopqrstuu';

      final h2a = ProtonBcrypt.hash('correct horse battery staple', salt2a);
      final h2b = ProtonBcrypt.hash('correct horse battery staple', salt2b);
      final h2y = ProtonBcrypt.hash('correct horse battery staple', salt2y);

      expect(h2a.startsWith(salt2a), isTrue);
      expect(h2b.startsWith(salt2b), isTrue);
      expect(h2y.startsWith(salt2y), isTrue);
      expect(h2a.length, 60);
      expect(h2a.substring(29), h2b.substring(29));
      expect(h2b.substring(29), h2y.substring(29));
    });

    test('matches OpenBSD standard bcrypt test vectors', () {
      expect(
        ProtonBcrypt.hash('', r'$2a$06$DCq7YPn5Rq63x1Lad4cll.'),
        r'$2a$06$DCq7YPn5Rq63x1Lad4cll.TV4S6ytwfsfvkgY8jIucDrjc8deX1s.',
      );
      expect(
        ProtonBcrypt.hash('a', r'$2a$06$m0CrhHm10qJ3lXRY.5zDGO'),
        r'$2a$06$m0CrhHm10qJ3lXRY.5zDGO3rS2KdeeWLuGmsfGlMfOxih58VYVfxe',
      );
      expect(
        ProtonBcrypt.hash('abc', r'$2a$06$If6bvum7DFjUnE9p2uDeDu'),
        r'$2a$06$If6bvum7DFjUnE9p2uDeDu0YHzrHM6tf.iqN8.yx.jNN1ILEf7h0i',
      );
      expect(
        ProtonBcrypt.hash('abcdefghijklmnopqrstuvwxyz', r'$2a$06$.rCVZVOThsIa97pEDOxvGu'),
        r'$2a$06$.rCVZVOThsIa97pEDOxvGuRRgzG64bvtJ0938xuqzv18d3ZpQhstC',
      );
      expect(
        ProtonBcrypt.hash('~!@#\$%^&*()      ~!@#\$%^&*()PNBFRD', r'$2a$06$fPIsBO8qRqkjj273rfaOI.'),
        r'$2a$06$fPIsBO8qRqkjj273rfaOI.HtSV9jLDpTbZn782DC6/t7qT67P6FfO',
      );
    });

    test('truncates passwords longer than 72 UTF-8 bytes identically to 72-byte prefix', () {
      const salt = r'$2y$04$PTTsDBs/mlLnSk6VmtFghe';
      final pw72 = 'A' * 72;
      final pw80 = '${'A' * 72}12345678';
      expect(ProtonBcrypt.hash(pw72, salt), ProtonBcrypt.hash(pw80, salt));
    });

    test('encodeBase64 encodes 16-byte salt to 22 bcrypt chars without padding', () {
      final salt16 = Uint8List.fromList([
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9,
        ...utf8.encode('proton'),
      ]);
      final encoded = ProtonBcrypt.encodeBase64(salt16);
      expect(encoded.length, 22);
      expect(encoded.contains('='), isFalse);
    });

    test('hashPasswordV4 appends utf8(proton) to 10-byte salt with \$2y\$10\$', () {
      final salt10 = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
      final saltB64 = base64Encode(salt10);
      final expectedSalt16 = Uint8List.fromList([...salt10, ...utf8.encode('proton')]);
      final expectedPrefix = '\$2y\$10\$${ProtonBcrypt.encodeBase64(expectedSalt16)}';

      final result = ProtonBcrypt.hashPasswordV4('hunter2', saltB64);
      expect(result.length, 60);
      expect(result.startsWith(expectedPrefix), isTrue);
      expect(result, ProtonBcrypt.hash('hunter2', expectedPrefix));
    });

    test('rejects invalid salt prefix or non-10-byte SRP salt', () {
      expect(() => ProtonBcrypt.hash('pw', r'$2z$10$PTTsDBs/mlLnSk6VmtFghe'), throwsFormatException);
      expect(() => ProtonBcrypt.hash('pw', r'$2y$03$PTTsDBs/mlLnSk6VmtFghe'), throwsFormatException);
      expect(() => ProtonBcrypt.hashPasswordV4('pw', base64Encode([1, 2, 3])), throwsFormatException);
    });
  });

  group('ProtonSrp primitives', () {
    test('uintFromLittleEndian / uintToLittleEndian round-trip and byte order', () {
      final val = BigInt.parse('0x0102030405060708');
      final le = ProtonSrp.uintToLittleEndian(val, 16);
      expect(le.sublist(0, 8), [0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01]);
      expect(le.sublist(8), List<int>.filled(8, 0));
      expect(ProtonSrp.uintFromLittleEndian(le), val);

      final twoLe = ProtonSrp.uintToLittleEndian(BigInt.two, ProtonSrp.byteLength);
      expect(twoLe.length, 256);
      expect(twoLe[0], 2);
      expect(twoLe.sublist(1).every((b) => b == 0), isTrue);
      expect(ProtonSrp.uintFromLittleEndian(twoLe), BigInt.two);
    });

    test('extractModulusBytes parses PGP clearsigned modulus with LF and CRLF', () {
      final lfBytes = ProtonSrp.extractModulusBytes(_wrapClearsigned(_goSrpModulusBody, newline: '\n'));
      final crlfBytes = ProtonSrp.extractModulusBytes(_wrapClearsigned(_goSrpModulusBody, newline: '\r\n'));

      expect(lfBytes.length, 256);
      expect(lfBytes, crlfBytes);
      expect(base64Encode(lfBytes), _goSrpModulusBody);

      final n = ProtonSrp.uintFromLittleEndian(lfBytes);
      expect(n.bitLength, 2048);
      expect(n % BigInt.from(8), BigInt.from(3));
      expect(BigInt.two.modPow((n - BigInt.one) >> 1, n), n - BigInt.one);
    });

    test('extractModulusBytes rejects invalid modulus and broken armor', () {
      expect(
        () => ProtonSrp.extractModulusBytes('-----BEGIN PGP SIGNED MESSAGE-----\n\nabc'),
        throwsFormatException,
      );
      expect(
        () => ProtonSrp.extractModulusBytes(base64Encode(Uint8List(128))),
        throwsFormatException,
      );
      // 256 bytes with MSB set so bitLength==2048, but even (N % 8 != 3)
      final evenBytes = Uint8List(256)..[255] = 0x80;
      expect(
        () => ProtonSrp.extractModulusBytes(_wrapClearsigned(base64Encode(evenBytes))),
        throwsFormatException,
      );
    });

    test('expandHash produces 256 bytes deterministically', () {
      final data = Uint8List.fromList(utf8.encode('proton-srp'));
      final h1 = ProtonSrp.expandHash(data);
      final h2 = ProtonSrp.expandHash(data);
      expect(h1.length, 256);
      expect(h1, h2);
      expect(h1.sublist(0, 64), isNot(equals(h1.sublist(64, 128))));
    });
  });

  group('ProtonSrp full SRP-6a v4 client + mock server round-trip', () {
    test('client and mock server derive identical S, M1, and M2', () {
      const password = 'super-secret-proton-password!42';
      final salt10 = Uint8List.fromList([0x3d, 0x34, 0xec, 0x0c, 0x1b, 0x3f, 0x9a, 0x52, 0xde, 0x71]);
      final saltBase64 = base64Encode(salt10);
      final clearsignedModulus = _wrapClearsigned(_goSrpModulusBody);

      // Mock server setup per go-srp specification
      final modulusBytes = ProtonSrp.extractModulusBytes(clearsignedModulus);
      final n = ProtonSrp.uintFromLittleEndian(modulusBytes);
      final g = BigInt.two;
      final gBytes = ProtonSrp.uintToLittleEndian(g, ProtonSrp.byteLength);

      // Server stores verifier v = g^x mod N (derived from password during registration)
      final bcryptHash = ProtonBcrypt.hashPasswordV4(password, saltBase64);
      final x = ProtonSrp.uintFromLittleEndian(
        ProtonSrp.expandHash(_concat([Uint8List.fromList(ascii.encode(bcryptHash)), modulusBytes])),
      );
      final v = g.modPow(x, n);

      // Server computes k = H(g || N) mod N, picks secret b, sends B = (k*v + g^b) mod N
      final k = ProtonSrp.uintFromLittleEndian(
            ProtonSrp.expandHash(_concat([gBytes, modulusBytes])),
          ) %
          n;
      final serverSecret = BigInt.parse(
        '0x9f12a4c788e13b05d2f6a09471c3e5b8a014d9f62c8e7b31a5d409c8e7f61235',
      );
      final bPub = (k * v + g.modPow(serverSecret, n)) % n;
      final bBytes = ProtonSrp.uintToLittleEndian(bPub, ProtonSrp.byteLength);
      final serverEphemeralBase64 = base64Encode(bBytes);

      // Client generates proofs using deterministic clientSecretOverride
      final clientSecret = BigInt.parse(
        '0x7b45c9d2e810fa36549c2b87d1e6f0a3c4859b2d7e1f60a4c8d3e9f1b2a4c6d7',
      );
      final proofs = ProtonSrp.generateProofs(
        password: password,
        saltBase64: saltBase64,
        clearsignedModulus: clearsignedModulus,
        serverEphemeralBase64: serverEphemeralBase64,
        version: 4,
        clientSecretOverride: clientSecret,
      );

      // Mock server verifies client proof M1 and produces server proof M2
      final aBytes = base64Decode(proofs.clientEphemeralBase64);
      expect(aBytes.length, 256);
      final aPub = ProtonSrp.uintFromLittleEndian(aBytes);
      expect(aPub, g.modPow(clientSecret, n));

      final u = ProtonSrp.uintFromLittleEndian(
        ProtonSrp.expandHash(_concat([aBytes, bBytes])),
      );
      // Server shared secret: S_server = (A * v^u)^b mod N
      final sServer = ((aPub * v.modPow(u, n)) % n).modPow(serverSecret, n);
      final sServerBytes = ProtonSrp.uintToLittleEndian(sServer, ProtonSrp.byteLength);

      final m1Server = ProtonSrp.expandHash(_concat([aBytes, bBytes, sServerBytes]));
      final m2Server = ProtonSrp.expandHash(_concat([aBytes, m1Server, sServerBytes]));

      expect(proofs.clientProofBase64, base64Encode(m1Server));
      expect(proofs.expectedServerProofBase64, base64Encode(m2Server));
      expect(
        ProtonSrp.verifyServerProof(base64Encode(m2Server), proofs.expectedServerProofBase64),
        isTrue,
      );

      // Tampering a single bit in M2 must fail verification
      final tamperedM2 = Uint8List.fromList(m2Server)..[10] ^= 0x01;
      expect(
        ProtonSrp.verifyServerProof(base64Encode(tamperedM2), proofs.expectedServerProofBase64),
        isFalse,
      );

      // Wrong password must NOT match M1
      final wrongProofs = ProtonSrp.generateProofs(
        password: 'wrong-password',
        saltBase64: saltBase64,
        clearsignedModulus: clearsignedModulus,
        serverEphemeralBase64: serverEphemeralBase64,
        clientSecretOverride: clientSecret,
      );
      expect(wrongProofs.clientProofBase64, isNot(equals(base64Encode(m1Server))));
    });

    test('generateProofs works with random client secret and rejects invalid B / version / override', () {
      final saltBase64 = base64Encode(List<int>.generate(10, (i) => i + 1));
      final clearsignedModulus = _wrapClearsigned(_goSrpModulusBody);
      final validB = base64Encode(ProtonSrp.uintToLittleEndian(BigInt.from(1234567), 256));

      final p1 = ProtonSrp.generateProofs(
        password: 'pw',
        saltBase64: saltBase64,
        clearsignedModulus: clearsignedModulus,
        serverEphemeralBase64: validB,
      );
      final p2 = ProtonSrp.generateProofs(
        password: 'pw',
        saltBase64: saltBase64,
        clearsignedModulus: clearsignedModulus,
        serverEphemeralBase64: validB,
      );
      expect(p1.clientEphemeralBase64, isNot(equals(p2.clientEphemeralBase64)));

      // B == 1 must be rejected
      final badB = base64Encode(ProtonSrp.uintToLittleEndian(BigInt.one, 256));
      expect(
        () => ProtonSrp.generateProofs(
          password: 'pw',
          saltBase64: saltBase64,
          clearsignedModulus: clearsignedModulus,
          serverEphemeralBase64: badB,
        ),
        throwsFormatException,
      );

      // Unsupported version
      expect(
        () => ProtonSrp.generateProofs(
          password: 'pw',
          saltBase64: saltBase64,
          clearsignedModulus: clearsignedModulus,
          serverEphemeralBase64: validB,
          version: 2,
        ),
        throwsUnsupportedError,
      );

      // clientSecretOverride <= 4096 must be rejected
      expect(
        () => ProtonSrp.generateProofs(
          password: 'pw',
          saltBase64: saltBase64,
          clearsignedModulus: clearsignedModulus,
          serverEphemeralBase64: validB,
          clientSecretOverride: BigInt.from(4096),
        ),
        throwsArgumentError,
      );
    });
  });

  group('Proton models', () {
    test('ProtonSession parses Scopes list, Scope string, 2FA, ExpiresIn, and JSON round-trip', () {
      final now = DateTime.utc(2026, 12, 20, 12, 0, 0);

      final s1 = ProtonSession.fromAuthResponse(
        {
          'UID': 'uid-1',
          'AccessToken': 'atk-1',
          'RefreshToken': 'rtk-1',
          'UserID': 'usr-1',
          'Scopes': ['full', 'twofactor'],
          'TwoFactor': 0,
          'ExpiresIn': 3600,
        },
        username: 'alice',
        now: now,
      );
      expect(s1.requiresTwoFactor, isTrue);
      expect(s1.expiresAt, DateTime.utc(2026, 12, 20, 13, 0, 0));
      expect(s1.expiresWithin(const Duration(minutes: 59), now: now), isFalse);
      expect(s1.expiresWithin(const Duration(minutes: 60), now: now), isTrue);

      final roundTripped = ProtonSession.fromJson(s1.toJson());
      expect(roundTripped.uid, s1.uid);
      expect(roundTripped.accessToken, s1.accessToken);
      expect(roundTripped.refreshToken, s1.refreshToken);
      expect(roundTripped.scopes, s1.scopes);
      expect(roundTripped.username, 'alice');
      expect(roundTripped.expiresAt, s1.expiresAt);

      final s2 = ProtonSession.fromAuthResponse(
        {
          'UID': 'uid-2',
          'AccessToken': 'atk-2',
          'RefreshToken': 'rtk-2',
          'UserID': 'usr-2',
          'Scope': 'full vpn',
          '2FA': {'Enabled': 1},
        },
        now: now,
      );
      expect(s2.scopes, ['full', 'vpn']);
      expect(s2.twoFactorEnabled, isTrue);
      expect(s2.requiresTwoFactor, isTrue);

      final cleared = s2.copyWith(twoFactorEnabled: false);
      expect(cleared.requiresTwoFactor, isFalse);
    });

    test('ProtonUserVpn parses vpn/v2 response and free/paid tiers', () {
      final paid = ProtonUserVpn.fromVpnV2Response({
        'VPN': {
          'MaxTier': 2,
          'PlanName': 'vpn2024',
          'Status': 1,
          'MaxConnect': 10,
          'BrowserExtension': true,
        },
      });
      expect(paid.isPaid, isTrue);
      expect(paid.isFree, isFalse);
      expect(paid.browserExtension, isTrue);
      expect(ProtonUserVpn.fromJson(paid.toJson()).planName, 'vpn2024');

      final free = ProtonUserVpn.fromVpnV2Response({'VPN': <String, dynamic>{}});
      expect(free.maxTier, 0);
      expect(free.planName, 'free');
      expect(free.maxConnect, 1);
      expect(free.browserExtension, isFalse);
      expect(free.isFree, isTrue);
    });

    test('ProtonProxyCredentials headers and JWT exp clamping', () {
      final now = DateTime.utc(2026, 12, 20, 12, 0, 0);
      final nowUnix = now.millisecondsSinceEpoch ~/ 1000;

      // JWT exp sooner than now + Expire => use jwtExp
      final credsEarlier = ProtonProxyCredentials.fromTokenResponse(
        {
          'Username': _makeJwtWithExp(nowUnix + 600),
          'Password': 'secret',
          'Expire': 1200,
        },
        now: now,
      );
      expect(credsEarlier.expiresAt, now.add(const Duration(seconds: 600)));
      expect(credsEarlier.durationSeconds, 1200);
      expect(
        credsEarlier.basicAuthHeader,
        'Basic ${base64Encode(utf8.encode('${credsEarlier.username}:secret'))}',
      );
      expect(credsEarlier.prewarmAuthHeader, '${credsEarlier.username}.secret');
      expect(credsEarlier.expiresWithin(const Duration(seconds: 600), now: now), isTrue);
      expect(credsEarlier.expiresWithin(const Duration(seconds: 599), now: now), isFalse);

      // JWT exp later than now + Expire => use now + Expire
      final credsLater = ProtonProxyCredentials.fromTokenResponse(
        {
          'Username': _makeJwtWithExp(nowUnix + 5000),
          'Password': 'p',
          'Expire': 1200,
        },
        now: now,
      );
      expect(credsLater.expiresAt, now.add(const Duration(seconds: 1200)));

      // JWT exp <= now => ignore jwtExp and use now + default 1200
      final credsPastJwt = ProtonProxyCredentials.fromTokenResponse(
        {
          'Username': _makeJwtWithExp(nowUnix - 10),
          'Password': 'p',
        },
        now: now,
      );
      expect(credsPastJwt.expiresAt, now.add(const Duration(seconds: 1200)));
      expect(credsPastJwt.durationSeconds, 1200);
    });

    test('ProtonLogicalServer proxyHost, proxyPort rules, and v1/v2 parsing', () {
      // Standard server with label '3' => port 4446
      final sLabel3 = ProtonLogicalServer.fromJson({
        'ID': 'id-1',
        'Name': 'NL#1',
        'Domain': 'nl-01.protonvpn.net',
        'EntryCountry': 'NL',
        'ExitCountry': 'NL',
        'City': 'Amsterdam',
        'Tier': 2,
        'Features': ProtonFeatureFlags.p2p | ProtonFeatureFlags.streaming,
        'StatusReference': {'Index': 0},
        'Servers': [
          {
            'Domain': 'node-offline.protonvpn.net',
            'EntryIP': '1.1.1.1',
            'ExitIP': '1.1.1.2',
            'Label': '9',
            'Status': 0,
          },
          {
            'Domain': 'node-nl-01.protonvpn.net',
            'EntryIP': '2.2.2.1',
            'ExitIP': '2.2.2.2',
            'Label': '3',
            'Status': 1,
          },
        ],
      });
      expect(sLabel3.status, 1); // v2 default
      expect(sLabel3.statusIndex, 0);
      expect(sLabel3.isP2P, isTrue);
      expect(sLabel3.isStreaming, isTrue);
      expect(sLabel3.isSecureCore, isFalse);
      expect(sLabel3.isOnline, isTrue);
      expect(sLabel3.primaryServer?.domain, 'node-nl-01.protonvpn.net');
      expect(sLabel3.proxyHost, 'node-nl-01.protonvpn.net');
      expect(sLabel3.proxyPort, 4446);

      // Secure Core always uses port 443 regardless of label
      final secureCore = ProtonLogicalServer.fromJson({
        'ID': 'sc-1',
        'Name': 'CH-US#1',
        'Domain': 'ch-us-01.protonvpn.net',
        'EntryCountry': 'CH',
        'ExitCountry': 'US',
        'Tier': 2,
        'Features': ProtonFeatureFlags.secureCore,
        'Status': 1,
        'Servers': [
          {
            'Domain': 'node-ch-us.protonvpn.net',
            'EntryIP': '3.3.3.1',
            'ExitIP': '3.3.3.2',
            'Label': '5',
            'Status': 1,
          },
        ],
      });
      expect(secureCore.isSecureCore, isTrue);
      expect(secureCore.proxyPort, 443);

      // Out-of-range label (>11 or non-numeric) falls back to 4443; empty servers falls back to logical domain
      final outOfRange = ProtonLogicalServer.fromJson({
        'ID': 'id-2',
        'Name': 'US#99',
        'Domain': 'us-99.protonvpn.net',
        'EntryCountry': 'US',
        'ExitCountry': 'US',
        'Tier': 0,
        'Features': 0,
        'Status': 1,
        'Servers': [
          {
            'Domain': '',
            'EntryIP': '4.4.4.1',
            'ExitIP': '4.4.4.2',
            'Label': '12',
            'Status': 1,
          },
        ],
      });
      expect(outOfRange.proxyHost, 'us-99.protonvpn.net');
      expect(outOfRange.proxyPort, 4443);

      // Label 0 => 4443, label 11 => 4454
      final label11 = ProtonLogicalServer.fromJson({
        'ID': 'id-3',
        'Name': 'DE#11',
        'Domain': 'de-11.protonvpn.net',
        'EntryCountry': 'DE',
        'ExitCountry': 'DE',
        'Tier': 2,
        'Features': 0,
        'Status': 1,
        'Servers': [
          {
            'Domain': 'node-de-11.protonvpn.net',
            'EntryIP': '5.5.5.1',
            'ExitIP': '5.5.5.2',
            'Label': '11',
            'Status': 1,
          },
        ],
      });
      expect(label11.proxyPort, 4454);
    });

    test('ProtonBinaryStatusParser parses binary records and merges into servers', () {
      final binary = _buildBinaryStatus([
        (flags: 7, load: 42, capacity: 12.5),
        (flags: 2, load: 99, capacity: 0.25),
      ]);

      final records = ProtonBinaryStatusParser.parse(binary);
      expect(records.length, 2);
      expect(records[0].isEnabled, isTrue);
      expect(records[0].isVisible, isTrue);
      expect(records[0].isAutoConnectable, isTrue);
      expect(records[0].load, 42);
      expect(records[0].capacity, closeTo(12.5, 1e-5));

      expect(records[1].isEnabled, isFalse);
      expect(records[1].isVisible, isTrue);
      expect(records[1].isAutoConnectable, isFalse);
      expect(records[1].load, 99);
      expect(records[1].capacity, closeTo(0.25, 1e-5));

      final servers = [
        ProtonLogicalServer.fromJson({
          'ID': 's0',
          'Name': 'S0',
          'Domain': 's0.example',
          'EntryCountry': 'CH',
          'ExitCountry': 'CH',
          'Tier': 2,
          'Features': 0,
          'StatusReference': {'Index': 0},
          'Servers': [
            {'Domain': 'p0', 'EntryIP': '1.1.1.1', 'ExitIP': '1.1.1.2', 'Label': '0', 'Status': 1},
          ],
        }),
        ProtonLogicalServer.fromJson({
          'ID': 's1',
          'Name': 'S1',
          'Domain': 's1.example',
          'EntryCountry': 'CH',
          'ExitCountry': 'CH',
          'Tier': 2,
          'Features': 0,
          'StatusReference': {'Index': 1},
          'Servers': [
            {'Domain': 'p1', 'EntryIP': '1.1.1.3', 'ExitIP': '1.1.1.4', 'Label': '0', 'Status': 1},
          ],
        }),
        ProtonLogicalServer.fromJson({
          'ID': 's-out',
          'Name': 'SOut',
          'Domain': 'sout.example',
          'EntryCountry': 'CH',
          'ExitCountry': 'CH',
          'Tier': 2,
          'Features': 0,
          'Load': 17,
          'Status': 1,
          'StatusReference': {'Index': 99},
          'Servers': const <Map<String, dynamic>>[],
        }),
      ];

      final merged = ProtonBinaryStatusParser.mergeIntoServers(servers, binary);
      expect(merged[0].status, 1);
      expect(merged[0].load, 42);
      expect(merged[1].status, 0);
      expect(merged[1].load, 99);
      expect(merged[1].isOnline, isFalse);
      expect(merged[2].status, 1);
      expect(merged[2].load, 17);

      // Invalid version must throw FormatException
      final badVersion = _buildBinaryStatus([(flags: 1, load: 1, capacity: 1.0)], version: 0x02000000);
      expect(() => ProtonBinaryStatusParser.parse(badVersion), throwsFormatException);
      expect(() => ProtonBinaryStatusParser.parse(Uint8List(3)), throwsFormatException);
      expect(() => ProtonBinaryStatusParser.parse(Uint8List(7)), throwsFormatException);
    });

    test('ProtonSrpInfo, ProtonApiException, and ProtonAuthResult sealed hierarchy', () {
      final info = ProtonSrpInfo.fromJson({
        'Modulus': 'mod',
        'ServerEphemeral': 'eph',
        'Version': 4,
        'Salt': 'salt',
        'SRPSession': 'sess',
      });
      expect(info.modulus, 'mod');
      expect(info.serverEphemeral, 'eph');
      expect(info.version, 4);
      expect(info.salt, 'salt');
      expect(info.srpSession, 'sess');

      const exc = ProtonApiException(message: 'Invalid credentials', statusCode: 401, code: 8002);
      expect(exc.toString(), contains('8002'));

      const ProtonAuthResult res = ProtonAuthCaptchaRequired(
        humanVerificationToken: 'hv-tok',
        methods: ['captcha'],
        message: 'Human verification required',
        webUrl: 'https://verify.proton.me',
      );
      final label = switch (res) {
        ProtonAuthSuccess() => 'success',
        ProtonAuthCaptchaRequired(:final humanVerificationToken) => 'captcha:$humanVerificationToken',
        ProtonAuthFailure() => 'failure',
      };
      expect(label, 'captcha:hv-tok');
    });
  });
}
