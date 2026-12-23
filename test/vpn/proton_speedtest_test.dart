import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/data/net.dart' show ProtonVpnProxy;
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_speedtest.dart';
import 'package:vyse_tv/data/vpn/proton_vpn_service.dart';

class _FakeProtonVpnService extends ProtonVpnService {
  ProtonVpnState _fakeState = const ProtonVpnState();

  @override
  ProtonVpnState get state => _fakeState;

  void emit(ProtonVpnState next) {
    _fakeState = next;
    notifyListeners();
  }

  void pingListeners() {
    notifyListeners();
  }
}

class _TrackingHttpClient implements HttpClient {
  _TrackingHttpClient(this._inner);

  final HttpClient _inner;
  final List<bool> closeForceCalls = <bool>[];
  String Function(Uri uri)? recordedFindProxy;

  @override
  set findProxy(String Function(Uri url)? f) {
    recordedFindProxy = f;
    _inner.findProxy = f;
  }

  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;

  @override
  Duration get idleTimeout => _inner.idleTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) => _inner.getUrl(url);

  @override
  void close({bool force = false}) {
    closeForceCalls.add(force);
    _inner.close(force: force);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

ProtonLogicalServer _makeServer({
  required String id,
  required String name,
  required String exitCountry,
  List<String> exitIps = const <String>[],
}) {
  return ProtonLogicalServer(
    id: id,
    name: name,
    domain: '$name.protonvpn.net',
    entryCountry: exitCountry,
    exitCountry: exitCountry,
    tier: 2,
    features: 0,
    load: 15,
    score: 1.0,
    status: 1,
    servers: [
      for (final ip in exitIps)
        ProtonPhysicalServer(
          domain: '$name.node.protonvpn.net',
          entryIp: '10.0.0.1',
          exitIp: ip,
          label: '0',
          status: 1,
        ),
    ],
  );
}

ProtonVpnState _connectedState(ProtonLogicalServer server) {
  return ProtonVpnState(
    status: ProtonVpnStatus.connected,
    activeServer: server,
    localEndpoint: 'http://127.0.0.1:41234',
  );
}

void main() {
  group('ProtonSpeedtest pure helpers', () {
    test('evaluateExitIpMatch covers exactMatch, countryMatch, mismatchOrUnknown, direct', () {
      final server = _makeServer(
        id: 'srv-ch',
        name: 'CH#42',
        exitCountry: 'CH',
        exitIps: const <String>['185.159.157.10', '185.159.157.11'],
      );

      expect(
        ProtonSpeedtestService.evaluateExitIpMatch(
          viaProton: false,
          activeServer: server,
          ip: '185.159.157.10',
          country: 'CH',
        ),
        ProtonExitIpMatch.direct,
      );

      expect(
        ProtonSpeedtestService.evaluateExitIpMatch(
          viaProton: true,
          activeServer: server,
          ip: '185.159.157.11',
          country: 'DE',
        ),
        ProtonExitIpMatch.exactMatch,
      );

      expect(
        ProtonSpeedtestService.evaluateExitIpMatch(
          viaProton: true,
          activeServer: server,
          ip: '185.159.157.99',
          country: 'ch',
        ),
        ProtonExitIpMatch.countryMatch,
      );

      expect(
        ProtonSpeedtestService.evaluateExitIpMatch(
          viaProton: true,
          activeServer: server,
          ip: '1.2.3.4',
          country: 'US',
        ),
        ProtonExitIpMatch.mismatchOrUnknown,
      );

      expect(
        ProtonSpeedtestService.evaluateExitIpMatch(
          viaProton: true,
          activeServer: server,
          ip: '1.2.3.4',
          country: null,
        ),
        ProtonExitIpMatch.mismatchOrUnknown,
      );
    });

    test('computeMedian handles odd and even lists', () {
      expect(ProtonSpeedtestService.computeMedian(const <double>[50, 10, 30]), 30);
      expect(ProtonSpeedtestService.computeMedian(const <double>[40, 10, 30, 20]), 25);
      expect(() => ProtonSpeedtestService.computeMedian(const <double>[]), throwsArgumentError);
    });

    test('computeMbps calculates decimal megabits per second', () {
      // 1,000,000 bytes in 1 second = 8 Mbps.
      expect(
        ProtonSpeedtestService.computeMbps(1000000, const Duration(seconds: 1)),
        closeTo(8.0, 0.0001),
      );
      expect(
        ProtonSpeedtestService.computeMbps(0, const Duration(seconds: 1)),
        0.0,
      );
      expect(
        ProtonSpeedtestService.computeMbps(1000, Duration.zero),
        0.0,
      );
    });

    test('parseExitIpJson handles ipwho.is, ipinfo.io, api.ipify.org, and failure payloads', () {
      final ipwho = ProtonSpeedtestService.parseExitIpJson(
        <String, dynamic>{
          'ip': '185.159.157.10',
          'success': true,
          'country': 'Switzerland',
          'country_code': 'CH',
          'city': 'Zurich',
          'connection': <String, dynamic>{'isp': 'Proton AG'},
        },
        Uri.parse('https://ipwho.is/'),
      );
      expect(ipwho, isNotNull);
      expect(ipwho!.ip, '185.159.157.10');
      expect(ipwho.country, 'CH');
      expect(ipwho.city, 'Zurich');
      expect(ipwho.isp, 'Proton AG');

      final ipwhoFailed = ProtonSpeedtestService.parseExitIpJson(
        <String, dynamic>{'success': false, 'message': 'rate limited'},
        Uri.parse('https://ipwho.is/'),
      );
      expect(ipwhoFailed, isNull);

      final ipinfo = ProtonSpeedtestService.parseExitIpJson(
        <String, dynamic>{
          'ip': '193.36.118.22',
          'country': 'DE',
          'city': 'Frankfurt',
          'org': 'AS209103 Proton AG',
        },
        Uri.parse('https://ipinfo.io/json'),
      );
      expect(ipinfo, isNotNull);
      expect(ipinfo!.ip, '193.36.118.22');
      expect(ipinfo.country, 'DE');
      expect(ipinfo.city, 'Frankfurt');
      expect(ipinfo.isp, 'AS209103 Proton AG');

      final ipify = ProtonSpeedtestService.parseExitIpJson(
        <String, dynamic>{'ip': '203.0.113.5'},
        Uri.parse('https://api.ipify.org?format=json'),
      );
      expect(ipify, isNotNull);
      expect(ipify!.ip, '203.0.113.5');
      expect(ipify.country, isNull);
      expect(ipify.city, isNull);
      expect(ipify.isp, isNull);
    });
  });

  group('ProtonSpeedtestService with loopback HttpServer', () {
    late HttpServer server;
    late Uri baseUri;
    late _FakeProtonVpnService vpnService;
    late List<_TrackingHttpClient> createdClients;
    late List<String> logs;
    late Future<void> Function(HttpRequest request) handler;

    setUp(() async {
      vpnService = _FakeProtonVpnService();
      createdClients = <_TrackingHttpClient>[];
      logs = <String>[];
      handler = (req) async {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      };

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUri = Uri.parse('http://${server.address.address}:${server.port}');
      server.listen((req) => unawaited(handler(req)));
    });

    tearDown(() async {
      await server.close(force: true);
    });

    ProtonSpeedtestService createService({
      List<Uri>? ipEndpoints,
      Uri? latencyUrl,
      List<Uri>? downloadUrls,
      Duration downloadTimeCap = const Duration(seconds: 6),
      Duration requestTimeout = const Duration(seconds: 5),
      DateTime Function()? nowFn,
    }) {
      return ProtonSpeedtestService(
        vpnService: vpnService,
        clientFactory: () {
          final client = _TrackingHttpClient(HttpClient());
          createdClients.add(client);
          return client;
        },
        ipEndpoints: ipEndpoints ??
            <Uri>[
              baseUri.resolve('/ipwho'),
              baseUri.resolve('/ipinfo'),
              baseUri.resolve('/ipify'),
            ],
        latencyUrl: latencyUrl ?? baseUri.resolve('/latency'),
        downloadUrls: downloadUrls ??
            <Uri>[
              baseUri.resolve('/download-primary'),
              baseUri.resolve('/download-fallback'),
            ],
        downloadTimeCap: downloadTimeCap,
        requestTimeout: requestTimeout,
        logFn: logs.add,
        nowFn: nowFn ?? () => DateTime.utc(2026, 12, 23, 20, 0, 0),
      );
    }

    test('primary ipwho.is success, exactMatch, dedicated proxy client, and lastResult stored', () async {
      final active = _makeServer(
        id: 'srv-ch-42',
        name: 'CH#42',
        exitCountry: 'CH',
        exitIps: const <String>['185.159.157.10'],
      );
      vpnService.emit(_connectedState(active));

      var latencyCount = 0;
      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode(<String, dynamic>{
                'ip': '185.159.157.10',
                'success': true,
                'country_code': 'CH',
                'country': 'Switzerland',
                'city': 'Zurich',
                'connection': <String, dynamic>{'isp': 'Proton AG'},
              }),
            );
            await req.response.close();
            return;
          case '/latency':
            latencyCount++;
            await req.response.close();
            return;
          case '/download-primary':
            req.response.add(List<int>.filled(64 * 1024, 65));
            await req.response.close();
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final phases = <ProtonSpeedtestPhase>[];
      final service = createService();
      addTearDown(service.dispose);

      final result = await service.run(onProgress: (p) => phases.add(p.phase));

      expect(result.ip, '185.159.157.10');
      expect(result.country, 'CH');
      expect(result.city, 'Zurich');
      expect(result.isp, 'Proton AG');
      expect(result.viaProton, isTrue);
      expect(result.serverId, 'srv-ch-42');
      expect(result.serverName, 'CH#42');
      expect(result.exitCountry, 'CH');
      expect(result.matchState, ProtonExitIpMatch.exactMatch);
      expect(result.endpointUsed, baseUri.resolve('/ipwho').toString());
      expect(result.bytesDownloaded, 64 * 1024);
      expect(result.downloadMbps, greaterThan(0));
      expect(result.durationMs, greaterThanOrEqualTo(0));
      expect(result.timestamp, DateTime.utc(2026, 12, 23, 20, 0, 0));
      expect(latencyCount, 3);
      expect(service.lastResult, same(result));

      expect(phases.first, ProtonSpeedtestPhase.checkingIp);
      expect(phases, contains(ProtonSpeedtestPhase.testingLatency));
      expect(phases, contains(ProtonSpeedtestPhase.testingDownload));
      expect(phases.last, ProtonSpeedtestPhase.completed);

      expect(createdClients, hasLength(1));
      expect(
        createdClients.single.recordedFindProxy,
        same(ProtonVpnProxy.findProxyForClient),
      );
      expect(createdClients.single.closeForceCalls, equals(<bool>[true]));
      expect(logs, isNotEmpty);
      expect(logs.every((l) => l.startsWith('[ProtonSpeedtest]')), isTrue);
    });

    test('exit IP falls through on 404/500 to ipinfo.io (countryMatch)', () async {
      final active = _makeServer(
        id: 'srv-de',
        name: 'DE#7',
        exitCountry: 'DE',
        exitIps: const <String>['193.36.118.1'],
      );
      vpnService.emit(_connectedState(active));

      final ipRequests = <String>[];
      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            ipRequests.add('/ipwho');
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          case '/ipinfo':
            ipRequests.add('/ipinfo');
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode(<String, dynamic>{
                'ip': '193.36.118.99',
                'country': 'de',
                'city': 'Berlin',
                'org': 'AS209103 Proton AG',
              }),
            );
            await req.response.close();
            return;
          case '/latency':
            await req.response.close();
            return;
          case '/download-primary':
            req.response.add(List<int>.filled(32 * 1024, 66));
            await req.response.close();
            return;
          default:
            req.response.statusCode = HttpStatus.internalServerError;
            await req.response.close();
        }
      };

      final service = createService();
      addTearDown(service.dispose);
      final result = await service.run();

      expect(ipRequests, equals(<String>['/ipwho', '/ipinfo']));
      expect(result.ip, '193.36.118.99');
      expect(result.country, 'de');
      expect(result.city, 'Berlin');
      expect(result.isp, 'AS209103 Proton AG');
      expect(result.matchState, ProtonExitIpMatch.countryMatch);
      expect(result.endpointUsed, baseUri.resolve('/ipinfo').toString());
    });

    test('exit IP falls through to api.ipify.org yielding mismatchOrUnknown when VPN is on', () async {
      final active = _makeServer(
        id: 'srv-nl',
        name: 'NL#1',
        exitCountry: 'NL',
        exitIps: const <String>['185.159.158.1'],
      );
      vpnService.emit(_connectedState(active));

      final ipRequests = <String>[];
      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            ipRequests.add('/ipwho');
            req.response.statusCode = HttpStatus.internalServerError;
            await req.response.close();
            return;
          case '/ipinfo':
            ipRequests.add('/ipinfo');
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
            return;
          case '/ipify':
            ipRequests.add('/ipify');
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(<String, dynamic>{'ip': '203.0.113.42'}));
            await req.response.close();
            return;
          case '/latency':
            await req.response.close();
            return;
          case '/download-primary':
            req.response.add(List<int>.filled(16 * 1024, 67));
            await req.response.close();
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final service = createService();
      addTearDown(service.dispose);
      final result = await service.run();

      expect(ipRequests, equals(<String>['/ipwho', '/ipinfo', '/ipify']));
      expect(result.ip, '203.0.113.42');
      expect(result.country, isNull);
      expect(result.matchState, ProtonExitIpMatch.mismatchOrUnknown);
      expect(result.endpointUsed, baseUri.resolve('/ipify').toString());
    });

    test('direct mode when VPN is disconnected', () async {
      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode(<String, dynamic>{
                'ip': '198.51.100.7',
                'country_code': 'US',
                'city': 'New York',
                'isp': 'Local ISP',
              }),
            );
            await req.response.close();
            return;
          case '/latency':
            await req.response.close();
            return;
          case '/download-primary':
            req.response.add(List<int>.filled(16 * 1024, 68));
            await req.response.close();
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final service = createService();
      addTearDown(service.dispose);
      final result = await service.run();

      expect(result.viaProton, isFalse);
      expect(result.serverId, isNull);
      expect(result.serverName, isNull);
      expect(result.exitCountry, isNull);
      expect(result.matchState, ProtonExitIpMatch.direct);
    });

    test('3x TTFB latency computes median across samples', () async {
      final delaysMs = <int>[120, 20, 50];
      var sampleIndex = 0;

      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(<String, dynamic>{'ip': '198.51.100.9', 'country_code': 'US'}));
            await req.response.close();
            return;
          case '/latency':
            final delay = delaysMs[sampleIndex++];
            await Future<void>.delayed(Duration(milliseconds: delay));
            req.response.headers.contentLength = 0;
            await req.response.close();
            return;
          case '/download-primary':
            req.response.add(List<int>.filled(16 * 1024, 69));
            await req.response.close();
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final service = createService();
      addTearDown(service.dispose);
      final result = await service.run();

      expect(sampleIndex, 3);
      // Sorted delays: [20, 50, 120] -> median should be around 50ms.
      expect(result.latencyMs, greaterThanOrEqualTo(40));
      expect(result.latencyMs, lessThan(110));
    });

    test('download stops at time cap and computes accurate Mbps', () async {
      const chunkBytes = 10000;
      const chunkInterval = Duration(milliseconds: 50);
      const cap = Duration(milliseconds: 300);

      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(<String, dynamic>{'ip': '198.51.100.12', 'country_code': 'US'}));
            await req.response.close();
            return;
          case '/latency':
            await req.response.close();
            return;
          case '/download-primary':
            req.response.bufferOutput = false;
            final chunk = List<int>.filled(chunkBytes, 70);
            try {
              for (var i = 0; i < 40; i++) {
                req.response.add(chunk);
                await req.response.flush();
                await Future<void>.delayed(chunkInterval);
              }
              await req.response.close();
            } catch (_) {
              // Client disconnected cleanly at cap.
            }
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final sw = Stopwatch()..start();
      final service = createService(downloadTimeCap: cap);
      addTearDown(service.dispose);
      final result = await service.run();
      sw.stop();

      // Should stop right around the 300ms cap, well before 40 * 50ms = 2000ms.
      expect(sw.elapsedMilliseconds, lessThan(1200));
      expect(result.bytesDownloaded, greaterThan(0));
      expect(result.bytesDownloaded, lessThan(40 * chunkBytes));

      // ~10,000 bytes per 50ms = 200,000 B/s = 1.6 Mbps.
      expect(result.downloadMbps, greaterThan(0.5));
      expect(result.downloadMbps, lessThan(4.0));
      expect(createdClients.single.closeForceCalls, equals(<bool>[true]));
    });

    test('download falls back when primary returns 500 or 404', () async {
      final downloadRequests = <String>[];
      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(<String, dynamic>{'ip': '198.51.100.15', 'country_code': 'US'}));
            await req.response.close();
            return;
          case '/latency':
            await req.response.close();
            return;
          case '/download-primary':
            downloadRequests.add('/download-primary');
            req.response.statusCode = HttpStatus.internalServerError;
            await req.response.close();
            return;
          case '/download-fallback':
            downloadRequests.add('/download-fallback');
            req.response.add(List<int>.filled(48 * 1024, 71));
            await req.response.close();
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final service = createService();
      addTearDown(service.dispose);
      final result = await service.run();

      expect(downloadRequests, equals(<String>['/download-primary', '/download-fallback']));
      expect(result.bytesDownloaded, 48 * 1024);
      expect(result.downloadMbps, greaterThan(0));
    });

    test('cancel() mid-download aborts cleanly and calls close(force: true)', () async {
      final downloadStarted = Completer<void>();

      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(<String, dynamic>{'ip': '198.51.100.20', 'country_code': 'US'}));
            await req.response.close();
            return;
          case '/latency':
            await req.response.close();
            return;
          case '/download-primary':
            req.response.bufferOutput = false;
            if (!downloadStarted.isCompleted) downloadStarted.complete();
            try {
              for (var i = 0; i < 100; i++) {
                req.response.add(List<int>.filled(8192, 72));
                await req.response.flush();
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
              await req.response.close();
            } catch (_) {
              // Socket closed by client cancel().
            }
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final service = createService(downloadTimeCap: const Duration(seconds: 5));
      addTearDown(service.dispose);

      final future = service.run();
      await downloadStarted.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      service.cancel();

      await expectLater(
        future,
        throwsA(
          isA<ProtonSpeedtestCancelledException>()
              .having((e) => e.stale, 'stale', isFalse),
        ),
      );
      expect(service.phase, ProtonSpeedtestPhase.cancelled);
      expect(service.progress.abortedAsStale, isFalse);
      expect(service.lastResult, isNull);
      expect(createdClients.single.closeForceCalls, equals(<bool>[true]));
    });

    test('VPN disconnect mid-run aborts as stale and closes client', () async {
      final active = _makeServer(
        id: 'srv-1',
        name: 'CH#1',
        exitCountry: 'CH',
        exitIps: const <String>['185.159.157.1'],
      );
      vpnService.emit(_connectedState(active));

      final downloadStarted = Completer<void>();
      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(<String, dynamic>{'ip': '185.159.157.1', 'country_code': 'CH'}));
            await req.response.close();
            return;
          case '/latency':
            await req.response.close();
            return;
          case '/download-primary':
            req.response.bufferOutput = false;
            if (!downloadStarted.isCompleted) downloadStarted.complete();
            try {
              for (var i = 0; i < 100; i++) {
                req.response.add(List<int>.filled(8192, 73));
                await req.response.flush();
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
              await req.response.close();
            } catch (_) {}
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final service = createService(downloadTimeCap: const Duration(seconds: 5));
      addTearDown(service.dispose);

      final future = service.run();
      await downloadStarted.future.timeout(const Duration(seconds: 5));
      vpnService.emit(const ProtonVpnState(status: ProtonVpnStatus.disconnected));

      await expectLater(
        future,
        throwsA(
          isA<ProtonSpeedtestCancelledException>()
              .having((e) => e.stale, 'stale', isTrue),
        ),
      );
      expect(service.phase, ProtonSpeedtestPhase.cancelled);
      expect(service.progress.abortedAsStale, isTrue);
      expect(createdClients.single.closeForceCalls, equals(<bool>[true]));
    });

    test('server hot-swap mid-run aborts as stale and closes client', () async {
      final serverA = _makeServer(
        id: 'srv-a',
        name: 'CH#1',
        exitCountry: 'CH',
        exitIps: const <String>['185.159.157.1'],
      );
      final serverB = _makeServer(
        id: 'srv-b',
        name: 'DE#2',
        exitCountry: 'DE',
        exitIps: const <String>['193.36.118.2'],
      );
      vpnService.emit(_connectedState(serverA));

      final downloadStarted = Completer<void>();
      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(<String, dynamic>{'ip': '185.159.157.1', 'country_code': 'CH'}));
            await req.response.close();
            return;
          case '/latency':
            await req.response.close();
            return;
          case '/download-primary':
            req.response.bufferOutput = false;
            if (!downloadStarted.isCompleted) downloadStarted.complete();
            try {
              for (var i = 0; i < 100; i++) {
                req.response.add(List<int>.filled(8192, 74));
                await req.response.flush();
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
              await req.response.close();
            } catch (_) {}
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final service = createService(downloadTimeCap: const Duration(seconds: 5));
      addTearDown(service.dispose);

      final future = service.run();
      await downloadStarted.future.timeout(const Duration(seconds: 5));
      vpnService.emit(_connectedState(serverB));

      await expectLater(
        future,
        throwsA(
          isA<ProtonSpeedtestCancelledException>()
              .having((e) => e.stale, 'stale', isTrue),
        ),
      );
      expect(service.phase, ProtonSpeedtestPhase.cancelled);
      expect(service.progress.abortedAsStale, isTrue);
      expect(createdClients.single.closeForceCalls, equals(<bool>[true]));
    });

    test('unrelated VPN listener notification (same connected state and server id) does not abort', () async {
      final serverA = _makeServer(
        id: 'srv-same',
        name: 'CH#1',
        exitCountry: 'CH',
        exitIps: const <String>['185.159.157.1'],
      );
      vpnService.emit(_connectedState(serverA));

      handler = (req) async {
        switch (req.uri.path) {
          case '/ipwho':
            vpnService.pingListeners();
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(<String, dynamic>{'ip': '185.159.157.1', 'country_code': 'CH'}));
            await req.response.close();
            return;
          case '/latency':
            vpnService.pingListeners();
            await req.response.close();
            return;
          case '/download-primary':
            req.response.add(List<int>.filled(16 * 1024, 75));
            await req.response.close();
            return;
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      };

      final service = createService();
      addTearDown(service.dispose);
      final result = await service.run();

      expect(result.matchState, ProtonExitIpMatch.exactMatch);
      expect(service.phase, ProtonSpeedtestPhase.completed);
    });
  });
}
