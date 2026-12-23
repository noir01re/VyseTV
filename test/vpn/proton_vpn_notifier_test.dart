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
      expect(shownOs, hasLength(2));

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
      expect(shownOs, hasLength(3));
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
