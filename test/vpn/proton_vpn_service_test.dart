import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vyse_tv/data/vpn/proton_api.dart';
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_proxy.dart';
import 'package:vyse_tv/data/vpn/proton_storage.dart';
import 'package:vyse_tv/data/vpn/proton_vpn_service.dart';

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

class _InMemoryPrefsStore implements ProtonVpnPrefsStore {
  final Map<String, Object> values = {};

  @override
  Future<bool?> getBool(String key) async {
    final value = values[key];
    return value is bool ? value : null;
  }

  @override
  Future<void> setBool(String key, bool value) async {
    values[key] = value;
  }

  @override
  Future<String?> getString(String key) async {
    final value = values[key];
    return value is String ? value : null;
  }

  @override
  Future<void> setString(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    values.remove(key);
  }
}

class _FakeLocalProxy extends ProtonLocalProxy {
  _FakeLocalProxy();

  final int fakePort = 48123;
  bool _running = false;
  ProtonLogicalServer? _server;
  ProtonProxyCredentials? _credentials;

  int startCalls = 0;
  int stopCalls = 0;
  final List<String?> stopReasons = <String?>[];
  int updateUpstreamCalls = 0;
  Completer<void>? startGate;

  @override
  bool get isRunning => _running;

  @override
  int? get port => _running ? fakePort : null;

  @override
  String? get endpoint => _running ? 'http://127.0.0.1:$fakePort' : null;

  @override
  String? get hostPort => _running ? '127.0.0.1:$fakePort' : null;

  @override
  ProtonLogicalServer? get activeServer => _server;

  @override
  ProtonProxyCredentials? get activeCredentials => _credentials;

  @override
  Future<String> start({
    required ProtonLogicalServer server,
    required ProtonProxyCredentials credentials,
  }) async {
    startCalls++;
    _server = server;
    _credentials = credentials;
    final gate = startGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    _running = true;
    return endpoint!;
  }

  @override
  void updateUpstream({
    ProtonLogicalServer? server,
    ProtonProxyCredentials? credentials,
  }) {
    updateUpstreamCalls++;
    if (server != null) _server = server;
    if (credentials != null) _credentials = credentials;
  }

  @override
  Future<void> stop({String? reason}) async {
    stopCalls++;
    stopReasons.add(reason);
    _running = false;
  }
}

class _StubProtonApi extends ProtonApi {
  _StubProtonApi({
    super.storage,
    super.clock,
  }) : _stubStorage = storage;

  final ProtonStorage? _stubStorage;
  ProtonAuthResult? nextLoginResult;
  ProtonSession? _overrideSession;
  bool _useOverrideSession = false;
  int fetchUserVpnCalls = 0;
  int submitTwoFactorCalls = 0;
  int logoutCalls = 0;
  ProtonUserVpn? stubUserVpn;
  String? lastTwoFactorCode;

  @override
  ProtonSession? get session =>
      _useOverrideSession ? _overrideSession : super.session;

  @override
  bool get isAuthenticated => session != null;

  @override
  Future<ProtonAuthResult> login({
    required String username,
    required String password,
    String? humanVerificationToken,
    String? humanVerificationType,
    BigInt? clientSecretOverride,
  }) async {
    final result = nextLoginResult!;
    if (result is ProtonAuthSuccess) {
      _useOverrideSession = true;
      _overrideSession = result.session;
      await _stubStorage?.writeSession(result.session);
    }
    return result;
  }

  @override
  Future<ProtonSession> submitTwoFactor(String totpCode) async {
    submitTwoFactorCalls++;
    lastTwoFactorCode = totpCode;
    final current = session!;
    final updated = current.copyWith(
      scopes: current.scopes.where((s) => s != 'twofactor').toList(),
      twoFactorEnabled: false,
    );
    _useOverrideSession = true;
    _overrideSession = updated;
    await _stubStorage?.writeSession(updated);
    return updated;
  }

  @override
  Future<ProtonUserVpn> fetchUserVpn() async {
    fetchUserVpnCalls++;
    if (stubUserVpn != null) {
      await _stubStorage?.writeUserVpn(stubUserVpn!);
      return stubUserVpn!;
    }
    return super.fetchUserVpn();
  }

  @override
  Future<void> logout() async {
    logoutCalls++;
    _useOverrideSession = true;
    _overrideSession = null;
    await _stubStorage?.clearAll();
  }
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

ProtonUserVpn _userVpn({int maxTier = 2, String planName = 'vpnplus'}) =>
    ProtonUserVpn(
      maxTier: maxTier,
      planName: planName,
      status: 1,
      maxConnect: maxTier >= 2 ? 10 : 1,
      browserExtension: true,
    );

ProtonProxyCredentials _creds({
  String username = 'proxy-user',
  String password = 'proxy-pass',
  required DateTime expiresAt,
  int durationSeconds = 1200,
}) =>
    ProtonProxyCredentials(
      username: username,
      password: password,
      expiresAt: expiresAt,
      durationSeconds: durationSeconds,
    );

ProtonLogicalServer _server({
  required String id,
  required String name,
  String exitCountry = 'NL',
  int tier = 0,
  int load = 20,
  double score = 1.0,
  int status = 1,
  int physicalStatus = 1,
  List<ProtonPhysicalServer>? physicalServers,
}) =>
    ProtonLogicalServer(
      id: id,
      name: name,
      domain: '$id.protonvpn.net',
      entryCountry: exitCountry,
      exitCountry: exitCountry,
      tier: tier,
      features: 0,
      load: load,
      score: score,
      status: status,
      servers: physicalServers ??
          [
            ProtonPhysicalServer(
              domain: '$id.protonvpn.net',
              entryIp: '1.2.3.4',
              exitIp: '1.2.3.5',
              label: '0',
              status: physicalStatus,
            ),
          ],
    );

Map<String, dynamic> _logicalServerJson({
  required String id,
  required String name,
  required String exitCountry,
  required int tier,
  int status = 1,
  int load = 20,
  double score = 1.0,
}) =>
    {
      'ID': id,
      'Name': name,
      'Domain': '$id.protonvpn.net',
      'EntryCountry': exitCountry,
      'ExitCountry': exitCountry,
      'Tier': tier,
      'Features': 0,
      'Load': load,
      'Score': score,
      'Status': status,
      'Servers': [
        {
          'Domain': '$id.protonvpn.net',
          'EntryIP': '1.2.3.4',
          'ExitIP': '1.2.3.5',
          'Label': '0',
          'Status': status,
        },
      ],
    };

void main() {
  final fixedNow = DateTime.utc(2026, 12, 20, 12, 0, 0);

  group('ProtonVpnPreferences', () {
    test('has expected defaults', () {
      const prefs = ProtonVpnPreferences();
      expect(prefs.enabled, isFalse);
      expect(prefs.autoConnect, isFalse);
      expect(prefs.mode, ProtonSelectionMode.fastest);
      expect(prefs.country, isNull);
      expect(prefs.serverId, isNull);
    });

    test('load and save round-trip through ProtonVpnPrefsStore', () async {
      final store = _InMemoryPrefsStore();
      const prefs = ProtonVpnPreferences(
        enabled: true,
        autoConnect: true,
        mode: ProtonSelectionMode.server,
        country: ' nl ',
        serverId: ' srv-42 ',
      );

      await prefs.save(store);
      final loaded = await ProtonVpnPreferences.load(store);

      expect(loaded.enabled, isTrue);
      expect(loaded.autoConnect, isTrue);
      expect(loaded.mode, ProtonSelectionMode.server);
      expect(loaded.country, 'NL');
      expect(loaded.serverId, 'srv-42');

      final cleared = loaded.copyWith(clearCountry: true, clearServerId: true);
      await cleared.save(store);
      expect(store.values.containsKey(ProtonVpnPrefsKeys.country), isFalse);
      expect(store.values.containsKey(ProtonVpnPrefsKeys.serverId), isFalse);
    });

    test('copyWith clears country and serverId when requested', () {
      const prefs = ProtonVpnPreferences(
        enabled: true,
        autoConnect: true,
        mode: ProtonSelectionMode.server,
        country: 'CH',
        serverId: 'srv-1',
      );

      final updated = prefs.copyWith(clearCountry: true, clearServerId: true);
      expect(updated.country, isNull);
      expect(updated.serverId, isNull);
      expect(updated.enabled, isTrue);
      expect(updated.autoConnect, isTrue);
      expect(updated.mode, ProtonSelectionMode.server);
    });

    test('unknown persisted mode falls back to fastest', () async {
      final store = _InMemoryPrefsStore();
      store.values[ProtonVpnPrefsKeys.mode] = 'quantum-warp';

      final loaded = await ProtonVpnPreferences.load(store);
      expect(loaded.mode, ProtonSelectionMode.fastest);
    });
  });

  group('ProtonVpnService.selectBestServer', () {
    test('returns null when no online servers exist', () {
      expect(
        ProtonVpnService.selectBestServer(
          const [],
          const ProtonVpnPreferences(),
        ),
        isNull,
      );

      final offlineServers = [
        _server(id: 'off-1', name: 'NL#1', status: 0),
        _server(id: 'off-2', name: 'NL#2', status: 1, physicalStatus: 0),
        _server(id: 'off-3', name: 'NL#3', status: 1, physicalServers: const []),
      ];
      expect(
        ProtonVpnService.selectBestServer(
          offlineServers,
          const ProtonVpnPreferences(),
        ),
        isNull,
      );
    });

    test('fastest picks lowest score, then lowest load, then name', () {
      final servers = [
        _server(id: 'a', name: 'NL#3', score: 1.5, load: 10),
        _server(id: 'b', name: 'NL#2', score: 1.0, load: 40),
        _server(id: 'c', name: 'CH#2', score: 1.0, load: 20),
        _server(id: 'd', name: 'CH#1', score: 1.0, load: 20),
        _server(id: 'e', name: 'DE#1', score: 0.1, load: 1, status: 0),
      ];

      final picked = ProtonVpnService.selectBestServer(
        servers,
        const ProtonVpnPreferences(mode: ProtonSelectionMode.fastest),
      );
      expect(picked?.id, 'd');
    });

    test('country matches case-insensitively and falls back to overall best', () {
      final servers = [
        _server(id: 'fast-nl', name: 'NL#1', exitCountry: 'NL', score: 0.5, load: 10),
        _server(id: 'slow-ch', name: 'CH#1', exitCountry: 'CH', score: 2.0, load: 30),
        _server(id: 'fast-ch', name: 'CH#2', exitCountry: 'CH', score: 1.2, load: 25),
        _server(id: 'off-us', name: 'US#1', exitCountry: 'US', score: 0.1, status: 0),
      ];

      final matched = ProtonVpnService.selectBestServer(
        servers,
        const ProtonVpnPreferences(
          mode: ProtonSelectionMode.country,
          country: 'ch',
        ),
      );
      expect(matched?.id, 'fast-ch');

      final fallback = ProtonVpnService.selectBestServer(
        servers,
        const ProtonVpnPreferences(
          mode: ProtonSelectionMode.country,
          country: 'US',
        ),
      );
      expect(fallback?.id, 'fast-nl');
    });

    test('server picks exact online serverId, then country best, then overall best', () {
      final servers = [
        _server(id: 'overall-best', name: 'NL#1', exitCountry: 'NL', score: 0.4),
        _server(id: 'ch-best', name: 'CH#1', exitCountry: 'CH', score: 1.0),
        _server(id: 'ch-exact', name: 'CH#2', exitCountry: 'CH', score: 3.0),
        _server(id: 'ch-off', name: 'CH#3', exitCountry: 'CH', score: 0.1, status: 0),
      ];

      final exact = ProtonVpnService.selectBestServer(
        servers,
        const ProtonVpnPreferences(
          mode: ProtonSelectionMode.server,
          country: 'CH',
          serverId: 'ch-exact',
        ),
      );
      expect(exact?.id, 'ch-exact');

      final countryFallback = ProtonVpnService.selectBestServer(
        servers,
        const ProtonVpnPreferences(
          mode: ProtonSelectionMode.server,
          country: 'CH',
          serverId: 'ch-off',
        ),
      );
      expect(countryFallback?.id, 'ch-best');

      final overallFallback = ProtonVpnService.selectBestServer(
        servers,
        const ProtonVpnPreferences(
          mode: ProtonSelectionMode.server,
          country: 'JP',
          serverId: 'missing',
        ),
      );
      expect(overallFallback?.id, 'overall-best');
    });
  });

  group('ProtonVpnService init and auto-connect', () {
    test('restores session, userVpn, proxy creds, and prefs without auto-connecting', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      final session = _sampleSession();
      final user = _userVpn(maxTier: 2);
      final creds = _creds(expiresAt: fixedNow.add(const Duration(minutes: 20)));
      await storage.writeSession(session);
      await storage.writeUserVpn(user);
      await storage.writeProxyCredentials(creds);
      await const ProtonVpnPreferences(
        enabled: true,
        autoConnect: false,
        mode: ProtonSelectionMode.country,
        country: 'CH',
      ).save(prefsStore);

      final api = ProtonApi(
        client: MockClient((_) async => _jsonResponse({'Code': 500}, statusCode: 500)),
        storage: storage,
        clock: () => fixedNow,
      );
      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();

      expect(service.state.isAuthenticated, isTrue);
      expect(service.state.userVpn?.planName, 'vpnplus');
      expect(service.state.credentialsExpiresAt, creds.expiresAt);
      expect(service.state.preferences.mode, ProtonSelectionMode.country);
      expect(service.state.preferences.country, 'CH');
      expect(service.state.isConnected, isFalse);
      expect(proxy.startCalls, 0);
    });

    test('does not auto-connect when allowAutoConnect is false or unauthenticated', () async {
      final storage1 = ProtonStorage(store: _InMemoryStore());
      final prefs1 = _InMemoryPrefsStore();
      final proxy1 = _FakeLocalProxy();
      await storage1.writeSession(_sampleSession());
      await const ProtonVpnPreferences(autoConnect: true).save(prefs1);

      final service1 = ProtonVpnService(
        storage: storage1,
        api: ProtonApi(
          client: MockClient((_) async => _jsonResponse({'Code': 500}, statusCode: 500)),
          storage: storage1,
          clock: () => fixedNow,
        ),
        proxy: proxy1,
        prefsStore: prefs1,
        clock: () => fixedNow,
      );
      addTearDown(service1.dispose);

      await service1.init(allowAutoConnect: false);
      expect(service1.state.isAuthenticated, isTrue);
      expect(service1.state.isConnected, isFalse);
      expect(proxy1.startCalls, 0);

      final storage2 = ProtonStorage(store: _InMemoryStore());
      final prefs2 = _InMemoryPrefsStore();
      final proxy2 = _FakeLocalProxy();
      await const ProtonVpnPreferences(autoConnect: true).save(prefs2);

      final service2 = ProtonVpnService(
        storage: storage2,
        api: ProtonApi(
          client: MockClient((_) async => _jsonResponse({'Code': 500}, statusCode: 500)),
          storage: storage2,
          clock: () => fixedNow,
        ),
        proxy: proxy2,
        prefsStore: prefs2,
        clock: () => fixedNow,
      );
      addTearDown(service2.dispose);

      await service2.init(allowAutoConnect: true);
      expect(service2.state.isAuthenticated, isFalse);
      expect(service2.state.isConnected, isFalse);
      expect(proxy2.startCalls, 0);
    });

    test('auto-connects when autoConnect is true and session is valid', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(minutes: 20))),
      );
      await const ProtonVpnPreferences(autoConnect: true).save(prefsStore);

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'ch-1',
                  name: 'CH#1',
                  exitCountry: 'CH',
                  tier: 2,
                  score: 0.5,
                ),
              ],
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );
      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();

      expect(service.state.status, ProtonVpnStatus.connected);
      expect(service.state.isConnected, isTrue);
      expect(service.state.activeServer?.id, 'ch-1');
      expect(service.activeEndpoint, 'http://127.0.0.1:${proxy.fakePort}');
      expect(proxy.startCalls, 1);
    });

    test('auto-connect failure transitions to error without throwing', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await const ProtonVpnPreferences(autoConnect: true).save(prefsStore);

      final api = ProtonApi(
        client: MockClient((_) async => _jsonResponse(
              {'Code': 500, 'Error': 'Servers unavailable'},
              statusCode: 500,
            )),
        storage: storage,
        clock: () => fixedNow,
      );
      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await expectLater(service.init(), completes);
      expect(service.state.status, ProtonVpnStatus.error);
      expect(service.state.localEndpoint, isNull);
      expect(service.state.errorMessage, contains('Servers unavailable'));
    });
  });

  group('ProtonVpnService auth lifecycle', () {
    test('login without 2FA marks authenticated and fetches userVpn', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();
      final api = _StubProtonApi(storage: storage, clock: () => fixedNow)
        ..nextLoginResult = ProtonAuthSuccess(
          session: _sampleSession(),
          requiresTwoFactor: false,
        )
        ..stubUserVpn = _userVpn(maxTier: 2, planName: 'vpnplus');

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      final result = await service.login(username: 'jakubqa', password: 'pw');

      expect(result, isA<ProtonAuthSuccess>());
      expect(service.state.isAuthenticated, isTrue);
      expect(api.fetchUserVpnCalls, 1);
      expect(service.state.userVpn?.planName, 'vpnplus');
    });

    test('login requiring 2FA defers fetchUserVpn until submitTwoFactor', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();
      final api = _StubProtonApi(storage: storage, clock: () => fixedNow)
        ..nextLoginResult = ProtonAuthSuccess(
          session: _sampleSession(
            scopes: const ['twofactor', 'vpn'],
            twoFactorEnabled: true,
          ),
          requiresTwoFactor: true,
        )
        ..stubUserVpn = _userVpn(maxTier: 0, planName: 'free');

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      final result = await service.login(username: 'jakubqa', password: 'pw');

      expect(result, isA<ProtonAuthSuccess>());
      expect((result as ProtonAuthSuccess).requiresTwoFactor, isTrue);
      expect(service.state.isAuthenticated, isFalse);
      expect(api.fetchUserVpnCalls, 0);
      expect(service.state.userVpn, isNull);

      await service.submitTwoFactor('654321');
      expect(service.state.isAuthenticated, isTrue);
      expect(api.submitTwoFactorCalls, 1);
      expect(api.lastTwoFactorCode, '654321');
      expect(api.fetchUserVpnCalls, 1);
      expect(service.state.userVpn?.isFree, isTrue);
    });

    test('logout disconnects proxy, wipes storage, and resets state', () async {
      final rawStore = _InMemoryStore();
      final storage = ProtonStorage(store: rawStore);
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      final session = _sampleSession();
      await storage.writeSession(session);
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(minutes: 20))),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                ),
              ],
            });
          }
          if (request.url.path == '/api/auth/v4') {
            return _jsonResponse({'Code': 1000});
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();
      expect(service.state.isConnected, isTrue);

      await service.logout();

      expect(proxy.isRunning, isFalse);
      expect(proxy.stopCalls, greaterThanOrEqualTo(1));
      expect(rawStore.values, isEmpty);
      expect(service.state.status, ProtonVpnStatus.disconnected);
      expect(service.state.isAuthenticated, isFalse);
      expect(service.state.servers, isEmpty);
      expect(service.state.userVpn, isNull);
      expect(service.state.activeServer, isNull);
      expect(service.state.localEndpoint, isNull);
      expect(service.state.preferences.enabled, isFalse);
      expect(prefsStore.values[ProtonVpnPrefsKeys.enabled], isFalse);
    });
  });

  group('ProtonVpnService connection lifecycle', () {
    test('connect while unauthenticated sets error and leaves localEndpoint null', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      final service = ProtonVpnService(
        storage: storage,
        api: ProtonApi(
          client: MockClient((_) async => _jsonResponse({'Code': 500}, statusCode: 500)),
          storage: storage,
          clock: () => fixedNow,
        ),
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.connect();

      expect(service.state.status, ProtonVpnStatus.error);
      expect(service.state.localEndpoint, isNull);
      expect(service.activeEndpoint, isNull);
      expect(proxy.startCalls, 0);
    });

    test('connect uses valid cached credentials and filters servers by maxTier', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();
      var tokenCalls = 0;

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 0, planName: 'free'));
      await storage.writeProxyCredentials(
        _creds(
          username: 'cached-user',
          expiresAt: fixedNow.add(const Duration(minutes: 15)),
        ),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v1/browser/token') {
            tokenCalls++;
            return _jsonResponse({
              'Code': 1000,
              'Username': 'fresh-user',
              'Password': 'fresh-password',
              'Expire': 1200,
            });
          }
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'paid-fast',
                  name: 'CH#1',
                  exitCountry: 'CH',
                  tier: 2,
                  score: 0.1,
                ),
                _logicalServerJson(
                  id: 'free-ok',
                  name: 'NL-FREE#1',
                  exitCountry: 'NL',
                  tier: 0,
                  score: 1.0,
                ),
              ],
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();

      expect(tokenCalls, 0);
      expect(proxy.activeCredentials?.username, 'cached-user');
      expect(service.state.activeServer?.id, 'free-ok');
      expect(service.availableServers.map((s) => s.id), ['free-ok']);
      expect(service.activeEndpoint, 'http://127.0.0.1:${proxy.fakePort}');
      expect(prefsStore.values[ProtonVpnPrefsKeys.enabled], isTrue);
    });

    test('connect fetches browser token when cached credentials expire within margin', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();
      var tokenCalls = 0;

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(
          username: 'expiring-user',
          expiresAt: fixedNow.add(const Duration(seconds: 90)),
        ),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v1/browser/token') {
            tokenCalls++;
            return _jsonResponse({
              'Code': 1000,
              'Username': 'fresh-user',
              'Password': 'fresh-password',
              'Expire': 1200,
            });
          }
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                ),
              ],
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
        tokenRefreshMargin: const Duration(minutes: 2),
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();

      expect(tokenCalls, 1);
      expect(proxy.activeCredentials?.username, 'fresh-user');
      expect(service.state.isConnected, isTrue);
    });

    test('concurrent connect calls share one flight and start proxy once', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy()..startGate = Completer<void>();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(minutes: 20))),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                ),
              ],
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();

      final f1 = service.connect();
      final f2 = service.connect();
      await Future<void>.delayed(Duration.zero);
      proxy.startGate!.complete();
      await Future.wait([f1, f2]);

      expect(proxy.startCalls, 1);
      expect(service.state.isConnected, isTrue);
    });

    test('setSelectionMode while connected switches server without restarting proxy', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(minutes: 20))),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                  score: 0.5,
                ),
                _logicalServerJson(
                  id: 'ch-1',
                  name: 'CH#1',
                  exitCountry: 'CH',
                  tier: 2,
                  score: 1.5,
                ),
              ],
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();
      final initialEndpoint = service.activeEndpoint;
      expect(service.state.activeServer?.id, 'nl-1');
      expect(proxy.startCalls, 1);

      await service.setSelectionMode(ProtonSelectionMode.country, country: 'ch');

      expect(proxy.startCalls, 1);
      expect(proxy.updateUpstreamCalls, 1);
      expect(proxy.activeServer?.id, 'ch-1');
      expect(service.state.activeServer?.id, 'ch-1');
      expect(service.activeEndpoint, initialEndpoint);
      expect(prefsStore.values[ProtonVpnPrefsKeys.mode], 'country');
      expect(prefsStore.values[ProtonVpnPrefsKeys.country], 'CH');
    });

    test('setAutoConnect persists preference and notifies listeners', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      final service = ProtonVpnService(
        storage: storage,
        api: ProtonApi(
          client: MockClient((_) async => _jsonResponse({'Code': 404}, statusCode: 404)),
          storage: storage,
          clock: () => fixedNow,
        ),
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      var notifications = 0;
      service.addListener(() => notifications++);

      await service.setAutoConnect(true);
      expect(service.state.preferences.autoConnect, isTrue);
      expect(prefsStore.values[ProtonVpnPrefsKeys.autoConnect], isTrue);
      expect(notifications, 1);
    });

    test('disconnect stops proxy, clears endpoint/server, and persists enabled false', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(minutes: 20))),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                ),
              ],
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();
      expect(service.state.isConnected, isTrue);

      await service.disconnect();

      expect(proxy.isRunning, isFalse);
      expect(proxy.stopCalls, 1);
      expect(service.state.status, ProtonVpnStatus.disconnected);
      expect(service.state.activeServer, isNull);
      expect(service.state.localEndpoint, isNull);
      expect(service.activeEndpoint, isNull);
      expect(service.state.preferences.enabled, isFalse);
      expect(prefsStore.values[ProtonVpnPrefsKeys.enabled], isFalse);
    });

    test('toggle connects when disconnected and disconnects when connected', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(minutes: 20))),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                ),
              ],
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      expect(service.state.isConnected, isFalse);

      await service.toggle();
      expect(service.state.isConnected, isTrue);

      await service.toggle();
      expect(service.state.isConnected, isFalse);
    });
  });

  group('ProtonVpnService credential refresh and dispose', () {
    test('refreshCredentials(force: true) fetches token and hot-updates proxy', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(
          username: 'old-user',
          expiresAt: fixedNow.add(const Duration(minutes: 20)),
        ),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                ),
              ],
            });
          }
          if (request.url.path == '/api/vpn/v1/browser/token') {
            return _jsonResponse({
              'Code': 1000,
              'Username': 'new-user',
              'Password': 'new-password',
              'Expire': 1800,
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();

      final refreshed = await service.refreshCredentials(force: true);
      expect(refreshed, isNotNull);
      expect(refreshed!.username, 'new-user');
      expect(proxy.activeCredentials?.username, 'new-user');
      expect(proxy.updateUpstreamCalls, 1);
      expect(
        service.state.credentialsExpiresAt,
        fixedNow.add(const Duration(seconds: 1800)),
      );
    });

    test('invalid refresh token (code 10013) disconnects and marks unauthenticated', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(minutes: 20))),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                ),
              ],
            });
          }
          if (request.url.path == '/api/vpn/v1/browser/token') {
            return _jsonResponse(
              {'Code': 401, 'Error': 'Invalid access token'},
              statusCode: 401,
            );
          }
          if (request.url.path == '/api/auth/refresh') {
            return _jsonResponse(
              {'Code': 10013, 'Error': 'Invalid refresh token'},
              statusCode: 400,
            );
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();
      expect(service.state.isConnected, isTrue);

      final result = await service.refreshCredentials(force: true);
      expect(result, isNull);
      expect(service.state.isConnected, isFalse);
      expect(service.state.isAuthenticated, isFalse);
      expect(service.state.credentialsExpiresAt, isNull);
      expect(proxy.isRunning, isFalse);
    });

    test('transient refresh error returns null without crashing or disconnecting', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(minutes: 20))),
      );

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                ),
              ],
            });
          }
          if (request.url.path == '/api/vpn/v1/browser/token') {
            return _jsonResponse(
              {'Code': 503, 'Error': 'Service unavailable'},
              statusCode: 503,
            );
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();

      final result = await service.refreshCredentials(force: true);
      expect(result, isNull);
      expect(service.state.isConnected, isTrue);
      expect(service.state.isAuthenticated, isTrue);
    });

    test('dispose cancels refresh timer and stops proxy cleanly', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(milliseconds: 50))),
      );

      var tokenCalls = 0;
      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                ),
              ],
            });
          }
          if (request.url.path == '/api/vpn/v1/browser/token') {
            tokenCalls++;
            return _jsonResponse({
              'Code': 1000,
              'Username': 'tok-user',
              'Password': 'tok-password',
              'Expire': 1,
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
        tokenRefreshMargin: Duration.zero,
        minRefreshDelay: const Duration(milliseconds: 20),
      );

      await service.init();
      await service.connect();
      final tokenCallsBeforeDispose = tokenCalls;

      service.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(proxy.isRunning, isFalse);
      expect(proxy.stopCalls, greaterThanOrEqualTo(1));
      expect(tokenCalls, tokenCallsBeforeDispose);
    });

    test('triggers connection pool reset hooks on connect, server switch, and disconnect', () async {
      final store = _InMemoryStore();
      final storage = ProtonStorage(store: store);
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();
      final fixedNow = DateTime.utc(2026, 4, 1, 12, 0, 0);

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(_creds(expiresAt: fixedNow.add(const Duration(hours: 2))));

      final api = ProtonApi(
        client: MockClient((request) async {
          if (request.url.path == '/api/vpn/v2/logicals') {
            return _jsonResponse({
              'Code': 1000,
              'LogicalServers': [
                _logicalServerJson(
                  id: 'nl-1',
                  name: 'NL#1',
                  exitCountry: 'NL',
                  tier: 2,
                  score: 1.0,
                ),
                _logicalServerJson(
                  id: 'ch-1',
                  name: 'CH#1',
                  exitCountry: 'CH',
                  tier: 2,
                  score: 2.0,
                ),
              ],
            });
          }
          return _jsonResponse({'Code': 404}, statusCode: 404);
        }),
        storage: storage,
        clock: () => fixedNow,
      );

      var instanceResetCalls = 0;
      var staticResetCalls = 0;
      void staticHook() => staticResetCalls++;
      ProtonVpnService.registerConnectionPoolResetHook(staticHook);
      addTearDown(() => ProtonVpnService.unregisterConnectionPoolResetHook(staticHook));

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
        onResetConnectionPools: () => instanceResetCalls++,
      );
      addTearDown(service.dispose);

      await service.init();
      expect(instanceResetCalls, 0);
      expect(staticResetCalls, 0);

      // Disconnecting while already disconnected does not churn pools.
      await service.disconnect();
      expect(instanceResetCalls, 0);
      expect(staticResetCalls, 0);

      // Connect resets pools.
      await service.connect();
      expect(service.state.isConnected, isTrue);
      expect(instanceResetCalls, 1);
      expect(staticResetCalls, 1);

      // Hot-swapping server resets pools.
      await service.setSelectionMode(ProtonSelectionMode.country, country: 'CH');
      expect(service.state.activeServer?.id, 'ch-1');
      expect(instanceResetCalls, 2);
      expect(staticResetCalls, 2);

      // Disconnect resets pools.
      await service.disconnect();
      expect(service.state.isConnected, isFalse);
      expect(instanceResetCalls, 3);
      expect(staticResetCalls, 3);
      expect(proxy.stopReasons, <String?>['disconnect', 'disconnect']);
    });

    test('passes stop reason on disconnect, logout, and dispose', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      await storage.writeSession(_sampleSession());
      final proxy = _FakeLocalProxy();
      final service = ProtonVpnService(
        storage: storage,
        api: _StubProtonApi(storage: storage),
        proxy: proxy,
        prefsStore: _InMemoryPrefsStore(),
      );

      await service.init();
      await service.disconnect();
      await service.logout();
      service.dispose();

      expect(proxy.stopReasons, <String?>['disconnect', 'logout', 'dispose']);
    });
  });

  group('ProtonVpnService changeServerToDifferentCountry', () {
    ProtonApi apiWithServers(
      ProtonStorage storage,
      List<Map<String, dynamic>> servers,
    ) =>
        ProtonApi(
          client: MockClient((request) async {
            if (request.url.path == '/api/vpn/v2/logicals') {
              return _jsonResponse({
                'Code': 1000,
                'LogicalServers': servers,
              });
            }
            if (request.url.path == '/api/auth/v4') {
              return _jsonResponse({'Code': 1000});
            }
            return _jsonResponse({'Code': 404}, statusCode: 404);
          }),
          storage: storage,
          clock: () => fixedNow,
        );

    test('hot-swaps to fastest server in a different country and keeps fastest mode', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(hours: 2))),
      );

      final api = apiWithServers(storage, [
        _logicalServerJson(id: 'us-1', name: 'US#1', exitCountry: 'US', tier: 2, score: 0.5),
        _logicalServerJson(id: 'nl-slow', name: 'NL#2', exitCountry: 'NL', tier: 2, score: 1.8),
        _logicalServerJson(id: 'nl-fast', name: 'NL#1', exitCountry: 'NL', tier: 2, score: 1.0),
        _logicalServerJson(id: 'ca-1', name: 'CA#1', exitCountry: 'CA', tier: 2, score: 2.0),
      ]);

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();
      expect(service.state.activeServer?.id, 'us-1');
      expect(proxy.startCalls, 1);
      expect(proxy.stopCalls, 0);

      final switched = await service.changeServerToDifferentCountry();
      expect(switched, isTrue);
      expect(service.state.activeServer?.id, 'nl-fast');
      expect(service.state.preferences.mode, ProtonSelectionMode.fastest);
      expect(proxy.startCalls, 1);
      expect(proxy.stopCalls, 0);
      expect(proxy.updateUpstreamCalls, 1);
    });

    test('cycles through all distinct countries and wraps cleanly without repeating current', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(hours: 2))),
      );

      final api = apiWithServers(storage, [
        _logicalServerJson(id: 'us-1', name: 'US#1', exitCountry: 'US', tier: 2, score: 0.5),
        _logicalServerJson(id: 'nl-1', name: 'NL#1', exitCountry: 'NL', tier: 2, score: 1.0),
        _logicalServerJson(id: 'ca-1', name: 'CA#1', exitCountry: 'CA', tier: 2, score: 1.5),
      ]);

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();
      expect(service.state.activeServer?.exitCountry, 'US');

      expect(await service.changeServerToDifferentCountry(), isTrue);
      expect(service.state.activeServer?.exitCountry, 'NL');

      expect(await service.changeServerToDifferentCountry(), isTrue);
      expect(service.state.activeServer?.exitCountry, 'CA');

      // All 3 visited: wraps around and picks fastest country != CA (which is US).
      expect(await service.changeServerToDifferentCountry(), isTrue);
      expect(service.state.activeServer?.exitCountry, 'US');

      expect(await service.changeServerToDifferentCountry(), isTrue);
      expect(service.state.activeServer?.exitCountry, 'NL');
    });

    test('returns false when only one online country is available', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(hours: 2))),
      );

      final api = apiWithServers(storage, [
        _logicalServerJson(id: 'us-1', name: 'US#1', exitCountry: 'US', tier: 2, score: 0.5),
        _logicalServerJson(id: 'us-2', name: 'US#2', exitCountry: 'US', tier: 2, score: 1.0),
        _logicalServerJson(id: 'nl-off', name: 'NL#1', exitCountry: 'NL', tier: 2, score: 0.1, status: 0),
      ]);

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();
      expect(service.state.activeServer?.id, 'us-1');

      final switched = await service.changeServerToDifferentCountry();
      expect(switched, isFalse);
      expect(service.state.activeServer?.id, 'us-1');
      expect(proxy.startCalls, 1);
      expect(proxy.stopCalls, 0);
      expect(proxy.updateUpstreamCalls, 0);
    });

    test('clears override and visited set when leaving fastest mode or logging out', () async {
      final storage = ProtonStorage(store: _InMemoryStore());
      final prefsStore = _InMemoryPrefsStore();
      final proxy = _FakeLocalProxy();

      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(hours: 2))),
      );

      final api = apiWithServers(storage, [
        _logicalServerJson(id: 'us-1', name: 'US#1', exitCountry: 'US', tier: 2, score: 0.5),
        _logicalServerJson(id: 'nl-1', name: 'NL#1', exitCountry: 'NL', tier: 2, score: 1.0),
        _logicalServerJson(id: 'ca-1', name: 'CA#1', exitCountry: 'CA', tier: 2, score: 1.5),
      ]);

      final service = ProtonVpnService(
        storage: storage,
        api: api,
        proxy: proxy,
        prefsStore: prefsStore,
        clock: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.init();
      await service.connect();
      expect(service.state.activeServer?.exitCountry, 'US');

      await service.changeServerToDifferentCountry();
      expect(service.state.activeServer?.exitCountry, 'NL');

      // Reconnecting while still in fastest mode respects the override (NL).
      await service.disconnect();
      await service.connect();
      expect(service.state.activeServer?.exitCountry, 'NL');

      // Leaving fastest mode clears override & visited set.
      await service.setSelectionMode(ProtonSelectionMode.country, country: 'CA');
      expect(service.state.activeServer?.exitCountry, 'CA');

      await service.setSelectionMode(ProtonSelectionMode.fastest);
      expect(service.state.activeServer?.exitCountry, 'US');

      // Hop to NL, then logout: re-login + connect starts fresh at US.
      await service.changeServerToDifferentCountry();
      expect(service.state.activeServer?.exitCountry, 'NL');

      await service.logout();
      await storage.writeSession(_sampleSession());
      await storage.writeUserVpn(_userVpn(maxTier: 2));
      await storage.writeProxyCredentials(
        _creds(expiresAt: fixedNow.add(const Duration(hours: 2))),
      );
      await service.init();
      await service.connect();
      expect(service.state.activeServer?.exitCountry, 'US');
    });

    test('selectBestServer honors preferredCountry in fastest mode with global fallback', () {
      final servers = [
        _server(id: 'us-1', name: 'US#1', exitCountry: 'US', score: 0.5),
        _server(id: 'nl-1', name: 'NL#1', exitCountry: 'NL', score: 1.5),
        _server(id: 'de-off', name: 'DE#1', exitCountry: 'DE', score: 0.1, status: 0),
      ];
      const prefs = ProtonVpnPreferences(mode: ProtonSelectionMode.fastest);

      expect(
        ProtonVpnService.selectBestServer(servers, prefs, preferredCountry: 'nl')?.id,
        'nl-1',
      );
      expect(
        ProtonVpnService.selectBestServer(servers, prefs, preferredCountry: 'DE')?.id,
        'us-1',
      );
    });
  });
}
