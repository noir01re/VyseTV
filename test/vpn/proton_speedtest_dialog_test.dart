import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_speedtest.dart';
import 'package:vyse_tv/data/vpn/proton_vpn_service.dart';
import 'package:vyse_tv/widgets/proton_speedtest_dialog.dart';

class _FakeVpnService extends ProtonVpnService {
  _FakeVpnService(this._state);

  ProtonVpnState _state;
  int changeServerCalls = 0;

  @override
  ProtonVpnState get state => _state;

  void setStateForTest(ProtonVpnState next) {
    _state = next;
    notifyListeners();
  }

  @override
  Future<bool> changeServerToDifferentCountry() async {
    changeServerCalls++;
    return true;
  }
}

class _FakeSpeedtestService extends ProtonSpeedtestService {
  _FakeSpeedtestService({
    required ProtonVpnService vpnService,
    ProtonSpeedtestProgress initialProgress = const ProtonSpeedtestProgress(),
    ProtonSpeedtestResult? initialLastResult,
  })  : _fakeProgress = initialProgress,
        _fakeLastResult = initialLastResult,
        super(vpnService: vpnService);

  ProtonSpeedtestProgress _fakeProgress;
  ProtonSpeedtestResult? _fakeLastResult;
  bool _fakeRunning = false;

  int runCalls = 0;
  int cancelCalls = 0;
  Completer<ProtonSpeedtestResult>? pendingRun;

  @override
  ProtonSpeedtestProgress get progress => _fakeProgress;

  @override
  ProtonSpeedtestResult? get lastResult => _fakeLastResult;

  @override
  bool get isRunning => _fakeRunning;

  void setProgress(
    ProtonSpeedtestProgress next, {
    bool? running,
    ProtonSpeedtestResult? lastResult,
  }) {
    _fakeProgress = next;
    if (running != null) _fakeRunning = running;
    if (lastResult != null) _fakeLastResult = lastResult;
    notifyListeners();
  }

  @override
  Future<ProtonSpeedtestResult> run({
    void Function(ProtonSpeedtestProgress progress)? onProgress,
  }) {
    runCalls++;
    _fakeRunning = true;
    final completer = Completer<ProtonSpeedtestResult>();
    pendingRun = completer;
    _fakeProgress =
        const ProtonSpeedtestProgress(phase: ProtonSpeedtestPhase.checkingIp);
    onProgress?.call(_fakeProgress);
    notifyListeners();
    return completer.future;
  }

  @override
  void cancel() {
    cancelCalls++;
    _fakeRunning = false;
    _fakeProgress = _fakeProgress.copyWith(
      phase: ProtonSpeedtestPhase.cancelled,
      abortedAsStale: false,
      errorMessage: 'Speedtest cancelled',
    );
    notifyListeners();
    final c = pendingRun;
    pendingRun = null;
    if (c != null && !c.isCompleted) {
      c.completeError(const ProtonSpeedtestCancelledException(stale: false));
    }
  }
}

const _serverCh = ProtonLogicalServer(
  id: 'srv-ch',
  name: 'CH#1',
  domain: 'ch1.protonvpn.net',
  entryCountry: 'CH',
  exitCountry: 'CH',
  tier: 2,
  features: 0,
  load: 20,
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

const _serverNl = ProtonLogicalServer(
  id: 'srv-nl',
  name: 'NL#1',
  domain: 'nl1.protonvpn.net',
  entryCountry: 'NL',
  exitCountry: 'NL',
  tier: 2,
  features: 0,
  load: 25,
  score: 1.2,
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

ProtonSpeedtestResult _makeResult({
  required ProtonExitIpMatch matchState,
  bool viaProton = true,
  String ip = '1.2.3.5',
  String? country = 'CH',
  String? city = 'Zurich',
  String? isp = 'Proton AG',
  double latencyMs = 24.4,
  double downloadMbps = 87.6,
  int bytesDownloaded = 15000000,
  String endpointUsed = 'https://ipwho.is/',
  DateTime? timestamp,
}) {
  return ProtonSpeedtestResult(
    ip: ip,
    country: country,
    city: city,
    isp: isp,
    viaProton: viaProton,
    serverId: viaProton ? _serverCh.id : null,
    serverName: viaProton ? _serverCh.name : null,
    exitCountry: viaProton ? _serverCh.exitCountry : null,
    matchState: matchState,
    latencyMs: latencyMs,
    downloadMbps: downloadMbps,
    bytesDownloaded: bytesDownloaded,
    durationMs: 4200,
    endpointUsed: endpointUsed,
    timestamp: timestamp ?? DateTime.utc(2026, 12, 23, 12, 0),
  );
}

Widget _wrapDialog(
  ProtonSpeedtestService speedtest,
  ProtonVpnService vpn,
) {
  return MaterialApp(
    theme: ThemeData.dark(),
    home: Scaffold(
      body: ProtonSpeedtestDialog(
        speedtestService: speedtest,
        vpnService: vpn,
      ),
    ),
  );
}

void main() {
  testWidgets('idle state shows lastResult for comparison and Run test button',
      (tester) async {
    final vpn = _FakeVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.disconnected,
        servers: [_serverCh, _serverNl],
      ),
    );
    final previous = _makeResult(
      matchState: ProtonExitIpMatch.direct,
      viaProton: false,
      ip: '203.0.113.10',
      country: 'DE',
      city: 'Berlin',
      latencyMs: 12.0,
      downloadMbps: 140.2,
    );
    final speedtest = _FakeSpeedtestService(
      vpnService: vpn,
      initialLastResult: previous,
    );
    addTearDown(vpn.dispose);
    addTearDown(speedtest.dispose);

    await tester.pumpWidget(_wrapDialog(speedtest, vpn));

    expect(find.text('Direct (VPN Off)'), findsOneWidget);
    expect(find.text('Last result'), findsOneWidget);
    expect(find.text('203.0.113.10 · Berlin, DE'), findsOneWidget);
    expect(find.text('12 ms · 140.2 Mbps'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Run test'), findsOneWidget);
  });

  testWidgets('running state shows phase label and Cancel button calls cancel()',
      (tester) async {
    final vpn = _FakeVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.connected,
        localEndpoint: 'http://127.0.0.1:8888',
        activeServer: _serverCh,
        servers: [_serverCh, _serverNl],
      ),
    );
    final speedtest = _FakeSpeedtestService(vpnService: vpn);
    addTearDown(vpn.dispose);
    addTearDown(speedtest.dispose);

    await tester.pumpWidget(_wrapDialog(speedtest, vpn));
    expect(find.text('Via Proton'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Run test'));
    await tester.pump();
    expect(speedtest.runCalls, 1);
    expect(find.text('Checking IP…'), findsOneWidget);

    speedtest.setProgress(
      const ProtonSpeedtestProgress(
        phase: ProtonSpeedtestPhase.testingLatency,
        ip: '1.2.3.5',
        country: 'CH',
      ),
      running: true,
    );
    await tester.pump();
    expect(find.text('Testing latency…'), findsOneWidget);
    expect(find.text('1.2.3.5'), findsOneWidget);

    speedtest.setProgress(
      const ProtonSpeedtestProgress(
        phase: ProtonSpeedtestPhase.testingDownload,
        ip: '1.2.3.5',
        country: 'CH',
        latencyMs: 22.0,
        bytesDownloaded: 2500000,
        downloadMbps: 55.4,
      ),
      running: true,
    );
    await tester.pump();
    expect(find.text('Testing download…'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    expect(speedtest.cancelCalls, 1);
    expect(find.text('Test cancelled'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Run again'), findsOneWidget);
  });

  testWidgets('completed state renders all 4 exit-IP match badges',
      (tester) async {
    final cases = <(ProtonExitIpMatch, bool, String)>[
      (ProtonExitIpMatch.exactMatch, true, 'Exit IP verified'),
      (ProtonExitIpMatch.countryMatch, true, 'Country match'),
      (ProtonExitIpMatch.mismatchOrUnknown, true, 'Unverified / mismatch'),
      (ProtonExitIpMatch.direct, false, 'Direct baseline'),
    ];

    for (final (matchState, viaProton, expectedLabel) in cases) {
      final vpn = _FakeVpnService(
        ProtonVpnState(
          isAuthenticated: true,
          status: viaProton
              ? ProtonVpnStatus.connected
              : ProtonVpnStatus.disconnected,
          localEndpoint: viaProton ? 'http://127.0.0.1:8888' : null,
          activeServer: viaProton ? _serverCh : null,
          servers: const [_serverCh, _serverNl],
        ),
      );
      final result = _makeResult(
        matchState: matchState,
        viaProton: viaProton,
      );
      final speedtest = _FakeSpeedtestService(
        vpnService: vpn,
        initialProgress: ProtonSpeedtestProgress(
          phase: ProtonSpeedtestPhase.completed,
          result: result,
        ),
        initialLastResult: result,
      );

      await tester.pumpWidget(_wrapDialog(speedtest, vpn));
      expect(find.text(expectedLabel), findsOneWidget);
      expect(find.text('87.6 Mbps'), findsOneWidget);
      expect(find.text('24 ms'), findsOneWidget);
      expect(find.text('15.0 MB'), findsOneWidget);
      expect(find.text('ipwho.is'), findsOneWidget);
      expect(find.text('Via Proton'), viaProton ? findsOneWidget : findsNothing);
      expect(
        find.text('Direct (VPN Off)'),
        viaProton ? findsNothing : findsOneWidget,
      );
      expect(
        find.widgetWithText(OutlinedButton, 'Change server'),
        viaProton ? findsOneWidget : findsNothing,
      );

      speedtest.dispose();
      vpn.dispose();
    }
  });

  testWidgets('failed state shows error, Retry, and Change server when connected',
      (tester) async {
    final vpn = _FakeVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.connected,
        localEndpoint: 'http://127.0.0.1:8888',
        activeServer: _serverCh,
        servers: [_serverCh, _serverNl],
      ),
    );
    final speedtest = _FakeSpeedtestService(
      vpnService: vpn,
      initialProgress: const ProtonSpeedtestProgress(
        phase: ProtonSpeedtestPhase.failed,
        errorMessage: 'Unable to determine exit IP from configured endpoints',
      ),
    );
    addTearDown(vpn.dispose);
    addTearDown(speedtest.dispose);

    await tester.pumpWidget(_wrapDialog(speedtest, vpn));

    expect(find.text('Test failed'), findsOneWidget);
    expect(
      find.text('Unable to determine exit IP from configured endpoints'),
      findsOneWidget,
    );
    expect(find.widgetWithText(FilledButton, 'Retry'), findsOneWidget);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Change server'));
    await tester.pump();
    expect(vpn.changeServerCalls, 1);

    await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
    await tester.pump();
    expect(speedtest.runCalls, 1);
  });

  testWidgets('stale cancelled state shows VPN changed notice', (tester) async {
    final vpn = _FakeVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.disconnected,
        servers: [_serverCh, _serverNl],
      ),
    );
    final speedtest = _FakeSpeedtestService(
      vpnService: vpn,
      initialProgress: const ProtonSpeedtestProgress(
        phase: ProtonSpeedtestPhase.cancelled,
        abortedAsStale: true,
        errorMessage: 'Speedtest aborted because VPN state changed',
      ),
    );
    addTearDown(vpn.dispose);
    addTearDown(speedtest.dispose);

    await tester.pumpWidget(_wrapDialog(speedtest, vpn));

    expect(find.text('Test stopped (VPN changed)'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Run again'), findsOneWidget);
  });

  testWidgets('disposing dialog cancels an in-flight speedtest', (tester) async {
    final vpn = _FakeVpnService(
      const ProtonVpnState(
        isAuthenticated: true,
        status: ProtonVpnStatus.connected,
        localEndpoint: 'http://127.0.0.1:8888',
        activeServer: _serverCh,
        servers: [_serverCh, _serverNl],
      ),
    );
    final speedtest = _FakeSpeedtestService(vpnService: vpn);
    addTearDown(vpn.dispose);
    addTearDown(speedtest.dispose);

    await tester.pumpWidget(_wrapDialog(speedtest, vpn));
    await tester.tap(find.widgetWithText(FilledButton, 'Run test'));
    await tester.pump();
    expect(speedtest.isRunning, isTrue);

    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    await tester.pump();
    expect(speedtest.cancelCalls, 1);
  });
}
