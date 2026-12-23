import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_speedtest.dart';
import 'package:vyse_tv/data/vpn/proton_vpn_service.dart';
import 'package:vyse_tv/widgets/proton_speedtest_dialog.dart';
import 'package:vyse_tv/widgets/proton_vpn_panel.dart';

class _FakeProtonVpnService extends ProtonVpnService {
  _FakeProtonVpnService(this._fakeState);

  ProtonVpnState _fakeState;
  int connectCalls = 0;
  int disconnectCalls = 0;
  int logoutCalls = 0;
  int changeServerCalls = 0;
  bool? lastAutoConnect;
  ProtonSelectionMode? lastMode;
  String? lastHvToken;
  String? lastHvType;
  ProtonAuthResult nextLoginResult = const ProtonAuthFailure(message: 'Invalid');

  @override
  ProtonVpnState get state => _fakeState;

  @override
  List<String> get availableCountries {
    final codes = {
      for (final s in _fakeState.servers) s.exitCountry.toUpperCase(),
    }.toList()
      ..sort();
    return codes;
  }

  void setStateForTest(ProtonVpnState next) {
    _fakeState = next;
    notifyListeners();
  }

  @override
  Future<void> connect() async {
    connectCalls++;
    setStateForTest(
      _fakeState.copyWith(
        status: ProtonVpnStatus.connected,
        localEndpoint: 'http://127.0.0.1:8888',
        activeServer: _fakeState.servers.isNotEmpty
            ? _fakeState.servers.first
            : null,
      ),
    );
  }

  @override
  Future<void> disconnect({String reason = 'disconnect'}) async {
    disconnectCalls++;
    setStateForTest(
      _fakeState.copyWith(
        status: ProtonVpnStatus.disconnected,
        clearActiveServer: true,
        clearLocalEndpoint: true,
      ),
    );
  }

  @override
  Future<void> toggle() async {
    if (_fakeState.isConnected || _fakeState.isConnecting) {
      await disconnect();
    } else {
      await connect();
    }
  }

  @override
  Future<void> logout() async {
    logoutCalls++;
    setStateForTest(const ProtonVpnState());
  }

  @override
  Future<void> setAutoConnect(bool value) async {
    lastAutoConnect = value;
    setStateForTest(
      _fakeState.copyWith(
        preferences: _fakeState.preferences.copyWith(autoConnect: value),
      ),
    );
  }

  @override
  Future<void> setSelectionMode(
    ProtonSelectionMode mode, {
    String? country,
    String? serverId,
  }) async {
    lastMode = mode;
    setStateForTest(
      _fakeState.copyWith(
        preferences: _fakeState.preferences.copyWith(
          mode: mode,
          country: country,
          serverId: serverId,
        ),
      ),
    );
  }

  @override
  Future<List<ProtonLogicalServer>> refreshServers({bool force = false}) async {
    return _fakeState.servers;
  }

  @override
  Future<bool> changeServerToDifferentCountry() async {
    changeServerCalls++;
    return true;
  }

  @override
  Future<ProtonAuthResult> login({
    required String username,
    required String password,
    String? humanVerificationToken,
    String? humanVerificationType,
  }) async {
    lastHvToken = humanVerificationToken;
    lastHvType = humanVerificationType;
    return nextLoginResult;
  }

  @override
  Future<void> submitTwoFactor(String totpCode) async {
    setStateForTest(_fakeState.copyWith(isAuthenticated: true));
  }
}

Widget _wrap(Widget child) => MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(body: SingleChildScrollView(child: child)),
    );

const _sampleServer = ProtonLogicalServer(
  id: 'srv-1',
  name: 'CH#1',
  domain: 'ch1.protonvpn.net',
  entryCountry: 'CH',
  exitCountry: 'CH',
  tier: 2,
  features: 0,
  load: 25,
  score: 1.0,
  status: 1,
  servers: [
    ProtonPhysicalServer(
      domain: 'node-ch-1.protonvpn.net',
      entryIp: '1.2.3.4',
      exitIp: '1.2.3.5',
      label: '0',
      status: 1,
    ),
  ],
);

const _secondServer = ProtonLogicalServer(
  id: 'srv-2',
  name: 'NL#1',
  domain: 'nl1.protonvpn.net',
  entryCountry: 'NL',
  exitCountry: 'NL',
  tier: 2,
  features: 0,
  load: 30,
  score: 1.5,
  status: 1,
  servers: [
    ProtonPhysicalServer(
      domain: 'node-nl-1.protonvpn.net',
      entryIp: '5.6.7.8',
      exitIp: '5.6.7.9',
      label: '0',
      status: 1,
    ),
  ],
);

void main() {
  testWidgets('ProtonVpnPanel shows Sign in button when signed out',
      (tester) async {
    final service = _FakeProtonVpnService(const ProtonVpnState());
    addTearDown(service.dispose);

    await tester.pumpWidget(_wrap(ProtonVpnPanel(service: service)));

    expect(find.text('Proton VPN'), findsOneWidget);
    expect(find.text('Sign in'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
  });

  testWidgets('ProtonVpnPanel shows Free badge and controls when disconnected',
      (tester) async {
    final service = _FakeProtonVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.disconnected,
        userVpn: ProtonUserVpn(
          maxTier: 0,
          planName: 'free',
          status: 1,
          maxConnect: 1,
          browserExtension: true,
        ),
        servers: [_sampleServer],
      ),
    );
    addTearDown(service.dispose);

    await tester.pumpWidget(_wrap(ProtonVpnPanel(service: service)));

    expect(find.text('Free'), findsOneWidget);
    expect(find.text('Disconnected'), findsOneWidget);
    expect(find.text('Sign out'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(2));

    // Toggle auto-connect switch on.
    await tester.tap(find.byType(Switch).at(1));
    await tester.pump();
    expect(service.lastAutoConnect, isTrue);
  });

  testWidgets('ProtonVpnPanel shows Plus badge and connected server label',
      (tester) async {
    final service = _FakeProtonVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.connected,
        localEndpoint: 'http://127.0.0.1:8888',
        activeServer: _sampleServer,
        userVpn: ProtonUserVpn(
          maxTier: 2,
          planName: 'vpn2022',
          status: 1,
          maxConnect: 10,
          browserExtension: true,
        ),
        servers: [_sampleServer],
      ),
    );
    addTearDown(service.dispose);

    await tester.pumpWidget(_wrap(ProtonVpnPanel(service: service)));

    expect(find.text('Plus'), findsOneWidget);
    expect(find.text('Connected — CH#1 (CH)'), findsOneWidget);
    final vpnSwitch = tester.widget<Switch>(find.byType(Switch).first);
    expect(vpnSwitch.value, isTrue);
  });

  testWidgets('ProtonVpnQuickToggle toggles connect/disconnect when signed in',
      (tester) async {
    final service = _FakeProtonVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.disconnected,
        servers: [_sampleServer],
      ),
    );
    addTearDown(service.dispose);

    await tester.pumpWidget(_wrap(ProtonVpnQuickToggle(service: service, open: true)));

    expect(find.text('VPN Off'), findsOneWidget);
    await tester.tap(find.byType(InkWell));
    await tester.pump();
    expect(service.connectCalls, 1);
    expect(service.state.isConnected, isTrue);
    expect(find.text('VPN On'), findsOneWidget);

    await tester.tap(find.byType(InkWell));
    await tester.pump();
    expect(service.disconnectCalls, 1);
    expect(service.state.status, ProtonVpnStatus.disconnected);
  });

  testWidgets('ProtonVpnQuickToggle invokes onOpenSettings when signed out',
      (tester) async {
    final service = _FakeProtonVpnService(const ProtonVpnState());
    addTearDown(service.dispose);
    var opened = false;

    await tester.pumpWidget(
      _wrap(
        ProtonVpnQuickToggle(
          service: service,
          open: true,
          onOpenSettings: () => opened = true,
        ),
      ),
    );

    expect(find.text('Proton VPN'), findsOneWidget);
    await tester.tap(find.byType(InkWell));
    await tester.pump();
    expect(opened, isTrue);
  });

  testWidgets('ProtonVpnQuickToggle shows SnackBar hint without callback',
      (tester) async {
    final service = _FakeProtonVpnService(const ProtonVpnState());
    addTearDown(service.dispose);

    await tester.pumpWidget(_wrap(ProtonVpnQuickToggle(service: service)));

    await tester.tap(find.byType(InkWell));
    await tester.pump();
    expect(
      find.text('Sign in to Proton VPN under Settings → Playback → Network.'),
      findsOneWidget,
    );
  });

  testWidgets('Sign-in dialog forwards CAPTCHA token on retry', (tester) async {
    final service = _FakeProtonVpnService(const ProtonVpnState());
    addTearDown(service.dispose);
    service.nextLoginResult = const ProtonAuthCaptchaRequired(
      humanVerificationToken: 'hv-tok-123',
      methods: ['captcha'],
      message: 'Human verification required',
      webUrl: 'https://verify.proton.me/?methods=captcha&token=hv-tok-123',
    );

    await tester.pumpWidget(_wrap(ProtonVpnPanel(service: service)));
    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'Proton email or username'),
      'user@proton.me',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'hunter2',
    );
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, 'Sign in'),
      ),
    );
    await tester.pumpAndSettle();

    expect(service.lastHvToken, isNull);
    expect(find.text('Verification required'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Retry sign in'), findsOneWidget);

    service.nextLoginResult = ProtonAuthSuccess(
      session: ProtonSession(
        uid: 'u1',
        accessToken: 'a1',
        refreshToken: 'r1',
        userId: 'id1',
        scopes: const ['full'],
        twoFactorEnabled: false,
        username: 'user@proton.me',
        expiresAt: DateTime.utc(2027),
      ),
      requiresTwoFactor: false,
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Retry sign in'));
    await tester.pumpAndSettle();

    expect(service.lastHvToken, 'hv-tok-123');
    expect(service.lastHvType, 'captcha');
  });

  testWidgets('Change server button appears only in Fastest mode',
      (tester) async {
    final service = _FakeProtonVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.connected,
        localEndpoint: 'http://127.0.0.1:8888',
        activeServer: _sampleServer,
        servers: [_sampleServer, _secondServer],
      ),
    );
    addTearDown(service.dispose);

    await tester.pumpWidget(_wrap(ProtonVpnPanel(service: service)));
    expect(find.text('Change server'), findsOneWidget);

    await tester.tap(find.text('Country'));
    await tester.pumpAndSettle();
    expect(find.text('Change server'), findsNothing);

    await tester.tap(find.text('Server').last);
    await tester.pumpAndSettle();
    expect(find.text('Change server'), findsNothing);

    await tester.tap(find.text('Fastest'));
    await tester.pumpAndSettle();
    expect(find.text('Change server'), findsOneWidget);
  });

  testWidgets('Change server button invokes service when connected and is disabled when disconnected',
      (tester) async {
    final service = _FakeProtonVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.disconnected,
        servers: [_sampleServer, _secondServer],
      ),
    );
    addTearDown(service.dispose);

    await tester.pumpWidget(_wrap(ProtonVpnPanel(service: service)));

    final disabledFinder = find.byWidgetPredicate(
      (w) => w is OutlinedButton && w.onPressed == null,
    );
    expect(disabledFinder, findsOneWidget);
    await tester.tap(find.text('Change server'));
    await tester.pump();
    expect(service.changeServerCalls, 0);

    service.setStateForTest(
      service.state.copyWith(
        status: ProtonVpnStatus.connected,
        localEndpoint: 'http://127.0.0.1:8888',
        activeServer: _sampleServer,
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Change server'));
    await tester.pump();
    expect(service.changeServerCalls, 1);
  });

  testWidgets('ProtonVpnPanel Test connection row opens ProtonSpeedtestDialog',
      (tester) async {
    final vpn = _FakeProtonVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.disconnected,
        servers: [_sampleServer, _secondServer],
      ),
    );
    final speedtest = _NoopSpeedtestService(vpn);
    addTearDown(vpn.dispose);
    addTearDown(speedtest.dispose);

    await tester.pumpWidget(
      _wrap(ProtonVpnPanel(service: vpn, speedtestService: speedtest)),
    );

    expect(find.text('Test connection'), findsOneWidget);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Run test'));
    await tester.pumpAndSettle();

    expect(find.byType(ProtonSpeedtestDialog), findsOneWidget);
    expect(find.text('Connection test'), findsOneWidget);
    expect(find.text('Direct (VPN Off)'), findsOneWidget);
  });

  testWidgets('ProtonSpeedtestButton is enabled when VPN is Off and On',
      (tester) async {
    final vpn = _FakeProtonVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.disconnected,
        servers: [_sampleServer, _secondServer],
      ),
    );
    final speedtest = _NoopSpeedtestService(vpn);
    addTearDown(vpn.dispose);
    addTearDown(speedtest.dispose);

    await tester.pumpWidget(
      _wrap(
        ProtonSpeedtestButton(
          service: vpn,
          speedtestService: speedtest,
          open: true,
        ),
      ),
    );

    expect(find.text('Speed test'), findsOneWidget);
    expect(find.byIcon(Icons.speed_rounded), findsOneWidget);

    // Works when VPN is Off.
    await tester.tap(find.byType(InkWell));
    await tester.pumpAndSettle();
    expect(find.byType(ProtonSpeedtestDialog), findsOneWidget);
    expect(find.text('Direct (VPN Off)'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await tester.pumpAndSettle();

    // Works when VPN is On.
    vpn.setStateForTest(
      vpn.state.copyWith(
        status: ProtonVpnStatus.connected,
        localEndpoint: 'http://127.0.0.1:8888',
        activeServer: _sampleServer,
      ),
    );
    await tester.pump();

    await tester.tap(find.byType(InkWell));
    await tester.pumpAndSettle();
    expect(find.byType(ProtonSpeedtestDialog), findsOneWidget);
    expect(find.text('Via Proton'), findsOneWidget);
  });
}

class _NoopSpeedtestService extends ProtonSpeedtestService {
  _NoopSpeedtestService(ProtonVpnService vpnService)
      : super(vpnService: vpnService);

  @override
  bool get isRunning => false;

  @override
  ProtonSpeedtestProgress get progress => const ProtonSpeedtestProgress();

  @override
  ProtonSpeedtestResult? get lastResult => null;

  @override
  Future<ProtonSpeedtestResult> run({
    void Function(ProtonSpeedtestProgress progress)? onProgress,
  }) async {
    throw const ProtonSpeedtestException('Not implemented in panel test');
  }

  @override
  void cancel() {}
}
