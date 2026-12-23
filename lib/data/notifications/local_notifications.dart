import 'dart:async';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../core/platform/apple_tv.dart';
import '../../core/platform/tizen_tv.dart';

typedef LocalNotificationsInitHook = Future<bool?> Function(
  InitializationSettings settings,
  DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
);

typedef LocalNotificationsShowHook = Future<void> Function({
  required int id,
  String? title,
  String? body,
  NotificationDetails? notificationDetails,
  String? payload,
});

typedef LocalNotificationsCancelHook = Future<void> Function({
  required int id,
  String? tag,
});

/// Shared lazy singleton wrapper around [FlutterLocalNotificationsPlugin].
///
/// Both [PartyAlerts] and [ProtonVpnNotifier] share this instance so startup
/// auto-connect never races a second plugin initialization.
class LocalNotifications {
  LocalNotifications({
    FlutterLocalNotificationsPlugin? plugin,
    bool Function()? isTvOverride,
    LocalNotificationsInitHook? initializeHook,
    LocalNotificationsShowHook? showHook,
    LocalNotificationsCancelHook? cancelHook,
  })  : _plugin = plugin ?? FlutterLocalNotificationsPlugin(),
        _isTv = isTvOverride ?? (() => LinuxTv.isTv || AppleTv.isTv),
        _initializeHook = initializeHook,
        _showHook = showHook,
        _cancelHook = cancelHook;

  static final LocalNotifications instance = LocalNotifications();

  /// Existing VyseTV initialization settings shared across all callers.
  static const InitializationSettings defaultInitializationSettings =
      InitializationSettings(
    android: AndroidInitializationSettings('ic_notification'),
    windows: WindowsInitializationSettings(
      appName: 'VyseTV',
      appUserModelId: 'Vyse.VyseTV',
      guid: '6f1d3c2a-8b4e-4f7a-9c5d-2e8b1a7f3d64',
    ),
    iOS: DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    ),
    macOS: DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    ),
    // Linux: without this the plugin refuses to start and there are no notifications at all
    linux: LinuxInitializationSettings(defaultActionName: 'Open'),
  );

  final FlutterLocalNotificationsPlugin _plugin;
  final bool Function() _isTv;
  final LocalNotificationsInitHook? _initializeHook;
  final LocalNotificationsShowHook? _showHook;
  final LocalNotificationsCancelHook? _cancelHook;

  DidReceiveNotificationResponseCallback? _onResponse;
  bool _ready = false;
  Future<bool>? _initializing;

  /// Whether the underlying plugin initialized successfully.
  bool get isReady => _ready;

  /// Registers a callback invoked when the user taps an OS notification.
  void setOnDidReceiveNotificationResponse(
    DidReceiveNotificationResponseCallback? handler,
  ) {
    _onResponse = handler;
  }

  /// Lazily initializes the shared plugin. Idempotent and race-safe.
  ///
  /// Returns `false` on TV platforms or when initialization throws (e.g.
  /// missing D-Bus / libnotify daemon on Linux).
  Future<bool> initialize({
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
  }) {
    if (onDidReceiveNotificationResponse != null) {
      _onResponse = onDidReceiveNotificationResponse;
    }
    if (_ready) return Future<bool>.value(true);
    if (_isTv()) return Future<bool>.value(false);

    final inFlight = _initializing;
    if (inFlight != null) return inFlight;

    final future = _doInitialize();
    _initializing = future;
    return future.whenComplete(() {
      if (identical(_initializing, future)) {
        _initializing = null;
      }
    });
  }

  Future<bool> _doInitialize() async {
    try {
      void dispatch(NotificationResponse response) => _onResponse?.call(response);
      final initHook = _initializeHook;
      if (initHook != null) {
        final ok = await initHook(defaultInitializationSettings, dispatch);
        _ready = ok ?? true;
      } else {
        final ok = await _plugin.initialize(
          settings: defaultInitializationSettings,
          onDidReceiveNotificationResponse: dispatch,
        );
        _ready = ok ?? true;
      }
      return _ready;
    } catch (_) {
      _ready = false;
      return false;
    }
  }

  /// Shows an OS notification, lazily initializing first if needed.
  ///
  /// Returns `true` if the notification was dispatched without error, or
  /// `false` if unavailable / disabled / an exception occurred.
  Future<bool> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    if (!_ready) {
      final ready = await initialize();
      if (!ready) return false;
    }
    try {
      final showHook = _showHook;
      if (showHook != null) {
        await showHook(
          id: id,
          title: title,
          body: body,
          notificationDetails: notificationDetails,
          payload: payload,
        );
      } else {
        await _plugin.show(
          id: id,
          title: title,
          body: body,
          payload: payload,
          notificationDetails: notificationDetails,
        );
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Cancels an active OS notification. Safe to call if uninitialized.
  Future<void> cancel({required int id, String? tag}) async {
    try {
      final cancelHook = _cancelHook;
      if (cancelHook != null) {
        await cancelHook(id: id, tag: tag);
      } else {
        await _plugin.cancel(id: id, tag: tag);
      }
    } catch (_) {}
  }

  /// Forwards platform-specific plugin lookup (e.g. requesting permissions).
  T? resolvePlatformSpecificImplementation<
      T extends FlutterLocalNotificationsPlatform>() {
    try {
      return _plugin.resolvePlatformSpecificImplementation<T>();
    } catch (_) {
      return null;
    }
  }
}
