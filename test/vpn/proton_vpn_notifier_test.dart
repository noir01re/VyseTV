import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/data/notifications/local_notifications.dart';
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_vpn_notifier.dart';
import 'package:vyse_tv/data/vpn/proton_vpn_service.dart';

class _FakeProtonVpnService extends ProtonVpnService {
  ProtonVpnState _fakeState = const ProtonVpnState();

  @override
  ProtonVpnState get state => _fakeState;

  void emit(ProtonVpnState next) {
    _fakeState = next;
    notifyListeners();
  }
}

ProtonLogicalServer _server({
  required String id,
  required String name,
  required String exitCountry,
}) {
  return ProtonLogicalServer(
    id: id,
    name: name,
    domain: '$name.protonvpn.net',
    entryCountry: exitCountry,
    exitCountry: exitCountry,
    tier: 2,
    features: 0,
    load: 20,
    score: 1.0,
    status: 1,
    servers: const [],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ProtonVpnNotifier', () {
    late _FakeProtonVpnService service;
    late List<({int id, String? title, String? body, String? payload})> shownOs;
    late List<String> shownToasts;
    late List<String> logs;
    late List<VoidCallback> postFrameCallbacks;
    late bool osShowShouldSucceed;
    late bool osShowShouldThrow;
    BuildContext? fakeOverlayContext;

    LocalNotifications makeNotifications() {
      return LocalNotifications(
        isTvOverride: () => false,
        initializeHook: (settings, onResponse) async => true,
        showHook: ({
          required id,
          title,
          body,
          notificationDetails,
          payload,
        }) async {
          if (osShowShouldThrow) {
            throw StateError('D-Bus unavailable');
          }
          if (!osShowShouldSucceed) {
            throw Exception('notify failed');
          }
          shownOs.add((id: id, title: title, body: body, payload: payload));
        },
        cancelHook: ({required id, tag}) async {},
      );
    }

    setUp(() {
      service = _FakeProtonVpnService();
      shownOs = [];
      shownToasts = [];
      logs = [];
      postFrameCallbacks = [];
      osShowShouldSucceed = true;
      osShowShouldThrow = false;
      fakeOverlayContext = null;
    });

    ProtonVpnNotifier createNotifier({
      LocalNotifications? notifications,
      BuildContext? Function()? overlayContextProvider,
    }) {
      return ProtonVpnNotifier(
        service: service,
        notifications: notifications ?? makeNotifications(),
        showToastFn: (context, message, {icon = Icons.shield_rounded}) {
          shownToasts.add(message);
        },
        overlayContextProvider:
            overlayContextProvider ?? () => fakeOverlayContext,
        logFn: logs.add,
        schedulePostFrameFn: postFrameCallbacks.add,
      );
    }

    test('connect fires once with server name and country', () async {
      final notifier = createNotifier()..start();
      addTearDown(notifier.dispose);

      service.emit(const ProtonVpnState(status: ProtonVpnStatus.connecting));
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, isEmpty);

      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-1', name: 'CH#42', exitCountry: 'CH'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(shownOs, hasLength(1));
      expect(shownOs.single.id, ProtonVpnNotifier.notificationId);
      expect(shownOs.single.title, 'Proton VPN connected');
      expect(shownOs.single.body, contains('CH#42'));
      expect(shownOs.single.body, contains('CH'));
      expect(shownToasts, isEmpty);
      expect(logs.any((l) => l.startsWith('[ProtonVpnNotifier]')), isTrue);
    });

    test('token or state refresh with same server id is suppressed', () async {
      final notifier = createNotifier()..start();
      addTearDown(notifier.dispose);

      final server = _server(id: 'srv-1', name: 'CH#42', exitCountry: 'CH');
      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: server,
          localEndpoint: 'http://127.0.0.1:41234',
          credentialsExpiresAt: DateTime.utc(2026, 1, 1, 12),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(1));

      // Simulate ~20m token refresh / server list update with same server id.
      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: server,
          localEndpoint: 'http://127.0.0.1:41234',
          credentialsExpiresAt: DateTime.utc(2026, 1, 1, 12, 20),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(shownOs, hasLength(1));
    });

    test('hot-swap (server id change while connected) fires once with new server',
        () async {
      final notifier = createNotifier()..start();
      addTearDown(notifier.dispose);

      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-1', name: 'CH#42', exitCountry: 'CH'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(1));

      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-2', name: 'DE#11', exitCountry: 'DE'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(shownOs, hasLength(2));
      expect(shownOs.last.title, 'Proton VPN server changed');
      expect(shownOs.last.body, contains('DE#11'));
      expect(shownOs.last.body, contains('DE'));

      // Subsequent refresh on the new server is suppressed.
      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-2', name: 'DE#11', exitCountry: 'DE'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(2));
    });

    test('hot-swap cancels prior notification before show when enabled',
        () async {
      final events = <String>[];
      final notifications = LocalNotifications(
        isTvOverride: () => false,
        initializeHook: (settings, onResponse) async => true,
        showHook: ({
          required id,
          title,
          body,
          notificationDetails,
          payload,
        }) async {
          events.add('show:$id:$title');
        },
        cancelHook: ({required id, tag}) async {
          events.add('cancel:$id');
        },
      );

      final notifier = ProtonVpnNotifier(
        service: service,
        notifications: notifications,
        showToastFn: (context, message, {icon = Icons.shield_rounded}) {},
        overlayContextProvider: () => fakeOverlayContext,
        logFn: logs.add,
        schedulePostFrameFn: postFrameCallbacks.add,
        cancelBeforeShow: true,
      )..start();
      addTearDown(notifier.dispose);

      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-1', name: 'US-FREE#131', exitCountry: 'US'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);

      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-2', name: 'MX-FREE#11', exitCountry: 'MX'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(events, [
        'cancel:${ProtonVpnNotifier.notificationId}',
        'show:${ProtonVpnNotifier.notificationId}:Proton VPN connected',
        'cancel:${ProtonVpnNotifier.notificationId}',
        'show:${ProtonVpnNotifier.notificationId}:Proton VPN server changed',
      ]);
    });

    test('disconnect and error reset dedupe so reconnecting fires again',
        () async {
      final notifier = createNotifier()..start();
      addTearDown(notifier.dispose);

      final server = _server(id: 'srv-1', name: 'CH#42', exitCountry: 'CH');
      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: server,
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(1));

      // Disconnect then reconnect to same server.
      service.emit(const ProtonVpnState(status: ProtonVpnStatus.disconnected));
      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: server,
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(3));
      expect(shownOs[1].title, 'Proton VPN disconnected');
      expect(shownOs[2].title, 'Proton VPN connected');

      // Error then reconnect to same server.
      service.emit(
        const ProtonVpnState(
          status: ProtonVpnStatus.error,
          errorMessage: 'tunnel drop',
        ),
      );
      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: server,
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(5));
      expect(shownOs[3].title, 'Proton VPN disconnected');
      expect(shownOs[4].title, 'Proton VPN connected');
    });

    test('initial disconnected startup does not fire disconnect notification',
        () async {
      final notifier = createNotifier()..start();
      addTearDown(notifier.dispose);

      await Future<void>.delayed(Duration.zero);
      service.emit(const ProtonVpnState(status: ProtonVpnStatus.connecting));
      service.emit(
        const ProtonVpnState(
          status: ProtonVpnStatus.error,
          errorMessage: 'initial failure',
        ),
      );
      service.emit(const ProtonVpnState(status: ProtonVpnStatus.disconnected));
      await Future<void>.delayed(Duration.zero);

      expect(shownOs, isEmpty);
      expect(shownToasts, isEmpty);
    });

    test(
        'connect -> disconnected fires disconnect notification once with previous server',
        () async {
      final notifier = createNotifier()..start();
      addTearDown(notifier.dispose);

      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-1', name: 'CH#42', exitCountry: 'CH'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(1));

      service.emit(const ProtonVpnState(status: ProtonVpnStatus.disconnected));
      service.emit(const ProtonVpnState(status: ProtonVpnStatus.disconnected));
      await Future<void>.delayed(Duration.zero);

      expect(shownOs, hasLength(2));
      expect(shownOs.last.title, 'Proton VPN disconnected');
      expect(shownOs.last.body, 'Disconnected from CH#42 (CH)');
      expect(
        logs.any(
          (l) => l == '[ProtonVpnNotifier] transition=disconnected server=CH#42',
        ),
        isTrue,
      );
    });

    test(
        'connect -> connecting -> disconnected fires disconnect notification exactly once',
        () async {
      final notifier = createNotifier()..start();
      addTearDown(notifier.dispose);

      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-1', name: 'DE#11', exitCountry: 'DE'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(1));

      service.emit(const ProtonVpnState(status: ProtonVpnStatus.connecting));
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(1));

      service.emit(const ProtonVpnState(status: ProtonVpnStatus.disconnected));
      await Future<void>.delayed(Duration.zero);

      expect(shownOs, hasLength(2));
      expect(shownOs.last.title, 'Proton VPN disconnected');
      expect(shownOs.last.body, 'Disconnected from DE#11 (DE)');
    });

    test('connect -> error fires disconnect notification once', () async {
      final notifier = createNotifier()..start();
      addTearDown(notifier.dispose);

      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-1', name: 'NL#7', exitCountry: 'NL'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(shownOs, hasLength(1));

      service.emit(
        const ProtonVpnState(
          status: ProtonVpnStatus.error,
          errorMessage: 'tunnel drop',
        ),
      );
      service.emit(const ProtonVpnState(status: ProtonVpnStatus.disconnected));
      await Future<void>.delayed(Duration.zero);

      expect(shownOs, hasLength(2));
      expect(shownOs.last.title, 'Proton VPN disconnected');
      expect(shownOs.last.body, 'Disconnected from NL#7 (NL)');
    });

    test(
        'rapid consecutive swaps serialize cancel and show strictly in order',
        () async {
      final events = <String>[];
      final firstShowCompleter = Completer<void>();
      var showCallCount = 0;

      final notifications = LocalNotifications(
        isTvOverride: () => false,
        initializeHook: (settings, onResponse) async => true,
        showHook: ({
          required id,
          title,
          body,
          notificationDetails,
          payload,
        }) async {
          showCallCount++;
          events.add('show_start:$title');
          if (showCallCount == 1) {
            await firstShowCompleter.future;
          }
          events.add('show_end:$title');
        },
        cancelHook: ({required id, tag}) async {
          events.add('cancel:$id');
        },
      );

      final notifier = ProtonVpnNotifier(
        service: service,
        notifications: notifications,
        showToastFn: (context, message, {icon = Icons.shield_rounded}) {},
        overlayContextProvider: () => fakeOverlayContext,
        logFn: logs.add,
        schedulePostFrameFn: postFrameCallbacks.add,
        cancelBeforeShow: true,
      )..start();
      addTearDown(notifier.dispose);

      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-1', name: 'US#1', exitCountry: 'US'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      service.emit(
        ProtonVpnState(
          status: ProtonVpnStatus.connected,
          activeServer: _server(id: 'srv-2', name: 'MX#2', exitCountry: 'MX'),
          localEndpoint: 'http://127.0.0.1:41234',
        ),
      );
      await Future<void>.delayed(Duration.zero);

      // Second cancel must wait until first show finishes.
      expect(events, [
        'cancel:${ProtonVpnNotifier.notificationId}',
        'show_start:Proton VPN connected',
      ]);

      firstShowCompleter.complete();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(events, [
        'cancel:${ProtonVpnNotifier.notificationId}',
        'show_start:Proton VPN connected',
        'show_end:Proton VPN connected',
        'cancel:${ProtonVpnNotifier.notificationId}',
        'show_start:Proton VPN server changed',
        'show_end:Proton VPN server changed',
      ]);
    });

    testWidgets(
      'OS notification failure triggers toast fallback and defers until overlay exists',
      (tester) async {
        osShowShouldThrow = true;

        BuildContext? capturedContext;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) {
                capturedContext = context;
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        final notifier = createNotifier(
          notifications: LocalNotifications(
            isTvOverride: () => false,
            initializeHook: (settings, onResponse) async => false,
          ),
          overlayContextProvider: () => fakeOverlayContext,
        )..start();
        addTearDown(notifier.dispose);

        // Emit before overlay is ready.
        service.emit(
          ProtonVpnState(
            status: ProtonVpnStatus.connected,
            activeServer:
                _server(id: 'srv-9', name: 'NL#7', exitCountry: 'NL'),
            localEndpoint: 'http://127.0.0.1:41234',
          ),
        );
        await tester.pump();

        expect(shownOs, isEmpty);
        expect(shownToasts, isEmpty);
        expect(postFrameCallbacks, hasLength(1));

        // Now overlay becomes available; flush deferred toast.
        fakeOverlayContext = capturedContext;
        postFrameCallbacks.removeAt(0)();
        expect(shownToasts, hasLength(1));
        expect(shownToasts.single, contains('NL#7'));
        expect(shownToasts.single, contains('NL'));

        // Also verify failure when show() itself throws.
        final notifier2 = ProtonVpnNotifier(
          service: service,
          notifications: makeNotifications(),
          showToastFn: (context, message, {icon = Icons.shield_rounded}) {
            shownToasts.add(message);
          },
          overlayContextProvider: () => capturedContext,
          logFn: logs.add,
          schedulePostFrameFn: postFrameCallbacks.add,
        )..start();
        addTearDown(notifier2.dispose);
        await tester.pump();

        expect(shownToasts, hasLength(2));
        expect(shownToasts.last, contains('NL#7'));
      },
    );
  });

  group('LocalNotifications', () {
    test('initialize is idempotent and skips TV platforms', () async {
      var initCalls = 0;
      final tvNotes = LocalNotifications(
        isTvOverride: () => true,
        initializeHook: (settings, onResponse) async {
          initCalls++;
          return true;
        },
      );
      expect(await tvNotes.initialize(), isFalse);
      expect(tvNotes.isReady, isFalse);
      expect(initCalls, 0);

      final desktopNotes = LocalNotifications(
        isTvOverride: () => false,
        initializeHook: (settings, onResponse) async {
          initCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return true;
        },
      );
      final results = await Future.wait([
        desktopNotes.initialize(),
        desktopNotes.initialize(),
      ]);
      expect(results, [true, true]);
      expect(desktopNotes.isReady, isTrue);
      expect(initCalls, 1);
    });
  });
}
