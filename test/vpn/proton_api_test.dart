import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vyse_tv/data/vpn/proton_api.dart';
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_srp.dart';
import 'package:vyse_tv/data/vpn/proton_storage.dart';

class _InMemoryStore implements ProtonKeyValueStore {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

// Official test modulus and SRP challenge vector from ProtonMail/go-srp srp_test.go.
const _testModulusClearSign = '''-----BEGIN PGP SIGNED MESSAGE-----
Hash: SHA256

W2z5HBi8RvsfYzZTS7qBaUxxPhsfHJFZpu3Kd6s1JafNrCCH9rfvPLrfuqocxWPgWDH2R8neK7PkNvjxto9TStuY5z7jAzWRvFWN9cQhAKkdWgy0JY6ywVn22+HFpF4cYesHrqFIKUPDMSSIlWjBVmEJZ/MusD44ZT29xcPrOqeZvwtCffKtGAIjLYPZIEbZKnDM1Dm3q2K/xS5h+xdhjnndhsrkwm9U9oyA2wxzSXFL+pdfj2fOdRwuR5nW0J2NFrq3kJjkRmpO/Genq1UW+TEknIWAb6VzJJJA244K/H8cnSx2+nSNZO3bbo6Ys228ruV9A8m6DhxmS+bihN3ttQ==
-----BEGIN PGP SIGNATURE-----
Version: ProtonMail
Comment: https://protonmail.com

wl4EARYIABAFAlwB1j0JEDUFhcTpUY8mAAD8CgEAnsFnF4cF0uSHKkXa1GIa
GO86yMV4zDZEZcDSJo0fgr8A/AlupGN9EdHlsrZLmTA1vhIx+rOgxdEff28N
kvNM7qIK
=q6vu
-----END PGP SIGNATURE-----''';

const _testServerEphemeral =
    'l13IQSVFBEV0ZZREuRQ4ZgP6OpGiIfIjbSDYQG3Yp39FkT2B/k3n1ZhwqrAdy+qvPPFq/le0b7UDtayoX4aOTJihoRvifas8Hr3icd9nAHqd0TUBbkZkT6Iy6UpzmirCXQtEhvGQIdOLuwvy+vZWh24G2ahBM75dAqwkP961EJMh67/I5PA5hJdQZjdPT5luCyVa7BS1d9ZdmuR0/VCjUOdJbYjgtIH7BQoZs+KacjhUN8gybu+fsycvTK3eC+9mCN2Y6GdsuCMuR3pFB0RF9eKae7cA6RbJfF1bjm0nNfWLXzgKguKBOeF3GEAsnCgK68q82/pq9etiUDizUlUBcA==';

const _testSalt = 'yKlc5/CvObfoiw==';

final BigInt _testClientSecret = BigInt.parse(
  '1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef',
  radix: 16,
);

String? _header(http.Request request, String name) {
  final target = name.toLowerCase();
  for (final entry in request.headers.entries) {
    if (entry.key.toLowerCase() == target) return entry.value;
  }
  return null;
}

http.Response _jsonResponse(
  Map<String, dynamic> body, {
  int statusCode = 200,
}) =>
    http.Response(
      json.encode(body),
      statusCode,
      headers: const {'content-type': 'application/json'},
    );

Uint8List _buildBinaryStatus(List<({int status, int load, double score})> items) {
  final bytes = ByteData(4 + items.length * 6);
  // Version header [1, 0, 0, 0]
  bytes.setUint8(0, 1);
  bytes.setUint8(1, 0);
  bytes.setUint8(2, 0);
  bytes.setUint8(3, 0);
  for (var i = 0; i < items.length; i++) {
    final offset = 4 + i * 6;
    bytes.setUint8(offset, items[i].status);
    bytes.setUint8(offset + 1, items[i].load);
    bytes.setFloat32(offset + 2, items[i].score, Endian.little);
  }
  return bytes.buffer.asUint8List();
}

Map<String, dynamic> _authInfoPayload() => {
      'Code': 1000,
      'Modulus': _testModulusClearSign,
      'ServerEphemeral': _testServerEphemeral,
      'Version': 4,
      'Salt': _testSalt,
      'SRPSession': 'srp-session-123',
    };

Map<String, dynamic> _logicalServerJson({
  required String id,
  required String name,
  required String domain,
  required String exitCountry,
  required int tier,
  required int status,
  required int load,
  required double score,
  required int statusIndex,
  String entryIp = '1.2.3.4',
  String exitIp = '1.2.3.5',
}) =>
    {
      'ID': id,
      'Name': name,
      'Domain': domain,
      'EntryCountry': exitCountry,
      'ExitCountry': exitCountry,
      'Tier': tier,
      'Features': 0,
      'Load': load,
      'Score': score,
      'Status': status,
      'StatusReference': {'Index': statusIndex},
      'Servers': [
        {
          'Domain': domain,
          'EntryIP': entryIp,
          'ExitIP': exitIp,
          'Label': '0',
          'Status': status,
        },
      ],
    };

ProtonSession _sampleSession({
  String uid = 'uid-1',
  String accessToken = 'access-1',
  String refreshToken = 'refresh-1',
  List<String> scopes = const ['full', 'vpn'],
  bool twoFactorEnabled = false,
  DateTime? expiresAt,
}) =>
    ProtonSession(
      uid: uid,
      accessToken: accessToken,
      refreshToken: refreshToken,
      userId: 'user-1',
      scopes: scopes,
      twoFactorEnabled: twoFactorEnabled,
      username: 'jakubqa',
      expiresAt: expiresAt,
    );

void main() {
  final fixedNow = DateTime.utc(2026, 12, 20, 12, 0, 0);

  group('ProtonStorage', () {
    test('round-trips session, userVpn, and proxy credentials and clearAll', () async {
      final rawStore = _InMemoryStore();
      final storage = ProtonStorage(store: rawStore);

      final session = _sampleSession(
        expiresAt: fixedNow.add(const Duration(hours: 1)),
      );
      await storage.writeSession(session);
      final readSession = await storage.readSession();
      expect(readSession, isNotNull);
      expect(readSession!.uid, session.uid);
      expect(readSession.accessToken, session.accessToken);
      expect(readSession.refreshToken, session.refreshToken);
      expect(readSession.username, session.username);
      expect(readSession.scopes, session.scopes);

      const userVpn = ProtonUserVpn(
        maxTier: 2,
        planName: 'vpnplus',
        status: 1,
        maxConnect: 10,
        browserExtension: true,
      );
      await storage.writeUserVpn(userVpn);
      final readUser = await storage.readUserVpn();
      expect(readUser, isNotNull);
      expect(readUser!.maxTier, 2);
      expect(readUser.planName, 'vpnplus');
      expect(readUser.isPaid, isTrue);

      final creds = ProtonProxyCredentials(
        username: 'proxy-user',
        password: 'proxy-pass',
        expiresAt: fixedNow.add(const Duration(minutes: 20)),
        durationSeconds: 1200,
      );
      await storage.writeProxyCredentials(creds);
      final readCreds = await storage.readProxyCredentials();
      expect(readCreds, isNotNull);
      expect(readCreds!.username, 'proxy-user');
      expect(readCreds.password, 'proxy-pass');
      expect(readCreds.durationSeconds, 1200);

      await storage.clearAll();
      expect(await storage.readSession(), isNull);
      expect(await storage.readUserVpn(), isNull);
      expect(await storage.readProxyCredentials(), isNull);
      expect(rawStore.values, isEmpty);
    });

    test('returns null for corrupted JSON entries', () async {
      final rawStore = _InMemoryStore();
      rawStore.values[ProtonStorage.sessionKey] = '{not-json';
      rawStore.values[ProtonStorage.userVpnKey] = '["unexpected-array"]';
      rawStore.values[ProtonStorage.proxyCredsKey] = '{"missing":"fields"}';

      final storage = ProtonStorage(store: rawStore);
      expect(await storage.readSession(), isNull);
      expect(await storage.readUserVpn(), isNull);
      expect(await storage.readProxyCredentials(), isNull);
    });
  });

  group('ProtonApi auth', () {
    test('completes full SRP login and persists session', () async {
      final expectedProofs = ProtonSrp.generateProofs(
        password: 'abc123',
        saltBase64: _testSalt,
        clearsignedModulus: _testModulusClearSign,
        serverEphemeralBase64: _testServerEphemeral,
        version: 4,
        clientSecretOverride: _testClientSecret,
      );

      final rawStore = _InMemoryStore();
      final storage = ProtonStorage(store: rawStore);
      final requests = <http.Request>[];

      final client = MockClient((request) async {
        requests.add(request);
        if (request.url.path == '/api/auth/v4/info') {
          expect(request.method, 'POST');
          expect(request.headers['x-pm-appversion'], 'browser-vpn@1.3.17');
          final body = json.decode(request.body) as Map<String, dynamic>;
          expect(body['Username'], 'jakubqa');
          expect(body['Intent'], 'Proton');
          return _jsonResponse(_authInfoPayload());
        }
        if (request.url.path == '/api/auth/v4') {
          expect(request.method, 'POST');
          final body = json.decode(request.body) as Map<String, dynamic>;
          expect(body['Username'], 'jakubqa');
          expect(body['SRPSession'], 'srp-session-123');
          expect(body['PersistentCookies'], 0);
          expect(body['ClientEphemeral'], expectedProofs.clientEphemeralBase64);
          expect(body['ClientProof'], expectedProofs.clientProofBase64);
          return _jsonResponse({
            'Code': 1000,
            'UID': 'uid-login',
            'AccessToken': 'access-login',
            'RefreshToken': 'refresh-login',
            'UserID': 'user-login',
            'ExpiresIn': 86400,
            'Scopes': ['full', 'vpn'],
            '2FA': {'Enabled': 0},
            'ServerProof': expectedProofs.expectedServerProofBase64,
          });
        }
        return _jsonResponse({'Code': 404, 'Error': 'Unexpected path'}, statusCode: 404);
      });

      final api = ProtonApi(
        client: client,
        storage: storage,
        baseUrl: 'https://account.proton.me/api/',
        clock: () => fixedNow,
      );

      final result = await api.login(
        username: 'jakubqa',
        password: 'abc123',
        clientSecretOverride: _testClientSecret,
      );

      expect(result, isA<ProtonAuthSuccess>());
      final success = result as ProtonAuthSuccess;
      expect(success.requiresTwoFactor, isFalse);
      expect(success.session.uid, 'uid-login');
      expect(api.isAuthenticated, isTrue);
      expect(api.baseUrl, 'https://account.proton.me/api');
      expect(requests, hasLength(2));

      final stored = await storage.readSession();
      expect(stored?.accessToken, 'access-login');
    });

    test('rejects tampered ServerProof and does not persist session', () async {
      final rawStore = _InMemoryStore();
      final storage = ProtonStorage(store: rawStore);

      final client = MockClient((request) async {
        if (request.url.path == '/api/auth/v4/info') {
          return _jsonResponse(_authInfoPayload());
        }
        if (request.url.path == '/api/auth/v4') {
          final proofs = ProtonSrp.generateProofs(
            password: 'abc123',
            saltBase64: _testSalt,
            clearsignedModulus: _testModulusClearSign,
            serverEphemeralBase64: _testServerEphemeral,
            version: 4,
            clientSecretOverride: _testClientSecret,
          );
          final tampered =
              '${proofs.expectedServerProofBase64.substring(0, proofs.expectedServerProofBase64.length - 4)}AAAA';
          return _jsonResponse({
            'Code': 1000,
            'UID': 'uid-bad',
            'AccessToken': 'access-bad',
            'RefreshToken': 'refresh-bad',
            'UserID': 'user-bad',
            'ExpiresIn': 86400,
            'Scopes': ['full'],
            '2FA': {'Enabled': 0},
            'ServerProof': tampered,
          });
        }
        return _jsonResponse({'Code': 404}, statusCode: 404);
      });

      final api = ProtonApi(client: client, storage: storage, clock: () => fixedNow);
      final result = await api.login(
        username: 'jakubqa',
        password: 'abc123',
        clientSecretOverride: _testClientSecret,
      );

      expect(result, isA<ProtonAuthFailure>());
      expect((result as ProtonAuthFailure).message, 'Server proof verification failed');
      expect(api.isAuthenticated, isFalse);
      expect(await storage.readSession(), isNull);
    });

    test('handles Code 9001 CAPTCHA and sends human verification headers on retry', () async {
      final expectedProofs = ProtonSrp.generateProofs(
        password: 'abc123',
        saltBase64: _testSalt,
        clearsignedModulus: _testModulusClearSign,
        serverEphemeralBase64: _testServerEphemeral,
        version: 4,
        clientSecretOverride: _testClientSecret,
      );

      var loginAttempt = 0;
      Map<String, String>? retryHeaders;

      final client = MockClient((request) async {
        if (request.url.path == '/api/auth/v4/info') {
          return _jsonResponse(_authInfoPayload());
        }
        if (request.url.path == '/api/auth/v4') {
          loginAttempt++;
          if (loginAttempt == 1) {
            return _jsonResponse(
              {
                'Code': 9001,
                'Error': 'Human verification required',
                'Details': {
                  'HumanVerificationMethods': ['captcha', 'email'],
                  'HumanVerificationToken': 'hv-token-xyz',
                  'WebUrl': 'https://verify.proton.me/?token=hv-token-xyz',
                },
              },
              statusCode: 422,
            );
          }
          retryHeaders = Map<String, String>.from(request.headers);
          return _jsonResponse({
            'Code': 1000,
            'UID': 'uid-ok',
            'AccessToken': 'access-ok',
            'RefreshToken': 'refresh-ok',
            'UserID': 'user-ok',
            'ExpiresIn': 86400,
            'Scopes': ['full'],
            '2FA': {'Enabled': 0},
            'ServerProof': expectedProofs.expectedServerProofBase64,
          });
        }
        return _jsonResponse({'Code': 404}, statusCode: 404);
      });

      final api = ProtonApi(client: client, clock: () => fixedNow);
      final first = await api.login(
        username: 'jakubqa',
        password: 'abc123',
        clientSecretOverride: _testClientSecret,
      );

      expect(first, isA<ProtonAuthCaptchaRequired>());
      final captcha = first as ProtonAuthCaptchaRequired;
      expect(captcha.humanVerificationToken, 'hv-token-xyz');
      expect(captcha.methods, ['captcha', 'email']);
      expect(captcha.webUrl, 'https://verify.proton.me/?token=hv-token-xyz');

      final second = await api.login(
        username: 'jakubqa',
        password: 'abc123',
        humanVerificationToken: captcha.humanVerificationToken,
        humanVerificationType: 'captcha',
        clientSecretOverride: _testClientSecret,
      );

      expect(second, isA<ProtonAuthSuccess>());
      expect(retryHeaders?['x-pm-human-verification-token'], 'hv-token-xyz');
      expect(retryHeaders?['x-pm-human-verification-token-type'], 'captcha');
    });

    test('login with twofactor scope followed by submitTwoFactor clears flag and persists', () async {
      final expectedProofs = ProtonSrp.generateProofs(
        password: 'abc123',
        saltBase64: _testSalt,
        clearsignedModulus: _testModulusClearSign,
        serverEphemeralBase64: _testServerEphemeral,
        version: 4,
        clientSecretOverride: _testClientSecret,
      );

      final storage = ProtonStorage(store: _InMemoryStore());
      final client = MockClient((request) async {
        if (request.url.path == '/api/auth/v4/info') {
          return _jsonResponse(_authInfoPayload());
        }
        if (request.url.path == '/api/auth/v4') {
          return _jsonResponse({
            'Code': 1000,
            'UID': 'uid-2fa',
            'AccessToken': 'access-2fa',
            'RefreshToken': 'refresh-2fa',
            'UserID': 'user-2fa',
            'ExpiresIn': 86400,
            'Scopes': ['twofactor', 'vpn'],
            '2FA': {'Enabled': 1},
            'ServerProof': expectedProofs.expectedServerProofBase64,
          });
        }
        if (request.url.path == '/api/auth/v4/2fa') {
          expect(_header(request, 'x-pm-uid'), 'uid-2fa');
          expect(_header(request, 'Authorization'), 'Bearer access-2fa');
          final body = json.decode(request.body) as Map<String, dynamic>;
          expect(body['TwoFactorCode'], '654321');
          return _jsonResponse({
            'Code': 1000,
            'Scopes': ['full', 'vpn'],
          });
        }
        return _jsonResponse({'Code': 404}, statusCode: 404);
      });

      final api = ProtonApi(client: client, storage: storage, clock: () => fixedNow);
      final loginResult = await api.login(
        username: 'jakubqa',
        password: 'abc123',
        clientSecretOverride: _testClientSecret,
      );

      expect(loginResult, isA<ProtonAuthSuccess>());
      expect((loginResult as ProtonAuthSuccess).requiresTwoFactor, isTrue);

      final updated = await api.submitTwoFactor('654321');
      expect(updated.requiresTwoFactor, isFalse);
      expect(updated.twoFactorEnabled, isFalse);
      expect(updated.scopes, isNot(contains('twofactor')));

      final stored = await storage.readSession();
      expect(stored?.requiresTwoFactor, isFalse);
      expect(stored?.twoFactorEnabled, isFalse);
    });
  });

  group('ProtonApi refresh and logout', () {
    test('concurrent 401 responses share a single POST /auth/refresh call', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      var refreshCalls = 0;
      final refreshStarted = Completer<void>();

      final client = MockClient((request) async {
        if (request.url.path == '/api/auth/refresh') {
          refreshCalls++;
          expect(_header(request, 'x-pm-uid'), 'uid-1');
          expect(_header(request, 'Authorization'), isNull);
          final body = json.decode(request.body) as Map<String, dynamic>;
          expect(body['UID'], 'uid-1');
          expect(body['ResponseType'], 'token');
          expect(body['GrantType'], 'refresh_token');
          expect(body['RefreshToken'], 'refresh-old');
          expect(body['RedirectURI'], 'https://protonvpn.com');

          if (!refreshStarted.isCompleted) {
            refreshStarted.complete();
          }
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return _jsonResponse({
            'Code': 1000,
            'AccessToken': 'access-new',
            'RefreshToken': 'refresh-new',
            'ExpiresIn': 3600,
            'Scopes': ['full', 'vpn'],
          });
        }

        final auth = _header(request, 'Authorization');
        if (auth == 'Bearer access-old') {
          return _jsonResponse({'Code': 401, 'Error': 'Invalid access token'}, statusCode: 401);
        }
        expect(auth, 'Bearer access-new');

        if (request.url.path == '/api/vpn/v2') {
          return _jsonResponse({
            'Code': 1000,
            'VPN': {
              'PlanName': 'vpnplus',
              'MaxTier': 2,
              'Status': 1,
              'MaxConnect': 10,
              'BrowserExtension': true,
            },
          });
        }
        if (request.url.path == '/api/vpn/v1/browser/token') {
          return _jsonResponse({
            'Code': 1000,
            'Username': 'tok-user',
            'Password': 'tok-password',
            'ExpiresIn': 1200,
          });
        }
        return _jsonResponse({'Code': 404}, statusCode: 404);
      });

      final api = ProtonApi(
        client: client,
        storage: storage,
        initialSession: _sampleSession(
          accessToken: 'access-old',
          refreshToken: 'refresh-old',
        ),
        clock: () => fixedNow,
      );

      final results = await Future.wait([
        api.fetchUserVpn(),
        api.fetchBrowserToken(durationSeconds: 1200),
      ]);

      expect(refreshCalls, 1);
      expect((results[0] as ProtonUserVpn).isPaid, isTrue);
      expect((results[1] as ProtonProxyCredentials).username, 'tok-user');
      expect(api.session?.accessToken, 'access-new');
      expect(api.session?.refreshToken, 'refresh-new');
    });

    test('refresh Code 10013 clears storage and throws ProtonApiException', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final initial = _sampleSession();
      await storage.writeSession(initial);

      final client = MockClient((request) async {
        if (request.url.path == '/api/auth/refresh') {
          return _jsonResponse(
            {'Code': 10013, 'Error': 'Invalid refresh token'},
            statusCode: 400,
          );
        }
        return _jsonResponse({'Code': 404}, statusCode: 404);
      });

      final api = ProtonApi(
        client: client,
        storage: storage,
        initialSession: initial,
        clock: () => fixedNow,
      );

      await expectLater(
        api.refreshSession(),
        throwsA(
          isA<ProtonApiException>().having((e) => e.code, 'code', 10013),
        ),
      );
      expect(api.session, isNull);
      expect(await storage.readSession(), isNull);
    });

    test('logout clears storage on both HTTP 200 and HTTP 401', () async {
      for (final statusCode in [200, 401]) {
        final storage = ProtonStorage(store: _InMemoryStore());
        final initial = _sampleSession();
        await storage.writeSession(initial);
        await storage.writeUserVpn(
          const ProtonUserVpn(
            maxTier: 0,
            planName: 'free',
            status: 1,
            maxConnect: 1,
            browserExtension: true,
          ),
        );

        final client = MockClient((request) async {
          expect(request.method, 'DELETE');
          expect(request.url.path, '/api/auth/v4');
          return _jsonResponse(
            statusCode == 200 ? {'Code': 1000} : {'Code': 401, 'Error': 'Unauthorized'},
            statusCode: statusCode,
          );
        });

        final api = ProtonApi(
          client: client,
          storage: storage,
          initialSession: initial,
        );
        await api.logout();

        expect(api.isAuthenticated, isFalse);
        expect(await storage.readSession(), isNull);
        expect(await storage.readUserVpn(), isNull);
      }
    });
  });

  group('ProtonApi VPN endpoints', () {
    test('fetchUserVpn parses Free vs Paid and filterServersForUser enforces tiers', () async {
      var returnPaid = false;
      final client = MockClient((request) async {
        expect(request.url.path, '/api/vpn/v2');
        return _jsonResponse({
          'Code': 1000,
          'VPN': returnPaid
              ? {
                  'PlanName': 'vpnplus',
                  'MaxTier': 2,
                  'Status': 1,
                  'MaxConnect': 10,
                  'BrowserExtension': true,
                }
              : {
                  'PlanName': 'free',
                  'MaxTier': 0,
                  'Status': 1,
                  'MaxConnect': 1,
                  'BrowserExtension': true,
                },
        });
      });

      final api = ProtonApi(client: client, initialSession: _sampleSession());
      final servers = [
        ProtonLogicalServer.fromJson(
          _logicalServerJson(
            id: 'free-online',
            name: 'NL-FREE#1',
            domain: 'nl-free-01.protonvpn.net',
            exitCountry: 'NL',
            tier: 0,
            status: 1,
            load: 35,
            score: 0.9,
            statusIndex: 0,
          ),
        ),
        ProtonLogicalServer.fromJson(
          _logicalServerJson(
            id: 'free-offline',
            name: 'NL-FREE#2',
            domain: 'nl-free-02.protonvpn.net',
            exitCountry: 'NL',
            tier: 0,
            status: 0,
            load: 0,
            score: 0.0,
            statusIndex: 1,
          ),
        ),
        ProtonLogicalServer.fromJson(
          _logicalServerJson(
            id: 'plus-online',
            name: 'CH#1',
            domain: 'ch-01.protonvpn.net',
            exitCountry: 'CH',
            tier: 2,
            status: 1,
            load: 20,
            score: 0.5,
            statusIndex: 2,
          ),
        ),
      ];

      final freeUser = await api.fetchUserVpn();
      expect(freeUser.isFree, isTrue);
      expect(freeUser.maxTier, 0);
      expect(
        ProtonApi.filterServersForUser(servers, freeUser).map((s) => s.id),
        ['free-online'],
      );
      expect(
        ProtonApi.filterServersForUser(servers, freeUser, onlineOnly: false)
            .map((s) => s.id),
        ['free-online', 'free-offline'],
      );

      returnPaid = true;
      final paidUser = await api.fetchUserVpn();
      expect(paidUser.isPaid, isTrue);
      expect(paidUser.maxTier, 2);
      expect(
        ProtonApi.filterServersForUser(servers, paidUser).map((s) => s.id),
        ['free-online', 'plus-online'],
      );
    });

    test('fetchLogicalServers merges binary status and exposes proxyHost/proxyPort', () async {
      final binary = _buildBinaryStatus([
        (status: 1, load: 57, score: 0.75),
        (status: 0, load: 99, score: 0.99),
      ]);

      final client = MockClient((request) async {
        if (request.url.path == '/api/vpn/v2/logicals') {
          expect(_header(request, 'x-pm-response-truncation-permitted'), 'true');
          expect(
            _header(request, 'If-Modified-Since'),
            'Thu, 01 Jan 1970 00:00:00 GMT',
          );
          return _jsonResponse({
            'Code': 1000,
            'StatusID': 'status-abc',
            'LogicalServers': [
              _logicalServerJson(
                id: 's0',
                name: 'CH#1',
                domain: 'ch-01.protonvpn.net',
                exitCountry: 'CH',
                tier: 2,
                status: 1,
                load: 10,
                score: 0.2,
                statusIndex: 0,
              ),
              _logicalServerJson(
                id: 's1',
                name: 'DE#1',
                domain: 'de-01.protonvpn.net',
                exitCountry: 'DE',
                tier: 2,
                status: 1,
                load: 15,
                score: 0.3,
                statusIndex: 1,
              ),
            ],
          });
        }
        if (request.url.path == '/api/vpn/v2/status/status-abc/binary') {
          return http.Response.bytes(
            binary,
            200,
            headers: const {'content-type': 'application/octet-stream'},
          );
        }
        return _jsonResponse({'Code': 404}, statusCode: 404);
      });

      final api = ProtonApi(client: client, initialSession: _sampleSession());
      final servers = await api.fetchLogicalServers();

      expect(servers, hasLength(2));
      expect(servers[0].status, 1);
      expect(servers[0].load, 57);
      expect(servers[0].score, closeTo(0.2, 0.001));
      expect(servers[0].proxyHost, 'ch-01.protonvpn.net');
      expect(servers[0].proxyPort, greaterThan(0));

      expect(servers[1].status, 0);
      expect(servers[1].isOnline, isFalse);
      expect(servers[1].load, 99);
    });

    test('fetchBrowserToken parses credentials, auth headers, and expiresWithin', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final client = MockClient((request) async {
        expect(request.url.path, '/api/vpn/v1/browser/token');
        expect(request.url.queryParameters['Duration'], '1200');
        return _jsonResponse({
          'Code': 1000,
          'Username': 'ext-user',
          'Password': 'ext-password',
          'ExpiresIn': 1200,
        });
      });

      final api = ProtonApi(
        client: client,
        storage: storage,
        initialSession: _sampleSession(),
        clock: () => fixedNow,
      );

      final creds = await api.fetchBrowserToken(durationSeconds: 1200);
      expect(creds.username, 'ext-user');
      expect(creds.password, 'ext-password');
      expect(creds.durationSeconds, 1200);

      final expectedBasic =
          'Basic ${base64.encode(utf8.encode('ext-user:ext-password'))}';
      expect(creds.basicAuthHeader, expectedBasic);
      expect(creds.prewarmAuthHeader, isNotEmpty);
      expect(
        creds.expiresWithin(const Duration(minutes: 25), now: fixedNow),
        isTrue,
      );
      expect(
        creds.expiresWithin(const Duration(minutes: 10), now: fixedNow),
        isFalse,
      );

      final stored = await storage.readProxyCredentials();
      expect(stored?.username, 'ext-user');
    });
  });
}
