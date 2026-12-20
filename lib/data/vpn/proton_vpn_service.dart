import 'dart:async';
import 'dart:io' show stderr;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vyse_tv/data/vpn/proton_api.dart';
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_proxy.dart';
import 'package:vyse_tv/data/vpn/proton_storage.dart';

enum ProtonVpnStatus { disconnected, connecting, connected, error }

enum ProtonSelectionMode { fastest, country, server }

class ProtonVpnPrefsKeys {
  const ProtonVpnPrefsKeys._();

  static const String enabled = 'vpn.proton.enabled';
  static const String autoConnect = 'vpn.proton.autoConnect';
  static const String mode = 'vpn.proton.mode';
  static const String country = 'vpn.proton.country';
  static const String serverId = 'vpn.proton.serverId';
}

abstract interface class ProtonVpnPrefsStore {
  Future<bool?> getBool(String key);
  Future<void> setBool(String key, bool value);
  Future<String?> getString(String key);
  Future<void> setString(String key, String value);
  Future<void> remove(String key);
}

class SharedPreferencesProtonPrefsStore implements ProtonVpnPrefsStore {
  const SharedPreferencesProtonPrefsStore();

  @override
  Future<bool?> getBool(String key) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(key);
  }

  @override
  Future<void> setBool(String key, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
  }

  @override
  Future<String?> getString(String key) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(key);
  }

  @override
  Future<void> setString(String key, String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, value);
  }

  @override
  Future<void> remove(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(key);
  }
}

class ProtonVpnPreferences {
  const ProtonVpnPreferences({
    this.enabled = false,
    this.autoConnect = false,
    this.mode = ProtonSelectionMode.fastest,
    this.country,
    this.serverId,
  });

  final bool enabled;
  final bool autoConnect;
  final ProtonSelectionMode mode;
  final String? country;
  final String? serverId;

  ProtonVpnPreferences copyWith({
    bool? enabled,
    bool? autoConnect,
    ProtonSelectionMode? mode,
    String? country,
    bool clearCountry = false,
    String? serverId,
    bool clearServerId = false,
  }) {
    return ProtonVpnPreferences(
      enabled: enabled ?? this.enabled,
      autoConnect: autoConnect ?? this.autoConnect,
      mode: mode ?? this.mode,
      country: clearCountry ? null : (country ?? this.country),
      serverId: clearServerId ? null : (serverId ?? this.serverId),
    );
  }

  static Future<ProtonVpnPreferences> load(ProtonVpnPrefsStore store) async {
    final enabled = await store.getBool(ProtonVpnPrefsKeys.enabled) ?? false;
    final autoConnect =
        await store.getBool(ProtonVpnPrefsKeys.autoConnect) ?? false;
    final rawMode = await store.getString(ProtonVpnPrefsKeys.mode);
    final rawCountry = await store.getString(ProtonVpnPrefsKeys.country);
    final rawServerId = await store.getString(ProtonVpnPrefsKeys.serverId);

    var mode = ProtonSelectionMode.fastest;
    if (rawMode != null) {
      for (final candidate in ProtonSelectionMode.values) {
        if (candidate.name == rawMode) {
          mode = candidate;
          break;
        }
      }
    }

    final country = rawCountry != null && rawCountry.trim().isNotEmpty
        ? rawCountry.trim().toUpperCase()
        : null;
    final serverId = rawServerId != null && rawServerId.trim().isNotEmpty
        ? rawServerId.trim()
        : null;

    return ProtonVpnPreferences(
      enabled: enabled,
      autoConnect: autoConnect,
      mode: mode,
      country: country,
      serverId: serverId,
    );
  }

  Future<void> save(ProtonVpnPrefsStore store) async {
    await store.setBool(ProtonVpnPrefsKeys.enabled, enabled);
    await store.setBool(ProtonVpnPrefsKeys.autoConnect, autoConnect);
    await store.setString(ProtonVpnPrefsKeys.mode, mode.name);

    final trimmedCountry = country?.trim();
    if (trimmedCountry != null && trimmedCountry.isNotEmpty) {
      await store.setString(
        ProtonVpnPrefsKeys.country,
        trimmedCountry.toUpperCase(),
      );
    } else {
      await store.remove(ProtonVpnPrefsKeys.country);
    }

    final trimmedServerId = serverId?.trim();
    if (trimmedServerId != null && trimmedServerId.isNotEmpty) {
      await store.setString(ProtonVpnPrefsKeys.serverId, trimmedServerId);
    } else {
      await store.remove(ProtonVpnPrefsKeys.serverId);
    }
  }
}

class ProtonVpnState {
  const ProtonVpnState({
    this.status = ProtonVpnStatus.disconnected,
    this.isAuthenticated = false,
    this.userVpn,
    this.activeServer,
    this.localEndpoint,
    this.credentialsExpiresAt,
    this.errorMessage,
    this.preferences = const ProtonVpnPreferences(),
    this.servers = const <ProtonLogicalServer>[],
  });

  final ProtonVpnStatus status;
  final bool isAuthenticated;
  final ProtonUserVpn? userVpn;
  final ProtonLogicalServer? activeServer;
  final String? localEndpoint;
  final DateTime? credentialsExpiresAt;
  final String? errorMessage;
  final ProtonVpnPreferences preferences;
  final List<ProtonLogicalServer> servers;

  bool get isConnected =>
      status == ProtonVpnStatus.connected && localEndpoint != null;

  bool get isConnecting => status == ProtonVpnStatus.connecting;

  bool get isFreeUser => userVpn?.isFree ?? false;

  String get statusLabel {
    return switch (status) {
      ProtonVpnStatus.connecting => 'Connecting…',
      ProtonVpnStatus.connected => activeServer != null
          ? 'Connected — ${activeServer!.name} (${activeServer!.exitCountry})'
          : 'Connected',
      ProtonVpnStatus.error =>
        errorMessage != null && errorMessage!.isNotEmpty
            ? 'Error — $errorMessage'
            : 'Error',
      ProtonVpnStatus.disconnected => 'Disconnected',
    };
  }

  ProtonVpnState copyWith({
    ProtonVpnStatus? status,
    bool? isAuthenticated,
    ProtonUserVpn? userVpn,
    bool clearUserVpn = false,
    ProtonLogicalServer? activeServer,
    bool clearActiveServer = false,
    String? localEndpoint,
    bool clearLocalEndpoint = false,
    DateTime? credentialsExpiresAt,
    bool clearCredentialsExpiresAt = false,
    String? errorMessage,
    bool clearErrorMessage = false,
    ProtonVpnPreferences? preferences,
    List<ProtonLogicalServer>? servers,
  }) {
    return ProtonVpnState(
      status: status ?? this.status,
      isAuthenticated: isAuthenticated ?? this.isAuthenticated,
      userVpn: clearUserVpn ? null : (userVpn ?? this.userVpn),
      activeServer:
          clearActiveServer ? null : (activeServer ?? this.activeServer),
      localEndpoint:
          clearLocalEndpoint ? null : (localEndpoint ?? this.localEndpoint),
      credentialsExpiresAt: clearCredentialsExpiresAt
          ? null
          : (credentialsExpiresAt ?? this.credentialsExpiresAt),
      errorMessage:
          clearErrorMessage ? null : (errorMessage ?? this.errorMessage),
      preferences: preferences ?? this.preferences,
      servers: servers ?? this.servers,
    );
  }
}

class ProtonVpnService extends ChangeNotifier {
  static final ProtonVpnService instance = ProtonVpnService();

  static const int _codeInvalidRefreshToken = 10013;
  static const Duration _refreshRetryDelay = Duration(seconds: 30);

  static final List<VoidCallback> _connectionPoolResetHooks = <VoidCallback>[];

  /// Registers a callback invoked whenever the VPN connects, disconnects, or switches server.
  static void registerConnectionPoolResetHook(VoidCallback hook) {
    if (!_connectionPoolResetHooks.contains(hook)) {
      _connectionPoolResetHooks.add(hook);
    }
  }

  /// Removes a previously registered connection pool reset hook.
  static void unregisterConnectionPoolResetHook(VoidCallback hook) {
    _connectionPoolResetHooks.remove(hook);
  }

  static void _defaultProxyLog(String message) {
    stderr.writeln('[proton-proxy] $message');
  }

  ProtonVpnService({
    ProtonStorage? storage,
    ProtonApi? api,
    ProtonLocalProxy? proxy,
    ProtonVpnPrefsStore? prefsStore,
    DateTime Function()? clock,
    Duration serverCacheTtl = const Duration(minutes: 10),
    Duration tokenRefreshMargin = const Duration(minutes: 2),
    Duration minRefreshDelay = const Duration(seconds: 5),
    void Function(String message)? onLog,
    VoidCallback? onResetConnectionPools,
  })  : _storage = storage ?? ProtonStorage(),
        _clock = clock ?? DateTime.now,
        _proxy = proxy ?? ProtonLocalProxy(onLog: onLog ?? _defaultProxyLog),
        _prefsStore = prefsStore ?? const SharedPreferencesProtonPrefsStore(),
        _serverCacheTtl = serverCacheTtl,
        _tokenRefreshMargin = tokenRefreshMargin,
        _minRefreshDelay = minRefreshDelay,
        _onResetConnectionPools = onResetConnectionPools,
        _ownsApi = api == null {
    _api = api ?? ProtonApi(storage: _storage, clock: _clock);
    _proxy.onAuthRequired = () => refreshCredentials(force: true);
  }

  final ProtonStorage _storage;
  final DateTime Function() _clock;
  late final ProtonApi _api;
  final bool _ownsApi;
  final ProtonLocalProxy _proxy;
  final ProtonVpnPrefsStore _prefsStore;
  final Duration _serverCacheTtl;
  final Duration _tokenRefreshMargin;
  final Duration _minRefreshDelay;
  final VoidCallback? _onResetConnectionPools;

  ProtonVpnState _state = const ProtonVpnState();
  ProtonProxyCredentials? _cachedCredentials;
  DateTime? _serversFetchedAt;
  final Set<String> _visitedFastestCountries = <String>{};
  String? _fastestCountryOverride;
  Timer? _refreshTimer;
  Future<void>? _connectInFlight;
  Future<ProtonProxyCredentials?>? _credsRefreshInFlight;
  int _epoch = 0;
  int? _authInvalidatedEpoch;
  bool _disposed = false;

  ProtonVpnState get state => _state;

  String? get activeEndpoint => _state.isConnected ? _state.localEndpoint : null;

  String? get activeHostPort => state.isConnected ? _proxy.hostPort : null;

  ProtonApi get api => _api;

  ProtonStorage get storage => _storage;

  ProtonLocalProxy get proxy => _proxy;

  List<ProtonLogicalServer> get availableServers => _state.servers;

  List<String> get availableCountries {
    final countries = <String>{};
    for (final server in _state.servers) {
      final code = server.exitCountry.trim().toUpperCase();
      if (code.isNotEmpty) {
        countries.add(code);
      }
    }
    final sorted = countries.toList()..sort();
    return sorted;
  }

  Future<void> init({bool allowAutoConnect = true}) async {
    final prefs = await ProtonVpnPreferences.load(_prefsStore);
    await _api.restoreSession();
    final userVpn = await _storage.readUserVpn();
    final proxyCreds = await _storage.readProxyCredentials();
    if (_disposed) return;
    _cachedCredentials = proxyCreds;

    final hasCompleteSession =
        _api.isAuthenticated && !(_api.session?.requiresTwoFactor ?? false);

    _state = _state.copyWith(
      isAuthenticated: hasCompleteSession,
      userVpn: userVpn,
      clearUserVpn: userVpn == null,
      credentialsExpiresAt: proxyCreds?.expiresAt,
      clearCredentialsExpiresAt: proxyCreds == null,
      preferences: prefs,
    );
    _notify();

    if (allowAutoConnect && prefs.autoConnect && hasCompleteSession) {
      await connect();
    }
  }

  Future<ProtonAuthResult> login({
    required String username,
    required String password,
    String? humanVerificationToken,
    String? humanVerificationType,
  }) async {
    final result = await _api.login(
      username: username,
      password: password,
      humanVerificationToken: humanVerificationToken,
      humanVerificationType: humanVerificationType,
    );

    if (result is ProtonAuthSuccess) {
      _state = _state.copyWith(
        isAuthenticated: !result.requiresTwoFactor,
        clearErrorMessage: true,
      );
      if (!result.requiresTwoFactor) {
        await _refreshUserVpnBestEffort();
      }
      _notify();
    }

    return result;
  }

  Future<void> submitTwoFactor(String totpCode) async {
    await _api.submitTwoFactor(totpCode);
    _state = _state.copyWith(
      isAuthenticated: true,
      clearErrorMessage: true,
    );
    await _refreshUserVpnBestEffort();
    _notify();
  }

  Future<void> logout() async {
    _epoch++;
    _connectInFlight = null;
    await disconnect(reason: 'logout');
    try {
      await _api.logout();
    } finally {
      _cachedCredentials = null;
      _serversFetchedAt = null;
      _clearFastestOverride();
      final nextPrefs = _state.preferences.copyWith(enabled: false);
      await nextPrefs.save(_prefsStore);
      if (!_disposed) {
        _state = ProtonVpnState(
          status: ProtonVpnStatus.disconnected,
          isAuthenticated: false,
          preferences: nextPrefs,
        );
        _notify();
      }
    }
  }

  static int _compareServers(ProtonLogicalServer a, ProtonLogicalServer b) {
    final scoreCmp = a.score.compareTo(b.score);
    if (scoreCmp != 0) return scoreCmp;
    final loadCmp = a.load.compareTo(b.load);
    if (loadCmp != 0) return loadCmp;
    return a.name.compareTo(b.name);
  }

  static ProtonLogicalServer? selectBestServer(
    List<ProtonLogicalServer> servers,
    ProtonVpnPreferences prefs, {
    String? preferredCountry,
  }) {
    final online = servers.where((s) => s.isOnline).toList();
    if (online.isEmpty) return null;

    ProtonLogicalServer bestIn(List<ProtonLogicalServer> candidates) {
      var best = candidates.first;
      for (var i = 1; i < candidates.length; i++) {
        final candidate = candidates[i];
        if (_compareServers(candidate, best) < 0) {
          best = candidate;
        }
      }
      return best;
    }

    ProtonLogicalServer? bestForCountry(String? rawCountry) {
      final target = rawCountry?.trim().toUpperCase();
      if (target == null || target.isEmpty) return null;
      final matching = online
          .where((s) => s.exitCountry.trim().toUpperCase() == target)
          .toList();
      if (matching.isEmpty) return null;
      return bestIn(matching);
    }

    switch (prefs.mode) {
      case ProtonSelectionMode.server:
        final targetId = prefs.serverId?.trim();
        if (targetId != null && targetId.isNotEmpty) {
          for (final server in online) {
            if (server.id == targetId) return server;
          }
        }
        return bestForCountry(prefs.country) ?? bestIn(online);
      case ProtonSelectionMode.country:
        return bestForCountry(prefs.country) ?? bestIn(online);
      case ProtonSelectionMode.fastest:
        return bestForCountry(preferredCountry) ?? bestIn(online);
    }
  }

  void _clearFastestOverride() {
    _visitedFastestCountries.clear();
    _fastestCountryOverride = null;
  }

  /// Cycles Fastest mode to the fastest online server in a different country.
  ///
  /// Returns `true` when another country was selected, or `false` when no
  /// alternative country is available (without disrupting the active proxy).
  Future<bool> changeServerToDifferentCountry() async {
    final myEpoch = _epoch;
    final servers = await refreshServers();
    if (_isStale(myEpoch)) return false;

    final online = servers.where((s) => s.isOnline).toList();
    if (online.isEmpty) return false;

    final bestByCountry = <String, ProtonLogicalServer>{};
    for (final server in online) {
      final code = server.exitCountry.trim().toUpperCase();
      if (code.isEmpty) continue;
      final existing = bestByCountry[code];
      if (existing == null || _compareServers(server, existing) < 0) {
        bestByCountry[code] = server;
      }
    }

    if (bestByCountry.length <= 1) return false;

    final rawCurrent =
        _state.activeServer?.exitCountry ?? _fastestCountryOverride;
    final normalizedCurrent = rawCurrent?.trim().toUpperCase();
    final currentCountry = (normalizedCurrent != null && normalizedCurrent.isNotEmpty)
        ? normalizedCurrent
        : null;

    if (currentCountry != null) {
      _visitedFastestCountries.add(currentCountry);
    }

    final sortedCountries = bestByCountry.keys.toList()
      ..sort((a, b) => _compareServers(bestByCountry[a]!, bestByCountry[b]!));

    String? nextCountry;
    for (final country in sortedCountries) {
      if (country != currentCountry &&
          !_visitedFastestCountries.contains(country)) {
        nextCountry = country;
        break;
      }
    }

    if (nextCountry == null) {
      _visitedFastestCountries.clear();
      if (currentCountry != null) {
        _visitedFastestCountries.add(currentCountry);
      }
      for (final country in sortedCountries) {
        if (country != currentCountry) {
          nextCountry = country;
          break;
        }
      }
    }

    if (nextCountry == null) return false;

    _visitedFastestCountries.add(nextCountry);
    _fastestCountryOverride = nextCountry;

    if (_state.preferences.mode != ProtonSelectionMode.fastest) {
      final nextPrefs = _state.preferences.copyWith(
        mode: ProtonSelectionMode.fastest,
        clearCountry: true,
        clearServerId: true,
      );
      _state = _state.copyWith(preferences: nextPrefs);
      await nextPrefs.save(_prefsStore);
      if (_isStale(myEpoch)) return false;
      _notify();
    }

    if (_proxy.isRunning && _state.isConnected) {
      await _hotSwapServer(myEpoch);
    } else if (_state.isConnected) {
      await connect();
    }
    return true;
  }

  Future<List<ProtonLogicalServer>> refreshServers({bool force = false}) async {
    final myEpoch = _epoch;
    final fetchedAt = _serversFetchedAt;
    if (!force &&
        _state.servers.isNotEmpty &&
        fetchedAt != null &&
        _clock().difference(fetchedAt) < _serverCacheTtl) {
      return _state.servers;
    }

    var userVpn = _state.userVpn;
    if (userVpn == null) {
      userVpn = await _storage.readUserVpn();
      if (_isStale(myEpoch)) return _state.servers;
    }
    if (userVpn == null) {
      userVpn = await _api.fetchUserVpn();
      if (_isStale(myEpoch)) return _state.servers;
    }
    final raw = await _api.fetchLogicalServers();
    if (_isStale(myEpoch)) return _state.servers;
    final filtered = List<ProtonLogicalServer>.unmodifiable(
      ProtonApi.filterServersForUser(raw, userVpn),
    );

    _serversFetchedAt = _clock();
    _state = _state.copyWith(
      userVpn: userVpn,
      servers: filtered,
    );
    _notify();
    return filtered;
  }

  Future<void> setSelectionMode(
    ProtonSelectionMode mode, {
    String? country,
    String? serverId,
  }) async {
    final myEpoch = _epoch;
    final normalizedCountry = country != null && country.trim().isNotEmpty
        ? country.trim().toUpperCase()
        : null;
    final normalizedServerId = serverId != null && serverId.trim().isNotEmpty
        ? serverId.trim()
        : null;

    final nextPrefs = switch (mode) {
      ProtonSelectionMode.fastest => _state.preferences.copyWith(
          mode: mode,
          clearCountry: true,
          clearServerId: true,
        ),
      ProtonSelectionMode.country => _state.preferences.copyWith(
          mode: mode,
          country: normalizedCountry,
          clearCountry: normalizedCountry == null,
          clearServerId: true,
        ),
      ProtonSelectionMode.server => _state.preferences.copyWith(
          mode: mode,
          country: normalizedCountry,
          clearCountry: normalizedCountry == null,
          serverId: normalizedServerId,
          clearServerId: normalizedServerId == null,
        ),
    };

    _clearFastestOverride();
    _state = _state.copyWith(preferences: nextPrefs);
    await nextPrefs.save(_prefsStore);
    if (_isStale(myEpoch)) return;
    _notify();

    if (_proxy.isRunning && _state.isConnected) {
      await _hotSwapServer(myEpoch);
    } else if (_state.isConnected) {
      await connect();
    } else if (_state.isConnecting) {
      final inFlight = _connectInFlight;
      if (inFlight != null) {
        await inFlight;
      }
      if (!_isStale(myEpoch)) {
        if (_proxy.isRunning && _state.isConnected) {
          await _hotSwapServer(myEpoch);
        } else if (_state.isConnected) {
          await connect();
        }
      }
    }
  }

  Future<void> _hotSwapServer(int myEpoch) async {
    try {
      final servers = await refreshServers();
      if (_isStale(myEpoch) || !_proxy.isRunning || !_state.isConnected) return;

      final selected = selectBestServer(
        servers,
        _state.preferences,
        preferredCountry: _state.preferences.mode == ProtonSelectionMode.fastest
            ? _fastestCountryOverride
            : null,
      );
      if (selected == null) {
        throw StateError('No available Proton VPN servers');
      }

      var creds = _cachedCredentials;
      if (creds == null ||
          creds.expiresWithin(_tokenRefreshMargin, now: _clock())) {
        creds = await refreshCredentials(force: true);
        if (_authInvalidatedEpoch == _epoch && !_disposed) {
          _authInvalidatedEpoch = null;
          _state = _state.copyWith(
            status: ProtonVpnStatus.error,
            isAuthenticated: false,
            clearActiveServer: true,
            clearLocalEndpoint: true,
            clearCredentialsExpiresAt: true,
            errorMessage: 'Session expired — please sign in again',
          );
          _notify();
          return;
        }
        if (_isStale(myEpoch) || !_proxy.isRunning || !_state.isConnected) {
          return;
        }
      }
      if (creds == null) {
        throw StateError('Unable to obtain Proton VPN proxy credentials');
      }

      _proxy.updateUpstream(server: selected, credentials: creds);
      _state = _state.copyWith(
        activeServer: selected,
        credentialsExpiresAt: creds.expiresAt,
        clearErrorMessage: true,
      );
      _resetConnectionPools();
      _notify();
    } catch (e) {
      if (_isStale(myEpoch)) return;
      if (_isInvalidRefreshToken(e)) {
        _cachedCredentials = null;
        await disconnect(reason: 'session-expired-hotswap');
        if (_disposed) return;
        _state = _state.copyWith(
          status: ProtonVpnStatus.error,
          isAuthenticated: false,
          clearActiveServer: true,
          clearLocalEndpoint: true,
          clearCredentialsExpiresAt: true,
          errorMessage: 'Session expired — please sign in again',
        );
        _notify();
        return;
      }
      _state = _state.copyWith(errorMessage: _formatError(e));
      _notify();
    }
  }

  Future<void> setAutoConnect(bool value) async {
    final nextPrefs = _state.preferences.copyWith(autoConnect: value);
    _state = _state.copyWith(preferences: nextPrefs);
    await nextPrefs.save(_prefsStore);
    _notify();
  }

  Future<void> connect() async {
    if (_disposed) return;
    final inFlight = _connectInFlight;
    if (inFlight != null) return inFlight;

    final future = _doConnect();
    _connectInFlight = future;
    try {
      await future;
    } finally {
      if (identical(_connectInFlight, future)) {
        _connectInFlight = null;
      }
    }
  }

  Future<void> _doConnect() async {
    final myEpoch = _epoch;
    _authInvalidatedEpoch = null;
    if (_isStale(myEpoch)) return;

    final hasCompleteSession =
        _api.isAuthenticated && !(_api.session?.requiresTwoFactor ?? false);
    if (!hasCompleteSession) {
      _state = _state.copyWith(
        status: ProtonVpnStatus.error,
        clearActiveServer: true,
        clearLocalEndpoint: true,
        errorMessage: 'Sign in to Proton VPN first',
      );
      _notify();
      return;
    }

    _state = _state.copyWith(
      status: ProtonVpnStatus.connecting,
      clearErrorMessage: true,
    );
    _notify();

    var startedProxy = false;
    try {
      final servers = await refreshServers();
      if (_isStale(myEpoch)) return;

      final selected = selectBestServer(
        servers,
        _state.preferences,
        preferredCountry: _state.preferences.mode == ProtonSelectionMode.fastest
            ? _fastestCountryOverride
            : null,
      );
      if (selected == null) {
        throw StateError('No available Proton VPN servers');
      }

      var creds = _cachedCredentials;
      if (creds == null ||
          creds.expiresWithin(_tokenRefreshMargin, now: _clock())) {
        creds = await refreshCredentials(force: true);
        if (_authInvalidatedEpoch == _epoch && !_disposed) {
          _authInvalidatedEpoch = null;
          _state = _state.copyWith(
            status: ProtonVpnStatus.error,
            isAuthenticated: false,
            clearActiveServer: true,
            clearLocalEndpoint: true,
            clearCredentialsExpiresAt: true,
            errorMessage: 'Session expired — please sign in again',
          );
          _notify();
          return;
        }
        if (_isStale(myEpoch)) return;
      }
      if (creds == null) {
        throw StateError('Unable to obtain Proton VPN proxy credentials');
      }

      final String endpoint;
      if (_proxy.isRunning) {
        _proxy.updateUpstream(server: selected, credentials: creds);
        final existingEndpoint = _proxy.endpoint;
        if (existingEndpoint != null) {
          endpoint = existingEndpoint;
        } else {
          startedProxy = true;
          endpoint = await _proxy.start(server: selected, credentials: creds);
        }
      } else {
        startedProxy = true;
        endpoint = await _proxy.start(server: selected, credentials: creds);
      }

      if (_isStale(myEpoch)) {
        if (startedProxy) {
          await _proxy.stop(reason: 'connect-stale-epoch');
        }
        return;
      }

      final nextPrefs = _state.preferences.copyWith(enabled: true);
      await nextPrefs.save(_prefsStore);
      if (_isStale(myEpoch)) {
        if (startedProxy) {
          await _proxy.stop(reason: 'connect-stale-epoch');
        }
        return;
      }

      _state = _state.copyWith(
        status: ProtonVpnStatus.connected,
        activeServer: selected,
        localEndpoint: endpoint,
        credentialsExpiresAt: creds.expiresAt,
        clearErrorMessage: true,
        preferences: nextPrefs,
      );
      _scheduleCredentialRefresh(creds);
      _resetConnectionPools();
      _notify();
    } catch (e) {
      if (_isStale(myEpoch)) {
        if (startedProxy) {
          await _proxy.stop(reason: 'connect-stale-epoch');
        }
        return;
      }
      _cancelRefreshTimer();
      await _proxy.stop(reason: 'connect-error');
      if (_isStale(myEpoch)) return;
      final invalidated = _isInvalidRefreshToken(e);
      if (invalidated) {
        _cachedCredentials = null;
      }
      _state = _state.copyWith(
        status: ProtonVpnStatus.error,
        isAuthenticated: invalidated ? false : _state.isAuthenticated,
        clearActiveServer: true,
        clearLocalEndpoint: true,
        clearCredentialsExpiresAt: invalidated,
        errorMessage: invalidated
            ? 'Session expired — please sign in again'
            : _formatError(e),
      );
      _notify();
    }
  }

  Future<void> disconnect({String reason = 'disconnect'}) async {
    final wasActive = _state.isConnected || _state.isConnecting;
    final myEpoch = ++_epoch;
    _connectInFlight = null;
    _cancelRefreshTimer();
    await _proxy.stop(reason: reason);
    if (_isStale(myEpoch)) return;
    final nextPrefs = _state.preferences.copyWith(enabled: false);
    await nextPrefs.save(_prefsStore);
    if (_isStale(myEpoch)) return;
    _state = _state.copyWith(
      status: ProtonVpnStatus.disconnected,
      clearActiveServer: true,
      clearLocalEndpoint: true,
      clearErrorMessage: true,
      preferences: nextPrefs,
    );
    if (wasActive) {
      _resetConnectionPools();
    }
    _notify();
  }

  Future<void> toggle() async {
    if (_state.isConnected || _state.isConnecting) {
      await disconnect();
    } else {
      await connect();
    }
  }

  Future<ProtonProxyCredentials?> refreshCredentials({bool force = false}) {
    final inFlight = _credsRefreshInFlight;
    if (inFlight != null) return inFlight;

    if (!force &&
        _cachedCredentials != null &&
        !_cachedCredentials!.expiresWithin(
          _tokenRefreshMargin,
          now: _clock(),
        )) {
      return Future<ProtonProxyCredentials?>.value(_cachedCredentials);
    }

    if (!_api.isAuthenticated || (_api.session?.requiresTwoFactor ?? false)) {
      return Future<ProtonProxyCredentials?>.value(null);
    }

    final future = _doRefreshCredentials();
    _credsRefreshInFlight = future;
    return future.whenComplete(() {
      if (identical(_credsRefreshInFlight, future)) {
        _credsRefreshInFlight = null;
      }
    });
  }

  Future<ProtonProxyCredentials?> _doRefreshCredentials() async {
    final myEpoch = _epoch;
    _authInvalidatedEpoch = null;
    try {
      final creds = await _api.fetchBrowserToken();
      if (_isStale(myEpoch)) return null;
      _cachedCredentials = creds;
      if (_proxy.isRunning) {
        _proxy.updateUpstream(credentials: creds);
      }
      _state = _state.copyWith(credentialsExpiresAt: creds.expiresAt);
      if (_state.isConnected) {
        _scheduleCredentialRefresh(creds);
      }
      _notify();
      return creds;
    } catch (e) {
      if (_isStale(myEpoch)) return null;
      if (_isInvalidRefreshToken(e)) {
        _cachedCredentials = null;
        await disconnect(reason: 'session-expired-refresh');
        if (_disposed) return null;
        _authInvalidatedEpoch = _epoch;
        _state = _state.copyWith(
          isAuthenticated: false,
          clearCredentialsExpiresAt: true,
        );
        _notify();
      } else if (_state.isConnected) {
        _scheduleRefreshRetry();
      }
      return null;
    }
  }

  Future<void> _refreshUserVpnBestEffort() async {
    try {
      final userVpn = await _api.fetchUserVpn();
      if (_disposed) return;
      _state = _state.copyWith(userVpn: userVpn);
    } catch (_) {}
  }

  void _scheduleCredentialRefresh(ProtonProxyCredentials creds) {
    final refreshAt = creds.expiresAt.toUtc().subtract(_tokenRefreshMargin);
    final delay = refreshAt.difference(_clock().toUtc());
    _scheduleRefreshAfter(delay);
  }

  void _scheduleRefreshRetry() {
    _scheduleRefreshAfter(_refreshRetryDelay);
  }

  void _scheduleRefreshAfter(Duration rawDelay) {
    _cancelRefreshTimer();
    if (_disposed || !_state.isConnected) return;
    final delay = rawDelay < _minRefreshDelay ? _minRefreshDelay : rawDelay;
    _refreshTimer = Timer(delay, () {
      if (_disposed || !_state.isConnected) return;
      unawaited(refreshCredentials(force: true));
    });
  }

  void _cancelRefreshTimer() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  bool _isStale(int myEpoch) => _disposed || _epoch != myEpoch;

  bool _isInvalidRefreshToken(Object error) =>
      error is ProtonApiException && error.code == _codeInvalidRefreshToken;

  String _formatError(Object error) {
    if (error is ProtonApiException) return error.message;
    if (error is StateError) return error.message;
    if (error is FormatException) return error.message;
    return error.toString();
  }

  void _resetConnectionPools() {
    _onResetConnectionPools?.call();
    for (final hook in List<VoidCallback>.of(_connectionPoolResetHooks)) {
      hook();
    }
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _epoch++;
    _connectInFlight = null;
    _cancelRefreshTimer();
    unawaited(_proxy.stop(reason: 'dispose'));
    if (_ownsApi) {
      _api.close();
    }
    super.dispose();
  }
}
