import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:vyse_tv/data/vpn/proton_models.dart';

/// Minimal async key-value store abstraction used by [ProtonStorage].
abstract interface class ProtonKeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Default [ProtonKeyValueStore] backed by [FlutterSecureStorage].
///
/// Uses `MacOsOptions(usesDataProtectionKeychain: false)` to match VyseTV's
/// `TokenStore` configuration.
class SecureProtonKeyValueStore implements ProtonKeyValueStore {
  const SecureProtonKeyValueStore({
    FlutterSecureStorage storage = const FlutterSecureStorage(
      mOptions: MacOsOptions(usesDataProtectionKeychain: false),
    ),
  }) : _storage = storage;

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// Persists Proton VPN session, account tier, and browser proxy credentials.
///
/// Unreadable or corrupted entries are treated as absent, matching VyseTV's
/// `TokenStore` behaviour.
class ProtonStorage {
  ProtonStorage({ProtonKeyValueStore? store})
      : _store = store ?? const SecureProtonKeyValueStore();

  static const String sessionKey = 'proton.vpn.session';
  static const String userVpnKey = 'proton.vpn.user';
  static const String proxyCredsKey = 'proton.vpn.proxy_creds';

  final ProtonKeyValueStore _store;

  Future<ProtonSession?> readSession() =>
      _readJson(sessionKey, ProtonSession.fromJson);

  Future<void> writeSession(ProtonSession session) =>
      _writeJson(sessionKey, session.toJson());

  Future<void> deleteSession() => _deleteSafe(sessionKey);

  Future<ProtonUserVpn?> readUserVpn() =>
      _readJson(userVpnKey, ProtonUserVpn.fromJson);

  Future<void> writeUserVpn(ProtonUserVpn user) =>
      _writeJson(userVpnKey, user.toJson());

  Future<void> deleteUserVpn() => _deleteSafe(userVpnKey);

  Future<ProtonProxyCredentials?> readProxyCredentials() =>
      _readJson(proxyCredsKey, ProtonProxyCredentials.fromJson);

  Future<void> writeProxyCredentials(ProtonProxyCredentials creds) =>
      _writeJson(proxyCredsKey, creds.toJson());

  Future<void> deleteProxyCredentials() => _deleteSafe(proxyCredsKey);

  /// Deletes all Proton VPN keys, swallowing storage errors.
  Future<void> clearAll() async {
    await deleteSession();
    await deleteUserVpn();
    await deleteProxyCredentials();
  }

  Future<T?> _readJson<T>(
    String key,
    T Function(Map<String, dynamic> json) fromJson,
  ) async {
    try {
      final raw = await _store.read(key);
      if (raw == null || raw.isEmpty) return null;
      final decoded = json.decode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      return fromJson(decoded);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeJson(String key, Map<String, dynamic> value) =>
      _store.write(key, json.encode(value));

  Future<void> _deleteSafe(String key) async {
    try {
      await _store.delete(key);
    } catch (_) {}
  }
}
