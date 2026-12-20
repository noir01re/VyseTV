import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/data/vpn/proton_models.dart';
import 'package:vyse_tv/data/vpn/proton_proxy.dart';

ProtonLogicalServer _makeServer({
  String id = 'srv-1',
  String name = 'NL-FREE#1',
  String domain = 'nl-free-01.protonvpn.net',
  String exitCountry = 'NL',
  String label = '0',
}) {
  return ProtonLogicalServer(
    id: id,
    name: name,
    domain: domain,
    entryCountry: exitCountry,
    exitCountry: exitCountry,
    tier: 0,
    features: 0,
    load: 20,
    score: 0.5,
    status: 1,
    servers: [
      ProtonPhysicalServer(
        domain: domain,
        entryIp: '185.159.157.1',
        exitIp: '185.159.157.2',
        label: label,
        status: 1,
      ),
    ],
  );
}

ProtonProxyCredentials _makeCreds({
  String username = 'user-old',
  String password = 'pass-old',
}) {
  return ProtonProxyCredentials(
    username: username,
    password: password,
    expiresAt: DateTime.utc(2027, 1, 1),
    durationSeconds: 1200,
  );
}

/// Simple buffered reader for test sockets that separates HTTP headers from
/// any bytes that arrived in the same packet.
class _SocketHarness {
  _SocketHarness(this.socket) {
    _sub = socket.listen(
      (chunk) {
        _buffer.add(chunk);
        _wake();
      },
      onError: (Object error, StackTrace stackTrace) {
        _error = error;
        _done = true;
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
      cancelOnError: true,
    );
  }

  final Socket socket;
  late final StreamSubscription<Uint8List> _sub;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  bool _done = false;
  Object? _error;
  Completer<void>? _waiter;

  Future<String> readHeaders() async {
    while (true) {
      final bytes = _buffer.toBytes();
      final end = _indexOfHeaderEnd(bytes);
      if (end != -1) {
        final headerText = latin1.decode(bytes.sublist(0, end));
        _buffer.clear();
        if (end + 4 < bytes.length) {
          _buffer.add(bytes.sublist(end + 4));
        }
        return headerText;
      }
      if (_done) {
        if (_error != null) throw _error!;
        return latin1.decode(bytes);
      }
      await _wait();
    }
  }

  Future<Uint8List> readExact(int length) async {
    while (true) {
      final bytes = _buffer.toBytes();
      if (bytes.length >= length) {
        final result = Uint8List.fromList(bytes.sublist(0, length));
        _buffer.clear();
        if (length < bytes.length) {
          _buffer.add(bytes.sublist(length));
        }
        return result;
      }
      if (_done) {
        if (_error != null) throw _error!;
        _buffer.clear();
        return bytes;
      }
      await _wait();
    }
  }

  Future<String> readAllText() async {
    while (!_done) {
      await _wait();
    }
    if (_error != null) throw _error!;
    final bytes = _buffer.takeBytes();
    return latin1.decode(bytes);
  }

  Future<void> dispose() async {
    await _sub.cancel().catchError((_) {});
  }

  Future<void> _wait() {
    final waiter = Completer<void>();
    _waiter = waiter;
    return waiter.future;
  }

  void _wake() {
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      _waiter = null;
      waiter.complete();
    }
  }

  static int _indexOfHeaderEnd(Uint8List bytes) {
    for (var i = 0; i <= bytes.length - 4; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }
}

Future<ServerSocket> _bindMockServer(
  void Function(Socket socket) onConnection,
) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() async {
    await server.close();
  });
  server.listen(onConnection);
  return server;
}

Future<Socket> _connectProxy(ProtonLocalProxy proxy) async {
  final client = await Socket.connect(InternetAddress.loopbackIPv4, proxy.port!);
  addTearDown(client.destroy);
  return client;
}

Map<String, String> _parseHeaderMap(String rawHeaders) {
  final lines = rawHeaders.split('\r\n');
  final map = <String, String>{};
  for (var i = 1; i < lines.length; i++) {
    final line = lines[i];
    final colon = line.indexOf(':');
    if (colon <= 0) continue;
    map[line.substring(0, colon).trim().toLowerCase()] =
        line.substring(colon + 1).trim();
  }
  return map;
}

String _requestLine(String rawHeaders) => rawHeaders.split('\r\n').first;

String _statusLine(String rawHeaders) => rawHeaders.split('\r\n').first;

void main() {
  group('ProtonBypassRules.shouldBypass', () {
    test('bypasses empty and whitespace-only hosts', () {
      expect(ProtonBypassRules.shouldBypass(''), isTrue);
      expect(ProtonBypassRules.shouldBypass('   \t '), isTrue);
    });

    test('bypasses localhost and .local hostnames', () {
      expect(ProtonBypassRules.shouldBypass('localhost'), isTrue);
      expect(ProtonBypassRules.shouldBypass('LOCALHOST'), isTrue);
      expect(ProtonBypassRules.shouldBypass('sub.localhost.'), isTrue);
      expect(ProtonBypassRules.shouldBypass('printer.local'), isTrue);
      expect(ProtonBypassRules.shouldBypass('foo.bar.local.'), isTrue);
    });

    test('bypasses loopback, RFC1918, and link-local IPv4 literals', () {
      for (final ip in [
        '127.0.0.1',
        '127.255.0.1',
        '10.0.0.1',
        '172.16.0.1',
        '172.31.255.254',
        '192.168.1.100',
        '169.254.1.1',
      ]) {
        expect(ProtonBypassRules.shouldBypass(ip), isTrue, reason: ip);
      }
    });

    test('does not bypass public IPv4 literals', () {
      for (final ip in [
        '172.15.255.255',
        '172.32.0.1',
        '8.8.8.8',
        '1.1.1.1',
        '192.169.0.1',
      ]) {
        expect(ProtonBypassRules.shouldBypass(ip), isFalse, reason: ip);
      }
    });

    test('bypasses IPv6 loopback, link-local, ULA, and private IPv4-mapped', () {
      for (final ip in [
        '::1',
        '[::1]',
        'fe80::1',
        'fc00::1',
        'fd12:3456::1',
        '::ffff:127.0.0.1',
        '::ffff:192.168.1.5',
      ]) {
        expect(ProtonBypassRules.shouldBypass(ip), isTrue, reason: ip);
      }
    });

    test('does not bypass public IPv6 or public IPv4-mapped literals', () {
      expect(ProtonBypassRules.shouldBypass('2606:4700:4700::1111'), isFalse);
      expect(ProtonBypassRules.shouldBypass('::ffff:8.8.8.8'), isFalse);
    });

    test('bypasses default Proton API domains and subdomains only', () {
      for (final host in [
        'account.proton.me',
        'sub.account.proton.me',
        'vpn-api.proton.me',
        'api.protonvpn.ch',
      ]) {
        expect(ProtonBypassRules.shouldBypass(host), isTrue, reason: host);
      }

      for (final host in [
        'proton.me',
        'myaccount.proton.me',
        'example.com',
      ]) {
        expect(ProtonBypassRules.shouldBypass(host), isFalse, reason: host);
      }
    });

    test('matches extraDomains exactly and for subdomains', () {
      const extra = ['internal.example.test', '*.corp.localnet'];
      expect(
        ProtonBypassRules.shouldBypass(
          'internal.example.test',
          extraDomains: extra,
        ),
        isTrue,
      );
      expect(
        ProtonBypassRules.shouldBypass(
          'api.internal.example.test',
          extraDomains: extra,
        ),
        isTrue,
      );
      expect(
        ProtonBypassRules.shouldBypass(
          'myinternal.example.test',
          extraDomains: extra,
        ),
        isFalse,
      );
      expect(
        ProtonBypassRules.shouldBypass(
          'svc.corp.localnet',
          extraDomains: extra,
        ),
        isTrue,
      );
    });
  });

  group('ProtonLocalProxy lifecycle', () {
    test('reports stopped state before start()', () {
      final proxy = ProtonLocalProxy();
      addTearDown(proxy.stop);

      expect(proxy.isRunning, isFalse);
      expect(proxy.port, isNull);
      expect(proxy.endpoint, isNull);
      expect(proxy.hostPort, isNull);
    });

    test('binds loopback, preserves port on restart, updates upstream, and stops idempotently', () async {
      final proxy = ProtonLocalProxy();
      addTearDown(proxy.stop);

      final server1 = _makeServer(id: 's1', name: 'NL-FREE#1');
      final creds1 = _makeCreds(username: 'u1', password: 'p1');
      final endpoint1 = await proxy.start(server: server1, credentials: creds1);

      expect(proxy.isRunning, isTrue);
      expect(proxy.port, isNotNull);
      expect(proxy.port!, greaterThan(0));
      expect(endpoint1, 'http://127.0.0.1:${proxy.port}');
      expect(proxy.endpoint, endpoint1);
      expect(proxy.hostPort, '127.0.0.1:${proxy.port}');
      expect(proxy.activeServer, server1);
      expect(proxy.activeCredentials, creds1);

      final portBefore = proxy.port;
      final server2 = _makeServer(id: 's2', name: 'CH#2', exitCountry: 'CH');
      final creds2 = _makeCreds(username: 'u2', password: 'p2');
      final endpoint2 = await proxy.start(server: server2, credentials: creds2);

      expect(endpoint2, endpoint1);
      expect(proxy.port, portBefore);
      expect(proxy.activeServer, server2);
      expect(proxy.activeCredentials, creds2);

      final creds3 = _makeCreds(username: 'u3', password: 'p3');
      proxy.updateUpstream(credentials: creds3);
      expect(proxy.port, portBefore);
      expect(proxy.activeServer, server2);
      expect(proxy.activeCredentials, creds3);

      await proxy.stop();
      expect(proxy.isRunning, isFalse);
      expect(proxy.port, isNull);
      expect(proxy.endpoint, isNull);
      expect(proxy.hostPort, isNull);

      // Idempotent second stop
      await proxy.stop();
      expect(proxy.isRunning, isFalse);
    });
  });

  group('ProtonLocalProxy CONNECT tunneling', () {
    test('tunnels proxied CONNECT with auth header and preserves leftover bytes both ways', () async {
      final upstreamRequestCompleter = Completer<String>();
      final upstreamReceivedPayload = Completer<String>();
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          final headers = await reader.readHeaders();
          if (!upstreamRequestCompleter.isCompleted) {
            upstreamRequestCompleter.complete(headers);
          }

          // Send 200 and leftover tunnel bytes in a single write.
          socket.add(
            latin1.encode(
              'HTTP/1.1 200 Connection Established\r\n\r\nSERVER-HELLO',
            ),
          );
          await socket.flush();

          final clientBytes = await reader.readExact('CLIENT-HELLO'.length);
          if (!upstreamReceivedPayload.isCompleted) {
            upstreamReceivedPayload.complete(latin1.decode(clientBytes));
          }
          await socket.close();
        } finally {
          await reader.dispose();
        }
      });

      final directCalled = <String>[];
      final creds = _makeCreds(username: 'alice', password: 'secret');
      final proxy = ProtonLocalProxy(
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
        directConnector: (host, port) {
          directCalled.add('$host:$port');
          throw StateError('directConnector should not be called');
        },
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: creds);

      final client = await _connectProxy(proxy);
      final clientReader = _SocketHarness(client);
      addTearDown(clientReader.dispose);

      // Send CONNECT headers and leftover client tunnel bytes in one write.
      client.add(
        latin1.encode(
          'CONNECT example.com:443 HTTP/1.1\r\n'
          'Host: example.com:443\r\n'
          '\r\n'
          'CLIENT-HELLO',
        ),
      );
      await client.flush();

      final upstreamHeaders = await upstreamRequestCompleter.future;
      expect(_requestLine(upstreamHeaders), 'CONNECT example.com:443 HTTP/1.1');
      final parsedUpstreamHeaders = _parseHeaderMap(upstreamHeaders);
      expect(parsedUpstreamHeaders['host'], 'example.com:443');
      expect(parsedUpstreamHeaders['proxy-authorization'], creds.basicAuthHeader);

      final clientRespHeaders = await clientReader.readHeaders();
      expect(_statusLine(clientRespHeaders), 'HTTP/1.1 200 Connection Established');

      final serverHello = await clientReader.readExact('SERVER-HELLO'.length);
      expect(latin1.decode(serverHello), 'SERVER-HELLO');
      expect(await upstreamReceivedPayload.future, 'CLIENT-HELLO');
      expect(directCalled, isEmpty);
    });

    test('uses directConnector for bypassed CONNECT hosts', () async {
      final directServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          final ping = await reader.readExact(4);
          socket.add(latin1.encode('ECHO:${latin1.decode(ping)}'));
          await socket.flush();
          await socket.close();
        } finally {
          await reader.dispose();
        }
      });

      var upstreamCalls = 0;
      final directTargets = <String>[];
      final proxy = ProtonLocalProxy(
        upstreamConnector: (host, port) {
          upstreamCalls++;
          throw StateError('upstreamConnector should not be called');
        },
        directConnector: (host, port) {
          directTargets.add('$host:$port');
          return Socket.connect(InternetAddress.loopbackIPv4, directServer.port);
        },
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      for (final target in [
        '127.0.0.1:${directServer.port}',
        'localhost:443',
        'account.proton.me:443',
      ]) {
        final client = await _connectProxy(proxy);
        final clientReader = _SocketHarness(client);
        client.add(
          latin1.encode(
            'CONNECT $target HTTP/1.1\r\n'
            'Host: $target\r\n'
            '\r\n',
          ),
        );
        await client.flush();

        final respHeaders = await clientReader.readHeaders();
        expect(_statusLine(respHeaders), 'HTTP/1.1 200 Connection Established');

        client.add(latin1.encode('PING'));
        await client.flush();
        final echoed = await clientReader.readAllText();
        expect(echoed, 'ECHO:PING');
        await clientReader.dispose();
      }

      expect(upstreamCalls, 0);
      expect(directTargets, [
        '127.0.0.1:${directServer.port}',
        'localhost:443',
        'account.proton.me:443',
      ]);
    });

    test('coalesces concurrent 407 responses into a single credential refresh and retries', () async {
      final oldCreds = _makeCreds(username: 'old', password: 'pw');
      final newCreds = _makeCreds(username: 'new', password: 'pw');
      var initial407Count = 0;
      final allHit407 = Completer<void>();

      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          final headers = await reader.readHeaders();
          final auth = _parseHeaderMap(headers)['proxy-authorization'];
          if (auth == oldCreds.basicAuthHeader) {
            initial407Count++;
            if (initial407Count == 3 && !allHit407.isCompleted) {
              allHit407.complete();
            }
            socket.add(
              latin1.encode(
                'HTTP/1.1 407 Proxy Authentication Required\r\n'
                'Proxy-Authenticate: Basic realm="Proton"\r\n'
                'Content-Length: 0\r\n'
                '\r\n',
              ),
            );
            await socket.flush();
            await socket.close();
            return;
          }

          expect(auth, newCreds.basicAuthHeader);
          socket.add(
            latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\nOK'),
          );
          await socket.flush();
          await socket.close();
        } finally {
          await reader.dispose();
        }
      });

      var refreshCalls = 0;
      final proxy = ProtonLocalProxy(
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
        onAuthRequired: () async {
          refreshCalls++;
          await allHit407.future;
          return newCreds;
        },
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: oldCreds);

      Future<String> sendConnect() async {
        final client = await _connectProxy(proxy);
        final reader = _SocketHarness(client);
        try {
          client.add(
            latin1.encode(
              'CONNECT example.com:443 HTTP/1.1\r\n'
              'Host: example.com:443\r\n'
              '\r\n',
            ),
          );
          await client.flush();
          final headers = await reader.readHeaders();
          final body = await reader.readAllText();
          return '${_statusLine(headers)}|$body';
        } finally {
          await reader.dispose();
        }
      }

      final results = await Future.wait([
        sendConnect(),
        sendConnect(),
        sendConnect(),
      ]);

      expect(refreshCalls, 1);
      expect(initial407Count, 3);
      expect(results, everyElement('HTTP/1.1 200 Connection Established|OK'));
      expect(proxy.activeCredentials, newCreds);
    });

    test('returns 407 and closes cleanly when onAuthRequired returns null or retry also gets 407', () async {
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode(
              'HTTP/1.1 407 Proxy Authentication Required\r\n'
              'Proxy-Authenticate: Basic realm="Proton"\r\n'
              'Content-Length: 12\r\n'
              '\r\n'
              'unauthorized',
            ),
          );
          await socket.flush();
          await socket.close();
        } finally {
          await reader.dispose();
        }
      });

      var refreshCalls = 0;
      ProtonProxyCredentials? nextCreds;
      final proxy = ProtonLocalProxy(
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
        onAuthRequired: () async {
          refreshCalls++;
          return nextCreds;
        },
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      // Case 1: onAuthRequired returns null
      final client1 = await _connectProxy(proxy);
      final reader1 = _SocketHarness(client1);
      addTearDown(reader1.dispose);
      client1.add(
        latin1.encode('CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n'),
      );
      await client1.flush();
      final resp1 = await reader1.readHeaders();
      expect(_statusLine(resp1), startsWith('HTTP/1.1 407'));
      expect(refreshCalls, 1);
      expect(await reader1.readAllText(), isEmpty);

      // Case 2: onAuthRequired returns refreshed creds, but upstream still responds 407
      nextCreds = _makeCreds(username: 'retry', password: 'pw');
      final client2 = await _connectProxy(proxy);
      final reader2 = _SocketHarness(client2);
      addTearDown(reader2.dispose);
      client2.add(
        latin1.encode('CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n'),
      );
      await client2.flush();
      final resp2 = await reader2.readHeaders();
      expect(_statusLine(resp2), startsWith('HTTP/1.1 407'));
      expect(refreshCalls, 2);
      expect(await reader2.readAllText(), isEmpty);
    });

    test('forwards non-2xx upstream response (e.g. 403) cleanly', () async {
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode(
              'HTTP/1.1 403 Forbidden\r\n'
              'X-Reason: blocked\r\n'
              '\r\n',
            ),
          );
          await socket.flush();
          await socket.close();
        } finally {
          await reader.dispose();
        }
      });

      final proxy = ProtonLocalProxy(
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);
      client.add(
        latin1.encode('CONNECT blocked.example:443 HTTP/1.1\r\nHost: blocked.example:443\r\n\r\n'),
      );
      await client.flush();

      final headers = await reader.readHeaders();
      expect(_statusLine(headers), 'HTTP/1.1 403 Forbidden');
      final map = _parseHeaderMap(headers);
      expect(map['x-reason'], 'blocked');
      expect(map['connection'], 'close');
      expect(map['content-length'], '0');
    });
  });

  group('ProtonLocalProxy plain HTTP requests', () {
    test('proxied GET preserves absolute-form URI, replaces Proxy-Authorization, and sets Connection: close', () async {
      final receivedHeaders = Completer<String>();
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          final headers = await reader.readHeaders();
          receivedHeaders.complete(headers);
          socket.add(
            latin1.encode(
              'HTTP/1.1 200 OK\r\n'
              'Content-Length: 5\r\n'
              '\r\n'
              'hello',
            ),
          );
          await socket.flush();
          await socket.close();
        } finally {
          await reader.dispose();
        }
      });

      final creds = _makeCreds(username: 'real', password: 'pw');
      final proxy = ProtonLocalProxy(
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: creds);

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);

      client.add(
        latin1.encode(
          'GET http://example.com/path?a=1 HTTP/1.1\r\n'
          'Host: example.com\r\n'
          'Proxy-Authorization: Basic stale\r\n'
          'Proxy-Connection: keep-alive\r\n'
          'Connection: keep-alive\r\n'
          '\r\n',
        ),
      );
      await client.flush();

      final upstreamReq = await receivedHeaders.future;
      expect(_requestLine(upstreamReq), 'GET http://example.com/path?a=1 HTTP/1.1');
      final map = _parseHeaderMap(upstreamReq);
      expect(map['proxy-authorization'], creds.basicAuthHeader);
      expect(map['connection'], 'close');
      expect(map.containsKey('proxy-connection'), isFalse);

      final respHeaders = await reader.readHeaders();
      expect(_statusLine(respHeaders), 'HTTP/1.1 200 OK');
      expect(await reader.readAllText(), 'hello');
    });

    test('bypassed GET uses directConnector, rewrites to origin-form, and strips proxy headers', () async {
      final receivedHeaders = Completer<String>();
      final directServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          final headers = await reader.readHeaders();
          receivedHeaders.complete(headers);
          socket.add(
            latin1.encode(
              'HTTP/1.1 200 OK\r\n'
              'Content-Length: 5\r\n'
              '\r\n'
              'world',
            ),
          );
          await socket.flush();
          await socket.close();
        } finally {
          await reader.dispose();
        }
      });

      var upstreamCalls = 0;
      final proxy = ProtonLocalProxy(
        upstreamConnector: (host, port) {
          upstreamCalls++;
          throw StateError('upstreamConnector should not be called');
        },
        directConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, directServer.port),
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);

      client.add(
        latin1.encode(
          'GET http://127.0.0.1:${directServer.port}/hello HTTP/1.1\r\n'
          'Host: 127.0.0.1:${directServer.port}\r\n'
          'Proxy-Authorization: Basic secret\r\n'
          'Proxy-Connection: keep-alive\r\n'
          '\r\n',
        ),
      );
      await client.flush();

      final directReq = await receivedHeaders.future;
      expect(_requestLine(directReq), 'GET /hello HTTP/1.1');
      final map = _parseHeaderMap(directReq);
      expect(map.containsKey('proxy-authorization'), isFalse);
      expect(map.containsKey('proxy-connection'), isFalse);
      expect(upstreamCalls, 0);

      final respHeaders = await reader.readHeaders();
      expect(_statusLine(respHeaders), 'HTTP/1.1 200 OK');
      expect(await reader.readAllText(), 'world');
    });

    test('retries proxied GET and buffered small POST once after 407', () async {
      final oldCreds = _makeCreds(username: 'old', password: 'pw');
      final newCreds = _makeCreds(username: 'new', password: 'pw');
      final bodiesReceived = <String>[];

      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          final headers = await reader.readHeaders();
          final map = _parseHeaderMap(headers);
          if (map['proxy-authorization'] == oldCreds.basicAuthHeader) {
            socket.add(
              latin1.encode(
                'HTTP/1.1 407 Proxy Authentication Required\r\n'
                'Content-Length: 0\r\n'
                '\r\n',
              ),
            );
            await socket.flush();
            await socket.close();
            return;
          }

          final contentLength = int.tryParse(map['content-length'] ?? '0') ?? 0;
          if (contentLength > 0) {
            final body = await reader.readExact(contentLength);
            bodiesReceived.add(latin1.decode(body));
          }

          socket.add(
            latin1.encode(
              'HTTP/1.1 200 OK\r\n'
              'Content-Length: 2\r\n'
              '\r\n'
              'ok',
            ),
          );
          await socket.flush();
          await socket.close();
        } finally {
          await reader.dispose();
        }
      });

      var refreshCalls = 0;
      final proxy = ProtonLocalProxy(
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
        onAuthRequired: () async {
          refreshCalls++;
          return newCreds;
        },
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: oldCreds);

      // GET retry
      final getClient = await _connectProxy(proxy);
      final getReader = _SocketHarness(getClient);
      addTearDown(getReader.dispose);
      getClient.add(
        latin1.encode(
          'GET http://example.com/retry HTTP/1.1\r\n'
          'Host: example.com\r\n'
          '\r\n',
        ),
      );
      await getClient.flush();
      expect(_statusLine(await getReader.readHeaders()), 'HTTP/1.1 200 OK');
      expect(await getReader.readAllText(), 'ok');
      expect(refreshCalls, 1);

      // Reset creds to stale and test buffered small POST retry
      proxy.updateUpstream(credentials: oldCreds);
      const postBody = 'a=1&b=2';
      final postClient = await _connectProxy(proxy);
      final postReader = _SocketHarness(postClient);
      addTearDown(postReader.dispose);
      postClient.add(
        latin1.encode(
          'POST http://example.com/submit HTTP/1.1\r\n'
          'Host: example.com\r\n'
          'Content-Length: ${postBody.length}\r\n'
          '\r\n'
          '$postBody',
        ),
      );
      await postClient.flush();
      expect(_statusLine(await postReader.readHeaders()), 'HTTP/1.1 200 OK');
      expect(await postReader.readAllText(), 'ok');
      expect(refreshCalls, 2);
      expect(bodiesReceived, [postBody]);
    });

    test('does not retry chunked POST on 407', () async {
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode(
              'HTTP/1.1 407 Proxy Authentication Required\r\n'
              'Content-Length: 0\r\n'
              '\r\n',
            ),
          );
          await socket.flush();
          await socket.close();
        } finally {
          await reader.dispose();
        }
      });

      var refreshCalls = 0;
      final proxy = ProtonLocalProxy(
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
        onAuthRequired: () async {
          refreshCalls++;
          return _makeCreds(username: 'new', password: 'pw');
        },
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);

      client.add(
        latin1.encode(
          'POST http://example.com/upload HTTP/1.1\r\n'
          'Host: example.com\r\n'
          'Transfer-Encoding: chunked\r\n'
          '\r\n'
          '5\r\nhello\r\n0\r\n\r\n',
        ),
      );
      await client.flush();

      final headers = await reader.readHeaders();
      expect(_statusLine(headers), startsWith('HTTP/1.1 407'));
      expect(refreshCalls, 0);
    });

    test('returns 400 Bad Request for malformed request line', () async {
      final proxy = ProtonLocalProxy();
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);

      client.add(latin1.encode('NOT_A_VALID_REQUEST\r\n\r\n'));
      await client.flush();

      final headers = await reader.readHeaders();
      expect(_statusLine(headers), 'HTTP/1.1 400 Bad Request');
    });

    test('returns 431 Request Header Fields Too Large when headers exceed maxHeaderBytes', () async {
      final proxy = ProtonLocalProxy(maxHeaderBytes: 128);
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);

      final bigValue = 'x' * 200;
      client.add(
        latin1.encode(
          'GET http://example.com/ HTTP/1.1\r\n'
          'Host: example.com\r\n'
          'X-Big: $bigValue\r\n'
          '\r\n',
        ),
      );
      await client.flush();

      final headers = await reader.readHeaders();
      expect(_statusLine(headers), 'HTTP/1.1 431 Request Header Fields Too Large');
    });

    test('tears down SecureSocket CONNECT tunnel when client closes even if upstream never closes', () async {
      final upstreamDone = Completer<void>();
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'),
          );
          await socket.flush();
          // Deliberately keep upstream open and never close on client EOF.
          // readAllText() completes as soon as the proxy tears down its side.
          await reader.readAllText().catchError((_) => '');
        } finally {
          await reader.dispose();
          if (!upstreamDone.isCompleted) upstreamDone.complete();
        }
      });

      final proxy = ProtonLocalProxy(
        halfCloseTimeout: const Duration(milliseconds: 100),
        upstreamConnector: (host, port) async {
          final raw = await Socket.connect(
            InternetAddress.loopbackIPv4,
            upstreamServer.port,
          );
          return _FakeSecureSocket(raw);
        },
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);

      client.add(
        latin1.encode(
          'CONNECT example.com:443 HTTP/1.1\r\n'
          'Host: example.com:443\r\n'
          '\r\n',
        ),
      );
      await client.flush();

      expect(
        _statusLine(await reader.readHeaders()),
        'HTTP/1.1 200 Connection Established',
      );
      expect(proxy.activeConnections, 1);

      // Client closes its side; tunnel must still tear down after grace timer.
      await client.close();
      await upstreamDone.future.timeout(const Duration(seconds: 2));

      // Wait briefly for proxy finally block to decrement activeConnections.
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (proxy.activeConnections != 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(proxy.activeConnections, 0);
    });

    test('caps active connections with 503 and recovers after close', () async {
      final releaseTunnels = Completer<void>();
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'),
          );
          await socket.flush();
          await releaseTunnels.future;
          await socket.close();
        } catch (_) {
          // Client may close before release.
        } finally {
          await reader.dispose();
        }
      });

      final proxy = ProtonLocalProxy(
        maxActiveConnections: 2,
        halfCloseTimeout: const Duration(milliseconds: 100),
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(() async {
        if (!releaseTunnels.isCompleted) releaseTunnels.complete();
        await proxy.stop();
      });
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      // Open 2 tunnels up to the cap.
      final client1 = await _connectProxy(proxy);
      final reader1 = _SocketHarness(client1);
      addTearDown(reader1.dispose);
      client1.add(
        latin1.encode('CONNECT a.example:443 HTTP/1.1\r\nHost: a.example:443\r\n\r\n'),
      );
      await client1.flush();
      expect(_statusLine(await reader1.readHeaders()), 'HTTP/1.1 200 Connection Established');

      final client2 = await _connectProxy(proxy);
      final reader2 = _SocketHarness(client2);
      addTearDown(reader2.dispose);
      client2.add(
        latin1.encode('CONNECT b.example:443 HTTP/1.1\r\nHost: b.example:443\r\n\r\n'),
      );
      await client2.flush();
      expect(_statusLine(await reader2.readHeaders()), 'HTTP/1.1 200 Connection Established');

      expect(proxy.activeConnections, 2);

      // Third connection must be rejected with 503.
      final client3 = await _connectProxy(proxy);
      final reader3 = _SocketHarness(client3);
      addTearDown(reader3.dispose);
      expect(_statusLine(await reader3.readHeaders()), 'HTTP/1.1 503 Service Unavailable');
      expect(proxy.activeConnections, 2);

      // Close active tunnels and confirm recovery.
      releaseTunnels.complete();
      await client1.close();
      await client2.close();

      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (proxy.activeConnections != 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(proxy.activeConnections, 0);

      final client4 = await _connectProxy(proxy);
      final reader4 = _SocketHarness(client4);
      addTearDown(reader4.dispose);
      client4.add(
        latin1.encode('CONNECT c.example:443 HTTP/1.1\r\nHost: c.example:443\r\n\r\n'),
      );
      await client4.flush();
      expect(_statusLine(await reader4.readHeaders()), 'HTTP/1.1 200 Connection Established');
    });

    test('idle CONNECT tunnel times out and tears down both sockets cleanly', () async {
      final upstreamDone = Completer<void>();
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'),
          );
          await socket.flush();
          // Keep upstream open without sending any bytes.
          await reader.readAllText().catchError((_) => '');
        } finally {
          await reader.dispose();
          if (!upstreamDone.isCompleted) upstreamDone.complete();
        }
      });

      final proxy = ProtonLocalProxy(
        idleTimeout: const Duration(milliseconds: 120),
        halfCloseTimeout: const Duration(seconds: 5),
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);

      client.add(
        latin1.encode(
          'CONNECT idle.example:443 HTTP/1.1\r\n'
          'Host: idle.example:443\r\n'
          '\r\n',
        ),
      );
      await client.flush();

      expect(
        _statusLine(await reader.readHeaders()),
        'HTTP/1.1 200 Connection Established',
      );
      expect(proxy.activeConnections, 1);

      // Neither side sends bytes; both sockets must be torn down after idleTimeout.
      await upstreamDone.future.timeout(const Duration(seconds: 2));
      await reader.readAllText().timeout(const Duration(seconds: 2));

      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (proxy.activeConnections != 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(proxy.activeConnections, 0);
    });

    test('503 burst responses remain bounded and clean up promptly', () async {
      final releaseTunnel = Completer<void>();
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'),
          );
          await socket.flush();
          await releaseTunnel.future;
          await socket.close();
        } catch (_) {
        } finally {
          await reader.dispose();
        }
      });

      final proxy = ProtonLocalProxy(
        maxActiveConnections: 1,
        halfCloseTimeout: const Duration(milliseconds: 100),
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(() async {
        if (!releaseTunnel.isCompleted) releaseTunnel.complete();
        await proxy.stop();
      });
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      // Hold the single allowed slot.
      final holder = await _connectProxy(proxy);
      final holderReader = _SocketHarness(holder);
      addTearDown(holderReader.dispose);
      holder.add(
        latin1.encode('CONNECT held.example:443 HTTP/1.1\r\nHost: held.example:443\r\n\r\n'),
      );
      await holder.flush();
      expect(
        _statusLine(await holderReader.readHeaders()),
        'HTTP/1.1 200 Connection Established',
      );
      expect(proxy.activeConnections, 1);

      // Burst of excess clients must receive 503 and close promptly without raising activeConnections.
      final sw = Stopwatch()..start();
      final statuses = await Future.wait(
        List.generate(12, (_) async {
          final client = await _connectProxy(proxy);
          final reader = _SocketHarness(client);
          try {
            final headers = await reader.readHeaders().timeout(const Duration(seconds: 2));
            await reader.readAllText().timeout(const Duration(seconds: 2));
            return _statusLine(headers);
          } finally {
            await reader.dispose();
          }
        }),
      );
      sw.stop();

      expect(statuses, everyElement('HTTP/1.1 503 Service Unavailable'));
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
      expect(proxy.activeConnections, 1);

      releaseTunnel.complete();
      await holder.close();
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (proxy.activeConnections != 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(proxy.activeConnections, 0);
    });

    test('closes idle plain-HTTP response streams after idleTimeout', () async {
      final releaseUpstream = Completer<void>();
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode(
              'HTTP/1.1 200 OK\r\n'
              'Content-Length: 100\r\n'
              '\r\n'
              'hello',
            ),
          );
          await socket.flush();
          await releaseUpstream.future;
        } catch (_) {
        } finally {
          await reader.dispose();
        }
      });

      final proxy = ProtonLocalProxy(
        idleTimeout: const Duration(milliseconds: 120),
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(() async {
        if (!releaseUpstream.isCompleted) releaseUpstream.complete();
        await proxy.stop();
      });
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);
      client.add(
        latin1.encode(
          'GET http://example.com/slow HTTP/1.1\r\n'
          'Host: example.com\r\n'
          '\r\n',
        ),
      );
      await client.flush();

      final headers = await reader.readHeaders();
      expect(_statusLine(headers), 'HTTP/1.1 200 OK');

      // Upstream stalls after sending 5 of 100 bytes; proxy must close the
      // response stream after idleTimeout.
      final body = await reader.readAllText().timeout(const Duration(seconds: 2));
      expect(body, 'hello');

      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (proxy.activeConnections != 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(proxy.activeConnections, 0);
    });

    test('logs 503 when active connection cap is reached', () async {
      final logs = <String>[];
      final releaseTunnel = Completer<void>();
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'),
          );
          await socket.flush();
          await releaseTunnel.future;
          await socket.close();
        } catch (_) {
        } finally {
          await reader.dispose();
        }
      });

      final proxy = ProtonLocalProxy(
        maxActiveConnections: 1,
        onLog: logs.add,
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(() async {
        if (!releaseTunnel.isCompleted) releaseTunnel.complete();
        await proxy.stop();
      });
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final holder = await _connectProxy(proxy);
      final holderReader = _SocketHarness(holder);
      addTearDown(holderReader.dispose);
      holder.add(
        latin1.encode('CONNECT held.example:443 HTTP/1.1\r\nHost: held.example:443\r\n\r\n'),
      );
      await holder.flush();
      expect(
        _statusLine(await holderReader.readHeaders()),
        'HTTP/1.1 200 Connection Established',
      );

      final rejected = await _connectProxy(proxy);
      final rejectedReader = _SocketHarness(rejected);
      addTearDown(rejectedReader.dispose);
      expect(
        _statusLine(await rejectedReader.readHeaders()),
        'HTTP/1.1 503 Service Unavailable',
      );
      expect(logs.any((msg) => msg.contains('503')), isTrue);
    });

    test('logs 502 and 407 upstream errors via onLog', () async {
      final logs = <String>[];
      var attempt = 0;
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          attempt++;
          if (attempt == 1) {
            socket.add(
              latin1.encode(
                'HTTP/1.1 407 Proxy Authentication Required\r\n'
                'Proxy-Authenticate: Basic realm="Proton"\r\n'
                '\r\n',
              ),
            );
            await socket.flush();
          } else {
            // Close without response headers to trigger 502.
            await socket.close();
          }
        } catch (_) {
        } finally {
          await reader.dispose();
        }
      });

      final proxy = ProtonLocalProxy(
        onLog: logs.add,
        onAuthRequired: () async => _makeCreds(username: 'u2', password: 'p2'),
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);
      client.add(
        latin1.encode('CONNECT log.example:443 HTTP/1.1\r\nHost: log.example:443\r\n\r\n'),
      );
      await client.flush();
      expect(
        _statusLine(await reader.readHeaders()),
        'HTTP/1.1 502 Bad Gateway',
      );

      expect(logs.any((msg) => msg.contains('407')), isTrue);
      expect(logs.any((msg) => msg.contains('502')), isTrue);
      expect(logs.any((msg) => msg.contains('bytesBeforeEof=0')), isTrue);
    });

    test('logs non-2xx CONNECT statusLine and redacted headers without reading body', () async {
      final logs = <String>[];
      final releaseUpstream = Completer<void>();
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(
            latin1.encode(
              'HTTP/1.1 404 Not Found\r\n'
              'Content-Type: text/plain\r\n'
              'Proxy-Authorization: secret-should-be-redacted\r\n'
              'Set-Cookie: session=super-secret\r\n'
              'Content-Length: 42\r\n'
              '\r\n',
            ),
          );
          await socket.flush();
          // Hold open without sending body to verify the proxy does not wait
          // for a diagnostic body-peek read before responding.
          await releaseUpstream.future;
          await socket.close();
        } catch (_) {
        } finally {
          await reader.dispose();
        }
      });

      final server = _makeServer(name: 'US-FREE#121', domain: 'node-us-121.protonvpn.net');
      final proxy = ProtonLocalProxy(
        onLog: logs.add,
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(() async {
        if (!releaseUpstream.isCompleted) releaseUpstream.complete();
        await proxy.stop();
      });
      await proxy.start(server: server, credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);
      client.add(
        latin1.encode('CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\n\r\n'),
      );
      await client.flush();
      expect(
        _statusLine(
          await reader.readHeaders().timeout(const Duration(milliseconds: 500)),
        ),
        'HTTP/1.1 404 Not Found',
      );
      if (!releaseUpstream.isCompleted) releaseUpstream.complete();

      final rejectLog = logs.firstWhere(
        (msg) => msg.contains('Upstream CONNECT rejected with 404'),
      );
      expect(rejectLog, contains('server=US-FREE#121'));
      expect(rejectLog, contains('upstream=${server.proxyHost}:${server.proxyPort}'));
      expect(rejectLog, contains('attempt=1'));
      expect(rejectLog, contains('statusLine="HTTP/1.1 404 Not Found"'));
      expect(rejectLog, contains('Content-Type: text/plain'));
      expect(rejectLog, contains('Proxy-Authorization: [REDACTED]'));
      expect(rejectLog, contains('Set-Cookie: [REDACTED]'));
      expect(rejectLog, isNot(contains('secret-should-be-redacted')));
      expect(rejectLog, isNot(contains('super-secret')));
      expect(rejectLog, isNot(contains('bodyLen=')));
      expect(rejectLog, isNot(contains('body=')));
    });

    test('does not log per-request Upstream CONNECT 200 on 2xx CONNECT', () async {
      final logs = <String>[];
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
          await socket.flush();
          await socket.close();
        } catch (_) {
        } finally {
          await reader.dispose();
        }
      });

      final server = _makeServer(name: 'NL-FREE#42', domain: 'node-nl-42.protonvpn.net');
      final proxy = ProtonLocalProxy(
        onLog: logs.add,
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(proxy.stop);
      await proxy.start(server: server, credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);
      client.add(
        latin1.encode('CONNECT stream.example:443 HTTP/1.1\r\nHost: stream.example:443\r\n\r\n'),
      );
      await client.flush();
      expect(
        _statusLine(await reader.readHeaders()),
        'HTTP/1.1 200 Connection Established',
      );

      expect(
        logs.any((msg) => msg.contains('Upstream CONNECT 200')),
        isFalse,
      );
    });

    test('logs partial bytesBeforeEof when upstream closes mid-headers', () async {
      final logs = <String>[];
      final partial = 'HTTP/1.1 404 Not';
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          socket.add(latin1.encode(partial));
          await socket.flush();
          await socket.close();
        } catch (_) {
        } finally {
          await reader.dispose();
        }
      });

      final proxy = ProtonLocalProxy(
        onLog: logs.add,
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(proxy.stop);
      await proxy.start(server: _makeServer(), credentials: _makeCreds());

      final client = await _connectProxy(proxy);
      final reader = _SocketHarness(client);
      addTearDown(reader.dispose);
      client.add(
        latin1.encode('CONNECT eof.example:443 HTTP/1.1\r\nHost: eof.example:443\r\n\r\n'),
      );
      await client.flush();
      expect(_statusLine(await reader.readHeaders()), 'HTTP/1.1 502 Bad Gateway');

      expect(
        logs.any(
          (msg) =>
              msg.contains('bytesBeforeEof=${partial.length}') &&
              msg.contains('snippet="$partial"'),
        ),
        isTrue,
      );
    });

    test('distinguishes connectTimeout vs headerTimeout in CONNECT logs', () async {
      final logs = <String>[];
      final upstreamServer = await _bindMockServer((socket) async {
        final reader = _SocketHarness(socket);
        try {
          await reader.readHeaders();
          // Hold open without responding to trigger headerTimeout.
          await Future<void>.delayed(const Duration(milliseconds: 250));
          await socket.close();
        } catch (_) {
        } finally {
          await reader.dispose();
        }
      });

      // 1) connectTimeout
      final connectTimeoutProxy = ProtonLocalProxy(
        connectTimeout: const Duration(milliseconds: 80),
        headerTimeout: const Duration(milliseconds: 500),
        onLog: logs.add,
        upstreamConnector: (host, port) async {
          throw TimeoutException('connect timed out');
        },
      );
      addTearDown(connectTimeoutProxy.stop);
      await connectTimeoutProxy.start(
        server: _makeServer(),
        credentials: _makeCreds(),
      );

      final client1 = await _connectProxy(connectTimeoutProxy);
      final reader1 = _SocketHarness(client1);
      addTearDown(reader1.dispose);
      client1.add(
        latin1.encode('CONNECT slow-connect.example:443 HTTP/1.1\r\nHost: slow-connect.example:443\r\n\r\n'),
      );
      await client1.flush();
      expect(_statusLine(await reader1.readHeaders()), 'HTTP/1.1 502 Bad Gateway');

      expect(
        logs.any(
          (msg) =>
              msg.contains('slow-connect.example:443') &&
              msg.contains('in connect') &&
              msg.contains('connectTimeout='),
        ),
        isTrue,
      );

      // 2) headerTimeout
      final headerTimeoutProxy = ProtonLocalProxy(
        connectTimeout: const Duration(milliseconds: 500),
        headerTimeout: const Duration(milliseconds: 80),
        onLog: logs.add,
        upstreamConnector: (host, port) =>
            Socket.connect(InternetAddress.loopbackIPv4, upstreamServer.port),
      );
      addTearDown(headerTimeoutProxy.stop);
      await headerTimeoutProxy.start(
        server: _makeServer(),
        credentials: _makeCreds(),
      );

      final client2 = await _connectProxy(headerTimeoutProxy);
      final reader2 = _SocketHarness(client2);
      addTearDown(reader2.dispose);
      client2.add(
        latin1.encode('CONNECT slow-hdr.example:443 HTTP/1.1\r\nHost: slow-hdr.example:443\r\n\r\n'),
      );
      await client2.flush();
      expect(_statusLine(await reader2.readHeaders()), 'HTTP/1.1 502 Bad Gateway');

      expect(
        logs.any(
          (msg) =>
              msg.contains('slow-hdr.example:443') &&
              msg.contains('in read-headers') &&
              msg.contains('headerTimeout='),
        ),
        isTrue,
      );
    });

    test('logs updateUpstream and stop reason transitions', () async {
      final logs = <String>[];
      final proxy = ProtonLocalProxy(onLog: logs.add);
      final serverA = _makeServer(name: 'US-FREE#1', domain: 'node-us-1.protonvpn.net');
      final serverB = _makeServer(name: 'NL-FREE#2', domain: 'node-nl-2.protonvpn.net');

      await proxy.start(server: serverA, credentials: _makeCreds());
      proxy.updateUpstream(server: serverB);
      await proxy.stop(reason: 'user-disconnect');

      expect(
        logs.any(
          (msg) =>
              msg.contains('Local proxy upstream updated:') &&
              msg.contains('US-FREE#1 (${serverA.proxyHost}:${serverA.proxyPort})') &&
              msg.contains('NL-FREE#2 (${serverB.proxyHost}:${serverB.proxyPort})'),
        ),
        isTrue,
      );
      expect(
        logs.any(
          (msg) =>
              msg.contains('Local proxy stopped:') &&
              msg.contains('NL-FREE#2') &&
              msg.contains('(reason: user-disconnect)'),
        ),
        isTrue,
      );
    });
  });
}

class _FakeSecureSocket implements SecureSocket {
  _FakeSecureSocket(this._inner);
  final Socket _inner;

  @override
  void add(List<int> data) => _inner.add(data);

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<void> close() => _inner.close();

  @override
  void destroy() => _inner.destroy();

  @override
  Future<void> get done => _inner.done;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _inner.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
