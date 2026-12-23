import 'dart:io' show Platform, stderr;

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../core/nav.dart' show rootNavigatorKey;
import '../../widgets/common.dart' show showToast;
import '../notifications/local_notifications.dart';
import 'proton_models.dart';
import 'proton_vpn_service.dart';

typedef ProtonVpnToastCallback = void Function(
  BuildContext context,
  String message, {
  IconData icon,
});

enum _VpnTransition {
  connected,
  serverChanged,
  disconnected,
}

/// Sends an OS desktop notification when VyseTV's in-app Proton VPN connects
/// (including startup auto-connect), hot-swaps to a different server, or
/// disconnects, with an in-app toast fallback if OS notifications fail or are
/// unavailable.
class ProtonVpnNotifier {
  ProtonVpnNotifier({
    ProtonVpnService? service,
    LocalNotifications? notifications,
    ProtonVpnToastCallback? showToastFn,
    BuildContext? Function()? overlayContextProvider,
    void Function(String line)? logFn,
    void Function(VoidCallback callback)? schedulePostFrameFn,
    bool? cancelBeforeShow,
  })  : _service = service ?? ProtonVpnService.instance,
        _notifications = notifications ?? LocalNotifications.instance,
        _showToastFn = showToastFn ?? _defaultShowToast,
        _overlayContextProvider =
            overlayContextProvider ?? _defaultOverlayContext,
        _log = logFn ?? _defaultLog,
        _schedulePostFrame = schedulePostFrameFn ?? _defaultSchedulePostFrame,
        _cancelBeforeShow = cancelBeforeShow ?? Platform.isLinux;

  static final ProtonVpnNotifier instance = ProtonVpnNotifier();

  /// Dedicated notification ID so server hot-swaps replace the prior alert.
  static const int notificationId = 0x56504e;

  final ProtonVpnService _service;
  final LocalNotifications _notifications;
  final ProtonVpnToastCallback _showToastFn;
  final BuildContext? Function() _overlayContextProvider;
  final void Function(String line) _log;
  final void Function(VoidCallback callback) _schedulePostFrame;
  final bool _cancelBeforeShow;

  bool _started = false;
  bool _wasConnected = false;
  String? _lastNotifiedServerId;
  ProtonLogicalServer? _lastConnectedServer;
  Future<void> _emitQueue = Future<void>.value();
  ({String message, IconData icon})? _pendingToast;
  bool _toastFlushScheduled = false;

  static void _defaultShowToast(
    BuildContext context,
    String message, {
    IconData icon = Icons.shield_rounded,
  }) {
    showToast(
      context,
      Text(message, style: const TextStyle(fontSize: 13)),
      icon: icon,
    );
  }

  static BuildContext? _defaultOverlayContext() =>
      rootNavigatorKey.currentState?.overlay?.context;

  static void _defaultLog(String line) {
    stderr.writeln(line);
  }

  static void _defaultSchedulePostFrame(VoidCallback callback) {
    WidgetsBinding.instance.addPostFrameCallback((_) => callback());
  }

  /// Begins listening to [ProtonVpnService] state transitions. Idempotent.
  void start() {
    if (_started) return;
    _started = true;
    _service.addListener(_onServiceChanged);
    _handleState(_service.state);
  }

  /// Stops listening and clears pending deferred toast state.
  void dispose() {
    if (!_started) return;
    _started = false;
    _service.removeListener(_onServiceChanged);
    _pendingToast = null;
    _toastFlushScheduled = false;
  }

  void _onServiceChanged() {
    _handleState(_service.state);
  }

  void _handleState(ProtonVpnState state) {
    if (state.status == ProtonVpnStatus.connected) {
      final server = state.activeServer;
      final serverId = server?.id;

      if (!_wasConnected) {
        _wasConnected = true;
        _lastNotifiedServerId = serverId;
        _lastConnectedServer = server;
        _enqueueNotification(
          transition: _VpnTransition.connected,
          server: server,
        );
        return;
      }

      if (serverId != _lastNotifiedServerId) {
        _lastNotifiedServerId = serverId;
        _lastConnectedServer = server;
        _enqueueNotification(
          transition: _VpnTransition.serverChanged,
          server: server,
        );
      } else if (server != null) {
        _lastConnectedServer = server;
      }
      return;
    }

    if (state.status == ProtonVpnStatus.disconnected ||
        state.status == ProtonVpnStatus.error) {
      if (_wasConnected) {
        final previousServer = _lastConnectedServer;
        _wasConnected = false;
        _lastNotifiedServerId = null;
        _lastConnectedServer = null;
        _enqueueNotification(
          transition: _VpnTransition.disconnected,
          server: previousServer,
        );
      } else {
        _lastNotifiedServerId = null;
        _lastConnectedServer = null;
      }
    }
  }

  void _enqueueNotification({
    required _VpnTransition transition,
    required ProtonLogicalServer? server,
  }) {
    _emitQueue = _emitQueue.then(
      (_) => _performNotification(transition: transition, server: server),
    );
  }

  Future<void> _performNotification({
    required _VpnTransition transition,
    required ProtonLogicalServer? server,
  }) async {
    final transitionLabel = switch (transition) {
      _VpnTransition.connected => 'connected',
      _VpnTransition.serverChanged => 'server_changed',
      _VpnTransition.disconnected => 'disconnected',
    };
    final serverName = server?.name ?? 'Unknown server';
    final country = server?.exitCountry;
    final location = (country != null && country.isNotEmpty)
        ? '$serverName ($country)'
        : serverName;

    final title = switch (transition) {
      _VpnTransition.connected => 'Proton VPN connected',
      _VpnTransition.serverChanged => 'Proton VPN server changed',
      _VpnTransition.disconnected => 'Proton VPN disconnected',
    };
    final body = switch (transition) {
      _VpnTransition.connected || _VpnTransition.serverChanged =>
        server != null ? 'Connected to $location' : 'VPN protection is active',
      _VpnTransition.disconnected =>
        server != null
            ? 'Disconnected from $location'
            : 'VPN protection is off',
    };

    _log('[ProtonVpnNotifier] transition=$transitionLabel server=$serverName');

    var shown = false;
    try {
      // On Linux (KDE Plasma), reusing replaces_id via the same notification ID
      // silently updates the existing notification instead of popping a fresh
      // banner. Clearing it first ensures replaces_id=0 on every transition
      // while keeping at most one VPN notification in history.
      if (_cancelBeforeShow) {
        await _notifications.cancel(id: notificationId);
      }
      shown = await _notifications.show(
        id: notificationId,
        title: title,
        body: body,
        payload: 'vpn',
        notificationDetails: const NotificationDetails(
          linux: LinuxNotificationDetails(),
          android: AndroidNotificationDetails(
            'vyse_vpn',
            'VPN status',
            channelDescription: 'Proton VPN connection status alerts',
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
            icon: 'ic_notification',
            color: Color(0xFF7C5CFF),
          ),
          windows: WindowsNotificationDetails(),
          iOS: DarwinNotificationDetails(presentSound: false),
          macOS: DarwinNotificationDetails(presentSound: false),
        ),
      );
    } catch (error) {
      _log(
        '[ProtonVpnNotifier] os_notification_failed transition=$transitionLabel '
        'server=$serverName error=${error.runtimeType}',
      );
      shown = false;
    }

    if (!shown) {
      _log(
        '[ProtonVpnNotifier] os_notification_unavailable '
        'transition=$transitionLabel server=$serverName',
      );
      final toastText = switch (transition) {
        _VpnTransition.connected => 'Proton VPN connected — $location',
        _VpnTransition.serverChanged => 'Proton VPN switched to $location',
        _VpnTransition.disconnected => server != null
            ? 'Proton VPN disconnected — $location'
            : 'Proton VPN disconnected',
      };
      _enqueueToastFallback(toastText);
    }
  }

  void _enqueueToastFallback(String message) {
    _pendingToast = (message: message, icon: Icons.shield_rounded);
    _flushToastIfReady();
  }

  void _flushToastIfReady() {
    final pending = _pendingToast;
    if (pending == null) return;

    final context = _overlayContextProvider();
    if (context != null) {
      _pendingToast = null;
      _toastFlushScheduled = false;
      try {
        _showToastFn(context, pending.message, icon: pending.icon);
      } catch (error) {
        _log('[ProtonVpnNotifier] toast_failed error=${error.runtimeType}');
      }
      return;
    }

    if (_toastFlushScheduled) return;
    _toastFlushScheduled = true;
    _schedulePostFrame(() {
      _toastFlushScheduled = false;
      if (!_started) return;
      _flushToastIfReady();
    });
  }
}
