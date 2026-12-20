import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_srp.dart';
import 'package:vyse_tv/data/vpn/proton_storage.dart';

/// HTTP client for Proton VPN authentication, server discovery, and browser
/// proxy token issuance.
class ProtonApi {
  ProtonApi({
    http.Client? client,
    ProtonStorage? storage,
    String baseUrl = defaultBaseUrl,
    String appVersion = defaultAppVersion,
    String authAppVersion = defaultAuthAppVersion,
    ProtonSession? initialSession,
    DateTime Function()? clock,
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _storage = storage,
        _baseUrl = _normalizeBaseUrl(baseUrl),
        _appVersion = appVersion,
        _authAppVersion = authAppVersion,
        _session = initialSession,
        _clock = clock ?? DateTime.now;

  static const String defaultBaseUrl = 'https://account.proton.me/api';
  static const String defaultAppVersion = 'browser-vpn@1.3.17';
  // Proton rejects direct SRP login (Code 2011) for browser-vpn@* clients.
  static const String defaultAuthAppVersion = 'Other';
  static const String _redirectUri = 'https://protonvpn.com';
  static const String _epochHttpDate = 'Thu, 01 Jan 1970 00:00:00 GMT';

  static const int _codeSuccess = 1000;
  static const int _codeMultiSuccess = 1001;
  static const int _codeHumanVerificationRequired = 9001;
  static const int _codeInvalidRefreshToken = 10013;

  final http.Client _client;
  final bool _ownsClient;
  final ProtonStorage? _storage;
  final String _baseUrl;
  final String _appVersion;
  final String _authAppVersion;
  final DateTime Function() _clock;

  ProtonSession? _session;
  Future<ProtonSession>? _refreshInFlight;

  ProtonSession? get session => _session;
  bool get isAuthenticated => _session != null;
  String get baseUrl => _baseUrl;
  String get appVersion => _appVersion;
  String get authAppVersion => _authAppVersion;

  /// Loads any persisted session from storage into memory.
  Future<void> restoreSession() async {
    final storage = _storage;
    if (storage == null) return;
    _session = await storage.readSession();
  }

  /// Requests SRP challenge parameters for [username] (`POST /auth/v4/info`).
  Future<ProtonSrpInfo> fetchAuthInfo(String username) async {
    final response = await _client.post(
      _uri('/auth/v4/info'),
      headers: _headers(appVersion: _authAppVersion),
      body: json.encode({
        'Username': username,
        'Intent': 'Proton',
      }),
    );

    final body = _decodeJsonMap(response);
    _throwIfApiError(response, body);
    return ProtonSrpInfo.fromJson(body);
  }

  /// Performs SRP login (`POST /auth/v4/info` followed by `POST /auth/v4`).
  Future<ProtonAuthResult> login({
    required String username,
    required String password,
    String? humanVerificationToken,
    String? humanVerificationType,
    BigInt? clientSecretOverride,
  }) async {
    final info = await fetchAuthInfo(username);
    final proofs = ProtonSrp.generateProofs(
      password: password,
      saltBase64: info.salt,
      clearsignedModulus: info.modulus,
      serverEphemeralBase64: info.serverEphemeral,
      version: info.version,
      clientSecretOverride: clientSecretOverride,
    );

    final extraHeaders = <String, String>{};
    if (humanVerificationToken != null && humanVerificationToken.isNotEmpty) {
      extraHeaders['x-pm-human-verification-token'] = humanVerificationToken;
      extraHeaders['x-pm-human-verification-token-type'] =
          humanVerificationType ?? 'captcha';
    }

    final response = await _client.post(
      _uri('/auth/v4'),
      headers: _headers(appVersion: _authAppVersion, extra: extraHeaders),
      body: json.encode({
        'Username': username,
        'ClientEphemeral': proofs.clientEphemeralBase64,
        'ClientProof': proofs.clientProofBase64,
        'SRPSession': info.srpSession,
        'PersistentCookies': 0,
      }),
    );

    final body = _decodeJsonMap(response);
    final code = _readInt(body['Code']);
    final errorMessage = _readErrorMessage(response, body);

    if (code == _codeHumanVerificationRequired) {
      final details = _readDetails(body);
      final rawMethods = details?['HumanVerificationMethods'];
      final methods = rawMethods is List
          ? rawMethods.map((e) => e.toString()).toList()
          : const <String>[];
      return ProtonAuthCaptchaRequired(
        humanVerificationToken:
            details?['HumanVerificationToken']?.toString() ?? '',
        methods: methods,
        message: errorMessage,
        webUrl: details?['WebUrl']?.toString(),
      );
    }

    if (!_isOk(response, code)) {
      return ProtonAuthFailure(
        message: errorMessage,
        code: code,
        statusCode: response.statusCode,
      );
    }

    final serverProof = body['ServerProof'] as String?;
    if (serverProof == null ||
        !ProtonSrp.verifyServerProof(
          serverProof,
          proofs.expectedServerProofBase64,
        )) {
      return const ProtonAuthFailure(
        message: 'Server proof verification failed',
      );
    }

    final session = ProtonSession.fromAuthResponse(
      body,
      username: username,
      now: _clock(),
    );
    _session = session;
    await _storage?.writeSession(session);

    return ProtonAuthSuccess(
      session: session,
      requiresTwoFactor: session.requiresTwoFactor,
    );
  }

  /// Submits a TOTP code to finish two-factor authentication (`POST /auth/v4/2fa`).
  Future<ProtonSession> submitTwoFactor(String totpCode) async {
    final current = _requireSession();
    final response = await _client.post(
      _uri('/auth/v4/2fa'),
      headers: _headers(session: current, appVersion: _authAppVersion),
      body: json.encode({'TwoFactorCode': totpCode}),
    );

    final body = _decodeJsonMap(response);
    _throwIfApiError(response, body);

    final rawScopes = body['Scopes'];
    final baseScopes = rawScopes is List
        ? rawScopes.map((e) => e.toString()).toList()
        : current.scopes;
    final updatedScopes =
        baseScopes.where((scope) => scope != 'twofactor').toList();

    final updated = current.copyWith(
      scopes: updatedScopes,
      twoFactorEnabled: false,
    );
    _session = updated;
    await _storage?.writeSession(updated);
    return updated;
  }

  /// Refreshes the active session (`POST /auth/refresh`).
  ///
  /// Concurrent calls share a single in-flight refresh request.
  Future<ProtonSession> refreshSession() async {
    final inFlight = _refreshInFlight;
    if (inFlight != null) return inFlight;

    final future = _doRefreshSession();
    _refreshInFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_refreshInFlight, future)) {
        _refreshInFlight = null;
      }
    }
  }

  Future<ProtonSession> _doRefreshSession() async {
    final current = _requireSession();

    late http.Response response;
    for (var attempt = 0; attempt < 2; attempt++) {
      response = await _client.post(
        _uri('/auth/refresh'),
        headers: _headers(
          appVersion: _authAppVersion,
          extra: {'x-pm-uid': current.uid},
        ),
        body: json.encode({
          'UID': current.uid,
          'ResponseType': 'token',
          'GrantType': 'refresh_token',
          'RefreshToken': current.refreshToken,
          'RedirectURI': _redirectUri,
        }),
      );
      if (response.statusCode != 409 || attempt == 1) break;
    }

    final body = _decodeJsonMap(response);
    final code = _readInt(body['Code']);

    if (code == _codeInvalidRefreshToken) {
      _session = null;
      await _storage?.clearAll();
      throw ProtonApiException(
        message: _readErrorMessage(response, body),
        statusCode: response.statusCode,
        code: code,
        details: _readDetails(body),
      );
    }

    _throwIfApiError(response, body);

    final accessToken = body['AccessToken'] as String?;
    if (accessToken == null || accessToken.isEmpty) {
      throw ProtonApiException(
        message: 'Refresh response missing AccessToken',
        statusCode: response.statusCode,
        code: code,
      );
    }

    final refreshToken = body['RefreshToken'] as String?;
    final expiresIn = _readInt(body['ExpiresIn']);
    final rawScopes = body['Scopes'];
    final scopes = rawScopes is List
        ? rawScopes.map((e) => e.toString()).toList()
        : null;

    final updated = current.copyWith(
      accessToken: accessToken,
      refreshToken: (refreshToken != null && refreshToken.isNotEmpty)
          ? refreshToken
          : null,
      expiresAt: expiresIn != null
          ? _clock().add(Duration(seconds: expiresIn))
          : null,
      scopes: scopes,
    );
    _session = updated;
    await _storage?.writeSession(updated);
    return updated;
  }

  /// Signs out (`DELETE /auth/v4`) and always clears local session and storage.
  Future<void> logout() async {
    final current = _session;
    try {
      if (current == null) return;
      final response = await _client.delete(
        _uri('/auth/v4'),
        headers: _headers(
          session: current,
          jsonContent: false,
          appVersion: _authAppVersion,
        ),
      );
      if (response.statusCode == 200 || response.statusCode == 401) {
        return;
      }
      final body = _decodeJsonMap(response);
      _throwIfApiError(response, body);
    } finally {
      _session = null;
      await _storage?.clearAll();
    }
  }

  /// Fetches account VPN tier and limits (`GET /vpn/v2`).
  Future<ProtonUserVpn> fetchUserVpn() async {
    final response = await _sendAuthenticated(
      (session) => _client.get(
        _uri('/vpn/v2'),
        headers: _headers(session: session, jsonContent: false),
      ),
    );
    final body = _decodeJsonMap(response);
    _throwIfApiError(response, body);

    final userVpn = ProtonUserVpn.fromVpnV2Response(body);
    await _storage?.writeUserVpn(userVpn);
    return userVpn;
  }

  /// Fetches logical servers (`GET /vpn/v2/logicals`), optionally merging live
  /// load/score/status from `GET /vpn/v2/status/{StatusID}/binary`.
  Future<List<ProtonLogicalServer>> fetchLogicalServers({
    bool fetchBinaryStatus = true,
  }) async {
    final response = await _sendAuthenticated(
      (session) => _client.get(
        _uri('/vpn/v2/logicals'),
        headers: _headers(
          session: session,
          jsonContent: false,
          extra: const {
            'x-pm-response-truncation-permitted': 'true',
            'If-Modified-Since': _epochHttpDate,
          },
        ),
      ),
    );
    final body = _decodeJsonMap(response);
    _throwIfApiError(response, body);

    final rawServers = body['LogicalServers'];
    final servers = rawServers is List
        ? rawServers
            .whereType<Map<String, dynamic>>()
            .map(ProtonLogicalServer.fromJson)
            .toList()
        : <ProtonLogicalServer>[];

    final statusId = body['StatusID'] as String?;
    if (!fetchBinaryStatus || statusId == null || statusId.isEmpty) {
      return servers;
    }

    final encodedStatusId = Uri.encodeComponent(statusId);
    final statusResponse = await _sendAuthenticated(
      (session) => _client.get(
        _uri('/vpn/v2/status/$encodedStatusId/binary'),
        headers: _headers(
          session: session,
          jsonContent: false,
          accept: 'application/octet-stream',
        ),
      ),
    );
    if (statusResponse.statusCode < 200 || statusResponse.statusCode >= 300) {
      final errBody = _decodeJsonMap(statusResponse);
      throw ProtonApiException(
        message: _readErrorMessage(statusResponse, errBody),
        statusCode: statusResponse.statusCode,
        code: _readInt(errBody['Code']),
        details: _readDetails(errBody),
      );
    }

    return ProtonBinaryStatusParser.mergeIntoServers(
      servers,
      statusResponse.bodyBytes,
    );
  }

  /// Issues short-lived HTTPS proxy credentials
  /// (`GET /vpn/v1/browser/token?Duration=<durationSeconds>`).
  Future<ProtonProxyCredentials> fetchBrowserToken({
    int durationSeconds = 1200,
  }) async {
    final response = await _sendAuthenticated(
      (session) => _client.get(
        _uri('/vpn/v1/browser/token', {'Duration': '$durationSeconds'}),
        headers: _headers(session: session, jsonContent: false),
      ),
    );
    final body = _decodeJsonMap(response);
    _throwIfApiError(response, body);

    final creds = ProtonProxyCredentials.fromTokenResponse(
      body,
      now: _clock(),
    );
    await _storage?.writeProxyCredentials(creds);
    return creds;
  }

  /// Filters logical servers to those usable by [user].
  static List<ProtonLogicalServer> filterServersForUser(
    List<ProtonLogicalServer> servers,
    ProtonUserVpn user, {
    bool onlineOnly = true,
  }) {
    final maxAllowedTier = user.isFree ? 0 : user.maxTier;
    return servers
        .where((s) => s.tier <= maxAllowedTier && (!onlineOnly || s.isOnline))
        .toList();
  }

  /// Closes the underlying [http.Client] if owned by this instance.
  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }

  Future<http.Response> _sendAuthenticated(
    Future<http.Response> Function(ProtonSession session) send,
  ) async {
    final current = _requireSession();
    final response = await send(current);
    if (response.statusCode != 401) {
      return response;
    }
    final refreshed = await refreshSession();
    return send(refreshed);
  }

  ProtonSession _requireSession() {
    final current = _session;
    if (current == null) {
      throw const ProtonApiException(
        message: 'Not authenticated with Proton VPN',
        statusCode: 401,
      );
    }
    return current;
  }

  Uri _uri(String path, [Map<String, String>? queryParameters]) {
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    final uri = Uri.parse('$_baseUrl$normalizedPath');
    if (queryParameters == null) return uri;
    return uri.replace(queryParameters: queryParameters);
  }

  Map<String, String> _headers({
    ProtonSession? session,
    bool jsonContent = true,
    String accept = 'application/json',
    String? appVersion,
    Map<String, String>? extra,
  }) {
    final headers = <String, String>{
      'x-pm-appversion': appVersion ?? _appVersion,
      'Accept': accept,
    };
    if (jsonContent) {
      headers['Content-Type'] = 'application/json';
    }
    if (session != null) {
      headers['x-pm-uid'] = session.uid;
      headers['Authorization'] = 'Bearer ${session.accessToken}';
    }
    if (extra != null) {
      headers.addAll(extra);
    }
    return headers;
  }

  Map<String, dynamic> _decodeJsonMap(http.Response response) {
    if (response.bodyBytes.isEmpty) return const <String, dynamic>{};
    try {
      final decoded = json.decode(utf8.decode(response.bodyBytes));
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return const <String, dynamic>{};
  }

  bool _isOk(http.Response response, int? code) =>
      response.statusCode >= 200 &&
      response.statusCode < 300 &&
      (code == null || code == _codeSuccess || code == _codeMultiSuccess);

  void _throwIfApiError(http.Response response, Map<String, dynamic> body) {
    final code = _readInt(body['Code']);
    if (_isOk(response, code)) return;
    throw ProtonApiException(
      message: _readErrorMessage(response, body),
      statusCode: response.statusCode,
      code: code,
      details: _readDetails(body),
    );
  }

  String _readErrorMessage(http.Response response, Map<String, dynamic> body) {
    final error = body['Error'];
    if (error is String && error.isNotEmpty) return error;
    final reason = response.reasonPhrase;
    if (reason != null && reason.isNotEmpty) return reason;
    return 'Proton API request failed (${response.statusCode})';
  }

  Map<String, dynamic>? _readDetails(Map<String, dynamic> body) {
    final details = body['Details'];
    return details is Map<String, dynamic> ? details : null;
  }

  int? _readInt(Object? value) => value is num ? value.toInt() : null;

  static String _normalizeBaseUrl(String url) {
    var normalized = url.trim();
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }
}
