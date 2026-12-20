import 'dart:convert';
import 'dart:typed_data';

int _asInt(Object? value, int fallback) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}

double _asDouble(Object? value, double fallback) {
  if (value is double) return value;
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value) ?? fallback;
  return fallback;
}

bool _asBool(Object? value, bool fallback) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final normalized = value.trim().toLowerCase();
    if (normalized == 'true' || normalized == '1') return true;
    if (normalized == 'false' || normalized == '0') return false;
  }
  return fallback;
}

class ProtonApiException implements Exception {
  const ProtonApiException({
    required this.message,
    this.statusCode,
    this.code,
    this.details,
  });

  final String message;
  final int? statusCode;
  final int? code;
  final Map<String, dynamic>? details;

  @override
  String toString() {
    final parts = <String>['ProtonApiException: $message'];
    if (statusCode != null) parts.add('statusCode=$statusCode');
    if (code != null) parts.add('code=$code');
    return parts.join(', ');
  }
}

class ProtonSession {
  const ProtonSession({
    required this.uid,
    required this.accessToken,
    required this.refreshToken,
    required this.userId,
    required this.scopes,
    required this.twoFactorEnabled,
    this.username,
    this.expiresAt,
  });

  final String uid;
  final String accessToken;
  final String refreshToken;
  final String userId;
  final List<String> scopes;
  final bool twoFactorEnabled;
  final String? username;
  final DateTime? expiresAt;

  bool get requiresTwoFactor => scopes.contains('twofactor') || twoFactorEnabled;

  bool expiresWithin(Duration d, {DateTime? now}) {
    final exp = expiresAt;
    if (exp == null) return false;
    final current = (now ?? DateTime.now()).toUtc();
    return !exp.toUtc().isAfter(current.add(d));
  }

  ProtonSession copyWith({
    String? uid,
    String? accessToken,
    String? refreshToken,
    String? userId,
    List<String>? scopes,
    bool? twoFactorEnabled,
    String? username,
    DateTime? expiresAt,
  }) {
    return ProtonSession(
      uid: uid ?? this.uid,
      accessToken: accessToken ?? this.accessToken,
      refreshToken: refreshToken ?? this.refreshToken,
      userId: userId ?? this.userId,
      scopes: scopes ?? this.scopes,
      twoFactorEnabled: twoFactorEnabled ?? this.twoFactorEnabled,
      username: username ?? this.username,
      expiresAt: expiresAt ?? this.expiresAt,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'uid': uid,
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'userId': userId,
        'scopes': scopes,
        'twoFactorEnabled': twoFactorEnabled,
        if (username != null) 'username': username,
        if (expiresAt != null) 'expiresAt': expiresAt!.toUtc().toIso8601String(),
      };

  factory ProtonSession.fromJson(Map<String, dynamic> json) {
    final rawUid = json['uid'];
    final rawAccessToken = json['accessToken'];
    if (rawUid is! String || rawUid.trim().isEmpty) {
      throw const FormatException('ProtonSession JSON missing or empty uid');
    }
    if (rawAccessToken is! String || rawAccessToken.trim().isEmpty) {
      throw const FormatException(
        'ProtonSession JSON missing or empty accessToken',
      );
    }

    final scopes = _parseScopes(json['scopes'] ?? json['Scopes'], json['scope'] ?? json['Scope']);
    DateTime? expiresAt;
    final rawExpires = json['expiresAt'];
    if (rawExpires is String && rawExpires.isNotEmpty) {
      expiresAt = DateTime.tryParse(rawExpires)?.toUtc();
    } else if (rawExpires is num) {
      expiresAt = DateTime.fromMillisecondsSinceEpoch(rawExpires.toInt(), isUtc: true);
    }

    return ProtonSession(
      uid: rawUid,
      accessToken: rawAccessToken,
      refreshToken: (json['refreshToken'] ?? '').toString(),
      userId: (json['userId'] ?? '').toString(),
      scopes: List<String>.unmodifiable(scopes),
      twoFactorEnabled: _asBool(json['twoFactorEnabled'], false),
      username: json['username'] as String?,
      expiresAt: expiresAt,
    );
  }

  factory ProtonSession.fromAuthResponse(
    Map<String, dynamic> json, {
    String? username,
    DateTime? now,
  }) {
    final scopes = _parseScopes(json['Scopes'], json['Scope']);

    var twoFactorEnabled = _asBool(json['TwoFactor'], false);
    final twoFa = json['2FA'];
    if (!twoFactorEnabled && twoFa is Map) {
      twoFactorEnabled = _asBool(twoFa['Enabled'], false);
    }

    DateTime? expiresAt;
    final rawExpiresIn = json['ExpiresIn'];
    if (rawExpiresIn is num) {
      final current = (now ?? DateTime.now()).toUtc();
      expiresAt = current.add(Duration(seconds: rawExpiresIn.toInt()));
    } else if (rawExpiresIn is String) {
      final parsed = int.tryParse(rawExpiresIn);
      if (parsed != null) {
        final current = (now ?? DateTime.now()).toUtc();
        expiresAt = current.add(Duration(seconds: parsed));
      }
    }

    return ProtonSession(
      uid: (json['UID'] ?? json['uid'] ?? '').toString(),
      accessToken: (json['AccessToken'] ?? json['accessToken'] ?? '').toString(),
      refreshToken: (json['RefreshToken'] ?? json['refreshToken'] ?? '').toString(),
      userId: (json['UserID'] ?? json['userId'] ?? '').toString(),
      scopes: List<String>.unmodifiable(scopes),
      twoFactorEnabled: twoFactorEnabled,
      username: username ?? json['Username'] as String? ?? json['username'] as String?,
      expiresAt: expiresAt,
    );
  }

  static List<String> _parseScopes(Object? listOrAny, Object? spaceSeparated) {
    final seen = <String>{};
    final out = <String>[];

    void addScope(String raw) {
      final trimmed = raw.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        out.add(trimmed);
      }
    }

    if (listOrAny is List) {
      for (final item in listOrAny) {
        if (item != null) addScope(item.toString());
      }
    } else if (listOrAny is String) {
      for (final part in listOrAny.split(RegExp(r'\s+'))) {
        addScope(part);
      }
    }

    if (spaceSeparated is String) {
      for (final part in spaceSeparated.split(RegExp(r'\s+'))) {
        addScope(part);
      }
    } else if (spaceSeparated is List) {
      for (final item in spaceSeparated) {
        if (item != null) addScope(item.toString());
      }
    }

    return out;
  }
}

class ProtonUserVpn {
  const ProtonUserVpn({
    required this.maxTier,
    required this.planName,
    required this.status,
    required this.maxConnect,
    required this.browserExtension,
  });

  final int maxTier;
  final String planName;
  final int status;
  final int maxConnect;
  final bool browserExtension;

  bool get isFree => maxTier < 2;
  bool get isPaid => maxTier >= 2;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'maxTier': maxTier,
        'planName': planName,
        'status': status,
        'maxConnect': maxConnect,
        'browserExtension': browserExtension,
      };

  factory ProtonUserVpn.fromJson(Map<String, dynamic> json) {
    return ProtonUserVpn(
      maxTier: _asInt(json['maxTier'] ?? json['MaxTier'], 0),
      planName: (json['planName'] ?? json['PlanName'] ?? 'free').toString(),
      status: _asInt(json['status'] ?? json['Status'], 0),
      maxConnect: _asInt(json['maxConnect'] ?? json['MaxConnect'], 1),
      browserExtension: _asBool(
        json['browserExtension'] ?? json['BrowserExtension'],
        false,
      ),
    );
  }

  factory ProtonUserVpn.fromVpnV2Response(Map<String, dynamic> json) {
    final rawVpn = json['VPN'];
    final vpn = rawVpn is Map ? rawVpn : const <String, dynamic>{};
    return ProtonUserVpn(
      maxTier: _asInt(vpn['MaxTier'], 0),
      planName: (vpn['PlanName'] ?? 'free').toString(),
      status: _asInt(vpn['Status'], 0),
      maxConnect: _asInt(vpn['MaxConnect'], 1),
      browserExtension: _asBool(vpn['BrowserExtension'], false),
    );
  }
}

class ProtonProxyCredentials {
  const ProtonProxyCredentials({
    required this.username,
    required this.password,
    required this.expiresAt,
    required this.durationSeconds,
  });

  final String username;
  final String password;
  final DateTime expiresAt;
  final int durationSeconds;

  String get basicAuthHeader =>
      'Basic ${base64Encode(utf8.encode('$username:$password'))}';

  String get prewarmAuthHeader => '$username.$password';

  bool expiresWithin(Duration d, {DateTime? now}) {
    final current = (now ?? DateTime.now()).toUtc();
    return !expiresAt.toUtc().isAfter(current.add(d));
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'username': username,
        'password': password,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
        'durationSeconds': durationSeconds,
      };

  factory ProtonProxyCredentials.fromJson(Map<String, dynamic> json) {
    final rawUsername = json['username'];
    final rawPassword = json['password'];
    if (rawUsername is! String || rawUsername.trim().isEmpty) {
      throw const FormatException(
        'ProtonProxyCredentials JSON missing or empty username',
      );
    }
    if (rawPassword is! String || rawPassword.trim().isEmpty) {
      throw const FormatException(
        'ProtonProxyCredentials JSON missing or empty password',
      );
    }

    final rawExpires = json['expiresAt'];
    DateTime expiresAt;
    if (rawExpires is String && rawExpires.isNotEmpty) {
      final parsed = DateTime.tryParse(rawExpires);
      if (parsed == null) {
        throw FormatException(
          'ProtonProxyCredentials JSON has invalid expiresAt: $rawExpires',
        );
      }
      expiresAt = parsed.toUtc();
    } else if (rawExpires is num && rawExpires.isFinite) {
      expiresAt = DateTime.fromMillisecondsSinceEpoch(
        rawExpires.toInt(),
        isUtc: true,
      );
    } else {
      throw const FormatException(
        'ProtonProxyCredentials JSON missing or invalid expiresAt',
      );
    }

    return ProtonProxyCredentials(
      username: rawUsername,
      password: rawPassword,
      expiresAt: expiresAt,
      durationSeconds: _asInt(json['durationSeconds'], 1200),
    );
  }

  factory ProtonProxyCredentials.fromTokenResponse(
    Map<String, dynamic> json, {
    DateTime? now,
  }) {
    final current = (now ?? DateTime.now()).toUtc();
    final username = (json['Username'] ?? json['username'] ?? '').toString();
    final password = (json['Password'] ?? json['password'] ?? '').toString();
    final durationSeconds = _asInt(json['Expire'] ?? json['expire'], 1200);

    var expiresAt = current.add(Duration(seconds: durationSeconds));

    final jwtExp = _extractJwtExp(username);
    if (jwtExp != null && jwtExp.isAfter(current) && jwtExp.isBefore(expiresAt)) {
      expiresAt = jwtExp;
    }

    return ProtonProxyCredentials(
      username: username,
      password: password,
      expiresAt: expiresAt,
      durationSeconds: durationSeconds,
    );
  }

  static DateTime? _extractJwtExp(String token) {
    final parts = token.split('.');
    if (parts.length < 2 || parts[1].isEmpty) return null;
    try {
      final normalized = base64Url.normalize(parts[1]);
      final decoded = utf8.decode(base64Url.decode(normalized));
      final payload = jsonDecode(decoded);
      if (payload is Map && payload['exp'] is num) {
        final expSeconds = (payload['exp'] as num).toInt();
        return DateTime.fromMillisecondsSinceEpoch(expSeconds * 1000, isUtc: true);
      }
    } on FormatException {
      return null;
    }
    return null;
  }
}

class ProtonPhysicalServer {
  const ProtonPhysicalServer({
    required this.domain,
    required this.entryIp,
    required this.exitIp,
    required this.label,
    required this.status,
  });

  final String domain;
  final String entryIp;
  final String exitIp;
  final String label;
  final int status;

  bool get isOnline => status > 0;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'domain': domain,
        'entryIp': entryIp,
        'exitIp': exitIp,
        'label': label,
        'status': status,
      };

  factory ProtonPhysicalServer.fromJson(Map<String, dynamic> json) {
    return ProtonPhysicalServer(
      domain: (json['Domain'] ?? json['domain'] ?? '').toString(),
      entryIp: (json['EntryIP'] ?? json['entryIp'] ?? '').toString(),
      exitIp: (json['ExitIP'] ?? json['exitIp'] ?? '').toString(),
      label: (json['Label'] ?? json['label'] ?? '').toString(),
      status: _asInt(json['Status'] ?? json['status'], 0),
    );
  }
}

class ProtonFeatureFlags {
  const ProtonFeatureFlags._();

  static const int secureCore = 1;
  static const int tor = 2;
  static const int p2p = 4;
  static const int streaming = 8;
  static const int ipv6 = 16;
  static const int restricted = 32;
  static const int ultra = 64;
}

class ProtonLogicalServer {
  const ProtonLogicalServer({
    required this.id,
    required this.name,
    required this.domain,
    required this.entryCountry,
    required this.exitCountry,
    required this.tier,
    required this.features,
    required this.load,
    required this.score,
    required this.status,
    required this.servers,
    this.city,
    this.statusIndex,
  });

  final String id;
  final String name;
  final String domain;
  final String entryCountry;
  final String exitCountry;
  final int tier;
  final int features;
  final int load;
  final double score;
  final int status;
  final List<ProtonPhysicalServer> servers;
  final String? city;
  final int? statusIndex;

  bool get isSecureCore => (features & ProtonFeatureFlags.secureCore) != 0;
  bool get isP2P => (features & ProtonFeatureFlags.p2p) != 0;
  bool get isStreaming => (features & ProtonFeatureFlags.streaming) != 0;
  bool get isOnline => status > 0 && servers.any((s) => s.isOnline);

  ProtonPhysicalServer? get primaryServer {
    if (servers.isEmpty) return null;
    for (final s in servers) {
      if (s.isOnline) return s;
    }
    return servers.first;
  }

  String get proxyHost {
    final primary = primaryServer;
    return primary != null && primary.domain.isNotEmpty ? primary.domain : domain;
  }

  int get proxyPort {
    if (isSecureCore) return 443;
    final label = primaryServer?.label;
    if (label != null) {
      final parsed = int.tryParse(label.trim());
      if (parsed != null && parsed >= 0 && parsed <= 11) {
        return 4443 + parsed;
      }
    }
    return 4443;
  }

  ProtonLogicalServer copyWith({
    int? load,
    double? score,
    int? status,
  }) {
    return ProtonLogicalServer(
      id: id,
      name: name,
      domain: domain,
      entryCountry: entryCountry,
      exitCountry: exitCountry,
      tier: tier,
      features: features,
      load: load ?? this.load,
      score: score ?? this.score,
      status: status ?? this.status,
      servers: servers,
      city: city,
      statusIndex: statusIndex,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'domain': domain,
        'entryCountry': entryCountry,
        'exitCountry': exitCountry,
        if (city != null) 'city': city,
        'tier': tier,
        'features': features,
        'load': load,
        'score': score,
        'status': status,
        if (statusIndex != null) 'statusIndex': statusIndex,
        'servers': servers.map((s) => s.toJson()).toList(),
      };

  factory ProtonLogicalServer.fromJson(Map<String, dynamic> json) {
    final rawServers = json['Servers'] ?? json['servers'];
    final servers = <ProtonPhysicalServer>[];
    if (rawServers is List) {
      for (final item in rawServers) {
        if (item is Map<String, dynamic>) {
          servers.add(ProtonPhysicalServer.fromJson(item));
        } else if (item is Map) {
          servers.add(
            ProtonPhysicalServer.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }

    int? statusIndex;
    final statusRef = json['StatusReference'];
    if (statusRef is Map && statusRef['Index'] != null) {
      statusIndex = _asInt(statusRef['Index'], -1);
      if (statusIndex < 0) statusIndex = null;
    } else if (json['statusIndex'] != null) {
      statusIndex = _asInt(json['statusIndex'], -1);
      if (statusIndex < 0) statusIndex = null;
    }

    final rawCity = json['City'] ?? json['city'];

    return ProtonLogicalServer(
      id: (json['ID'] ?? json['id'] ?? '').toString(),
      name: (json['Name'] ?? json['name'] ?? '').toString(),
      domain: (json['Domain'] ?? json['domain'] ?? '').toString(),
      entryCountry:
          (json['EntryCountry'] ?? json['entryCountry'] ?? '').toString(),
      exitCountry:
          (json['ExitCountry'] ?? json['exitCountry'] ?? '').toString(),
      city: rawCity?.toString(),
      tier: _asInt(json['Tier'] ?? json['tier'], 0),
      features: _asInt(json['Features'] ?? json['features'], 0),
      load: _asInt(json['Load'] ?? json['load'], 0),
      score: _asDouble(json['Score'] ?? json['score'], 0.0),
      status: _asInt(json['Status'] ?? json['status'], 1),
      servers: List<ProtonPhysicalServer>.unmodifiable(servers),
      statusIndex: statusIndex,
    );
  }
}

class ProtonBinaryStatusRecord {
  const ProtonBinaryStatusRecord({
    required this.flags,
    required this.load,
    required this.capacity,
  });

  final int flags;
  final int load;
  final double capacity;

  bool get isEnabled => (flags & 1) != 0;
  bool get isVisible => (flags & 2) != 0;
  bool get isAutoConnectable => (flags & 4) != 0;
}

class ProtonBinaryStatusParser {
  const ProtonBinaryStatusParser._();

  static const int _expectedVersion = 0x01000000;
  static const int _headerSize = 4;
  static const int _recordSize = 6;

  static List<ProtonBinaryStatusRecord> parse(Uint8List bytes) {
    if (bytes.length < _headerSize) {
      throw const FormatException('Binary status payload is shorter than 4 bytes');
    }

    final data = ByteData.sublistView(bytes);
    final version = data.getUint32(0, Endian.big);
    if (version != _expectedVersion) {
      throw FormatException(
        'Unsupported binary status version: 0x${version.toRadixString(16).padLeft(8, '0')}',
      );
    }

    final bodyLength = bytes.length - _headerSize;
    if (bodyLength % _recordSize != 0) {
      throw FormatException(
        'Invalid binary status body length: $bodyLength (must be a multiple of $_recordSize)',
      );
    }

    final count = bodyLength ~/ _recordSize;
    final records = List<ProtonBinaryStatusRecord>.generate(
      count,
      (i) {
        final offset = _headerSize + i * _recordSize;
        final flags = data.getUint8(offset);
        final load = data.getUint8(offset + 1);
        final capacity = data.getFloat32(offset + 2, Endian.little);
        return ProtonBinaryStatusRecord(
          flags: flags,
          load: load,
          capacity: capacity,
        );
      },
      growable: false,
    );
    return records;
  }

  static List<ProtonLogicalServer> mergeIntoServers(
    List<ProtonLogicalServer> servers,
    Uint8List binaryStatusBytes,
  ) {
    final records = parse(binaryStatusBytes);
    return servers.map((server) {
      final index = server.statusIndex;
      if (index == null || index < 0 || index >= records.length) {
        return server;
      }
      final record = records[index];
      return server.copyWith(
        status: record.isEnabled ? 1 : 0,
        load: record.load,
      );
    }).toList(growable: false);
  }
}

class ProtonSrpInfo {
  const ProtonSrpInfo({
    required this.modulus,
    required this.serverEphemeral,
    required this.version,
    required this.salt,
    required this.srpSession,
  });

  final String modulus;
  final String serverEphemeral;
  final int version;
  final String salt;
  final String srpSession;

  factory ProtonSrpInfo.fromJson(Map<String, dynamic> json) {
    return ProtonSrpInfo(
      modulus: (json['Modulus'] ?? json['modulus'] ?? '').toString(),
      serverEphemeral:
          (json['ServerEphemeral'] ?? json['serverEphemeral'] ?? '').toString(),
      version: _asInt(json['Version'] ?? json['version'], 4),
      salt: (json['Salt'] ?? json['salt'] ?? '').toString(),
      srpSession: (json['SRPSession'] ?? json['srpSession'] ?? '').toString(),
    );
  }
}

sealed class ProtonAuthResult {
  const ProtonAuthResult();
}

final class ProtonAuthSuccess extends ProtonAuthResult {
  const ProtonAuthSuccess({
    required this.session,
    required this.requiresTwoFactor,
  });

  final ProtonSession session;
  final bool requiresTwoFactor;
}

final class ProtonAuthCaptchaRequired extends ProtonAuthResult {
  const ProtonAuthCaptchaRequired({
    required this.humanVerificationToken,
    required this.methods,
    required this.message,
    this.webUrl,
  });

  final String humanVerificationToken;
  final List<String> methods;
  final String message;
  final String? webUrl;
}

final class ProtonAuthFailure extends ProtonAuthResult {
  const ProtonAuthFailure({
    required this.message,
    this.code,
    this.statusCode,
  });

  final String message;
  final int? code;
  final int? statusCode;
}
