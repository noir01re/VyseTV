import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/data/net.dart';
import 'package:vyse_tv/data/sources/plugins/js_plugins.dart';
import 'package:vyse_tv/mpv/player/player_native.dart';

class _FallbackOverrides extends HttpOverrides {
  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      'PROXY 10.0.0.99:3128';
}

void main() {
  tearDown(ProtonVpnProxy.resetAdopted);

  group('ProtonVpnProxy', () {
    test('routes external hosts through active proxy', () {
      ProtonVpnProxy.adopt('127.0.0.1:41234');

      expect(
        ProtonVpnProxy.findProxyForUri(Uri.parse('https://example.com/path')),
        'PROXY 127.0.0.1:41234',
      );
      expect(
        ProtonVpnProxy.findProxyForClient(Uri.parse('http://cdn.movies.org/a')),
        'PROXY 127.0.0.1:41234',
      );
    });

    test('bypasses loopback, RFC1918, local domains, and Proton API domains', () {
      ProtonVpnProxy.adopt('127.0.0.1:41234');

      final bypassed = [
        'http://127.0.0.1:8080/key/hls/master.m3u8',
        'http://localhost:32400/library',
        'http://192.168.1.50/video.mp4',
        'http://10.0.0.5/stream',
        'http://172.16.4.2/stream',
        'http://nas.local:8096/Items',
        'https://account.proton.me/api/auth',
        'https://vpn-api.proton.me/vpn/v1/logicals',
        'https://api.protonvpn.ch/vpn/location',
      ];

      for (final raw in bypassed) {
        expect(
          ProtonVpnProxy.findProxyForUri(Uri.parse(raw)),
          'DIRECT',
          reason: 'Expected DIRECT for $raw',
        );
      }
    });

    test('falls back to previous HttpOverrides or DIRECT when inactive', () {
      ProtonVpnProxy.adopt(null);

      expect(
        ProtonVpnProxy.findProxyForUri(
          Uri.parse('https://example.com'),
          environment: const {},
        ),
        'DIRECT',
      );
      expect(
        ProtonVpnProxy.findProxyForUri(
          Uri.parse('https://example.com'),
          environment: const {},
          fallback: _FallbackOverrides(),
        ),
        'PROXY 10.0.0.99:3128',
      );
    });

    test('carry and adopt propagate active host:port across isolates', () async {
      ProtonVpnProxy.adopt('127.0.0.1:45555');
      final carried = ProtonVpnProxy.carry();
      expect(carried, '127.0.0.1:45555');

      final result = await Isolate.run(() {
        ProtonVpnProxy.adopt(carried);
        return (
          external: ProtonVpnProxy.findProxyForUri(
            Uri.parse('https://example.com'),
          ),
          local: ProtonVpnProxy.findProxyForUri(
            Uri.parse('http://127.0.0.1:9000/hls/index.m3u8'),
          ),
        );
      });

      expect(result.external, 'PROXY 127.0.0.1:45555');
      expect(result.local, 'DIRECT');

      ProtonVpnProxy.adopt('');
      expect(ProtonVpnProxy.activeHostPort, isNull);
    });
  });

  group('PlayerNative.resolveMpvHttpProxy', () {
    const endpoint = 'http://127.0.0.1:41234';

    test('uses active endpoint for external HTTP/HTTPS media', () {
      expect(
        PlayerNative.resolveMpvHttpProxy(
          activeEndpoint: endpoint,
          mediaUri: 'https://cdn.example.com/movie.mkv',
        ),
        endpoint,
      );
      expect(
        PlayerNative.resolveMpvHttpProxy(
          activeEndpoint: endpoint,
          mediaUri: 'http://stream.example.org/live.m3u8',
        ),
        endpoint,
      );
      expect(
        PlayerNative.resolveMpvHttpProxy(
          activeEndpoint: endpoint,
          mediaUri: null,
        ),
        endpoint,
      );
    });

    test('returns empty string for StreamProxy, bypass hosts, local files, or inactive VPN', () {
      final directUris = [
        'http://127.0.0.1:8080/abc/hls/master.m3u8',
        'http://localhost:8080/stream.mp4',
        'http://192.168.1.25:32400/video.mkv',
        'http://media.local/video.mkv',
        'file:///home/user/video.mp4',
      ];

      for (final uri in directUris) {
        expect(
          PlayerNative.resolveMpvHttpProxy(
            activeEndpoint: endpoint,
            mediaUri: uri,
          ),
          '',
          reason: 'Expected empty http-proxy for $uri',
        );
      }

      expect(
        PlayerNative.resolveMpvHttpProxy(
          activeEndpoint: null,
          mediaUri: 'https://cdn.example.com/movie.mkv',
        ),
        '',
      );
      expect(
        PlayerNative.resolveMpvHttpProxy(
          activeEndpoint: '',
          mediaUri: 'https://cdn.example.com/movie.mkv',
        ),
        '',
      );
    });
  });

  group('js_plugins checkHostForTest', () {
    final originalLookup = EncryptedDns.systemLookup;

    tearDown(() {
      EncryptedDns.systemLookup = originalLookup;
      ProtonVpnProxy.resetAdopted();
    });

    test('skips DNS lookup when Proton VPN proxy is active', () async {
      var lookupCalls = 0;
      EncryptedDns.systemLookup = (host, {type = InternetAddressType.any}) async {
        lookupCalls++;
        return [InternetAddress('127.0.0.1')];
      };
      ProtonVpnProxy.adopt('127.0.0.1:41234');

      await checkHostForTest(Uri.parse('https://example.com/path'));
      expect(lookupCalls, 0);
    });

    test('still rejects non-http(s) schemes and plainly local hosts when Proton VPN proxy is active', () async {
      ProtonVpnProxy.adopt('127.0.0.1:41234');

      await expectLater(checkHostForTest(Uri.parse('file:///etc/passwd')), throwsStateError);
      await expectLater(checkHostForTest(Uri.parse('ftp://example.com/a')), throwsStateError);
      for (final local in [
        'http://127.0.0.1:8080/',
        'http://192.168.1.1/',
        'http://10.0.0.1/',
        'http://localhost/',
        'http://nas.local/',
        'http://app.localhost/',
        'http://svc.internal/',
      ]) {
        await expectLater(checkHostForTest(Uri.parse(local)), throwsStateError, reason: 'Expected rejection for $local');
      }
    });

    test('performs DNS lookup and rejects private resolution when Proton VPN proxy is inactive', () async {
      var lookupCalls = 0;
      EncryptedDns.systemLookup = (host, {type = InternetAddressType.any}) async {
        lookupCalls++;
        return [InternetAddress('127.0.0.1')];
      };
      ProtonVpnProxy.adopt(null);

      await expectLater(checkHostForTest(Uri.parse('https://rebind.example/path')), throwsStateError);
      expect(lookupCalls, 1);
    });
  });

  group('resetNetClientPool', () {
    test('allows subsequent requests on netClient without Client is closed', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var hits = 0;
      server.listen((req) async {
        hits++;
        req.response
          ..statusCode = HttpStatus.ok
          ..write('ok-$hits');
        await req.response.close();
      });

      final uri = Uri.parse('http://127.0.0.1:${server.port}/ping');

      final first = await netClient.get(uri);
      expect(first.statusCode, 200);
      expect(first.body, 'ok-1');

      resetNetClientPool();

      final second = await netClient.get(uri);
      expect(second.statusCode, 200);
      expect(second.body, 'ok-2');

      resetNetClientPool();

      final third = await netClient.get(uri);
      expect(third.statusCode, 200);
      expect(third.body, 'ok-3');
    });
  });
}
