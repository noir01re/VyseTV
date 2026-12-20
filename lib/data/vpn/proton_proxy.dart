import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:vyse_tv/data/vpn/proton_models.dart';

/// Opens a TCP or TLS socket to a proxy upstream or direct target.
typedef UpstreamConnector = Future<Socket> Function(String host, int port);

/// Invoked when the upstream Proton proxy rejects requests with HTTP 407.
typedef ProxyAuthRefreshCallback = Future<ProtonProxyCredentials?> Function();

/// Rules deciding whether a destination host bypasses the Proton proxy.
class ProtonBypassRules {
  const ProtonBypassRules._();

  static const List<String> defaultBypassDomains = <String>[
    'account.proton.me',
    'vpn-api.proton.me',
    'api.protonvpn.ch',
  ];

  static const List<String> _localDomainSuffixes = <String>[
    'local',
    'lan',
    'home',
    'home.arpa',
    'localdomain',
  ];

  /// Returns `true` if [host] is an IPv4 or IPv6 literal (optionally
  /// bracketed or with a trailing dot / IPv6 zone identifier).
  static bool isIpLiteral(String host) => _parseIp(host) != null;

  /// Returns `true` when traffic to [host] should connect directly rather than
  /// through the Proton proxy.
  static bool shouldBypass(
    String host, {
    Iterable<String> extraDomains = const <String>[],
  }) {
    final normalized = _normalizeHost(host);
    if (normalized.isEmpty) return true;

    final ip = _parseNormalizedIp(normalized);
    if (ip != null) {
      return _isBypassedIp(ip);
    }

    if (normalized == 'localhost' || normalized.endsWith('.localhost')) {
      return true;
    }
    if (!normalized.contains('.')) {
      return true;
    }
    for (final suffix in _localDomainSuffixes) {
      if (normalized == suffix || normalized.endsWith('.$suffix')) {
        return true;
      }
    }

    for (final domain in defaultBypassDomains) {
      if (_matchesDomain(normalized, domain)) return true;
    }
    for (final domain in extraDomains) {
      if (_matchesDomain(normalized, domain)) return true;
    }

    return false;
  }

  static String _normalizeHost(String rawHost) {
    var host = rawHost.trim().toLowerCase();
    if (host.isEmpty) return '';

    if (host.startsWith('[') && host.endsWith(']') && host.length > 2) {
      host = host.substring(1, host.length - 1).trim();
    }

    while (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }

    return host;
  }

  static InternetAddress? _parseIp(String rawHost) {
    final normalized = _normalizeHost(rawHost);
    if (normalized.isEmpty) return null;
    return _parseNormalizedIp(normalized);
  }

  static InternetAddress? _parseNormalizedIp(String normalized) {
    var candidate = normalized;
    if (candidate.contains(':')) {
      final zoneIndex = candidate.indexOf('%');
      if (zoneIndex != -1) {
        candidate = candidate.substring(0, zoneIndex);
      }
    }
    return InternetAddress.tryParse(candidate);
  }

  static bool _isBypassedIp(InternetAddress address) {
    final bytes = address.rawAddress;
    if (bytes.length == 4) {
      return _isBypassedIpv4(bytes[0], bytes[1]);
    }
    if (bytes.length == 16) {
      // Loopback ::1
      var isLoopback = true;
      for (var i = 0; i < 15; i++) {
        if (bytes[i] != 0) {
          isLoopback = false;
          break;
        }
      }
      if (isLoopback && bytes[15] == 1) return true;

      // Link-local fe80::/10
      if (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) return true;

      // Unique local address fc00::/7
      if ((bytes[0] & 0xfe) == 0xfc) return true;

      // IPv4-mapped IPv6 ::ffff:0:0/96
      var isIpv4Mapped = true;
      for (var i = 0; i < 10; i++) {
        if (bytes[i] != 0) {
          isIpv4Mapped = false;
          break;
        }
      }
      if (isIpv4Mapped && bytes[10] == 0xff && bytes[11] == 0xff) {
        return _isBypassedIpv4(bytes[12], bytes[13]);
      }
    }
    return false;
  }

  static bool _isBypassedIpv4(int b0, int b1) {
    // Loopback 127.0.0.0/8
    if (b0 == 127) return true;
    // RFC1918 10.0.0.0/8
    if (b0 == 10) return true;
    // RFC1918 172.16.0.0/12
    if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
    // RFC1918 192.168.0.0/16
    if (b0 == 192 && b1 == 168) return true;
    // Link-local 169.254.0.0/16
    if (b0 == 169 && b1 == 254) return true;
    return false;
  }

  static bool _matchesDomain(String normalizedHost, String rawDomain) {
    var domain = _normalizeHost(rawDomain);
    if (domain.startsWith('*.')) {
      domain = domain.substring(2);
    } else if (domain.startsWith('.')) {
      domain = domain.substring(1);
    }
    if (domain.isEmpty) return false;
    return normalizedHost == domain || normalizedHost.endsWith('.$domain');
  }
}

/// Localhost HTTP/CONNECT proxy that tunnels traffic through a Proton VPN
/// HTTPS proxy upstream with automatic bypass rules and single-flight 407
/// credential refresh.
class ProtonLocalProxy {
  ProtonLocalProxy({
    UpstreamConnector? upstreamConnector,
    UpstreamConnector? directConnector,
    Duration connectTimeout = const Duration(seconds: 15),
    Duration headerTimeout = const Duration(seconds: 15),
    Duration halfCloseTimeout = const Duration(seconds: 3),
    Duration idleTimeout = const Duration(seconds: 30),
    int maxHeaderBytes = 65536,
    int maxActiveConnections = 256,
    List<String> extraBypassDomains = const <String>[],
    ProxyAuthRefreshCallback? onAuthRequired,
    void Function(String message)? onLog,
  })  : _upstreamConnector = upstreamConnector ??
            ((host, port) =>
                SecureSocket.connect(host, port, timeout: connectTimeout)),
        _directConnector = directConnector ??
            ((host, port) => Socket.connect(host, port, timeout: connectTimeout)),
        _connectTimeout = connectTimeout,
        _headerTimeout = headerTimeout,
        _halfCloseTimeout = halfCloseTimeout,
        _idleTimeout = idleTimeout,
        _maxHeaderBytes = maxHeaderBytes,
        _maxActiveConnections = maxActiveConnections,
        _extraBypassDomains = List<String>.unmodifiable(extraBypassDomains),
        _onAuthRequired = onAuthRequired,
        _onLog = onLog;

  final UpstreamConnector _upstreamConnector;
  final UpstreamConnector _directConnector;
  final Duration _connectTimeout;
  final Duration _headerTimeout;
  final Duration _halfCloseTimeout;
  final Duration _idleTimeout;
  final int _maxHeaderBytes;
  final int _maxActiveConnections;
  final List<String> _extraBypassDomains;
  final void Function(String message)? _onLog;

  ProxyAuthRefreshCallback? _onAuthRequired;
  ServerSocket? _serverSocket;
  StreamSubscription<Socket>? _serverSubscription;
  int? _port;
  ProtonLogicalServer? _server;
  ProtonProxyCredentials? _credentials;
  Future<ProtonProxyCredentials?>? _refreshInFlight;
  Future<String>? _startInFlight;
  int _lifecycleEpoch = 0;

  final Set<Socket> _activeSockets = <Socket>{};
  final Set<Socket> _activeClientSockets = <Socket>{};

  bool get isRunning => _serverSocket != null && _port != null;

  int? get port => _port;

  String? get endpoint => isRunning ? 'http://127.0.0.1:$_port' : null;

  String? get hostPort => isRunning ? '127.0.0.1:$_port' : null;

  int get activeConnections => _activeClientSockets.length;

  ProtonLogicalServer? get activeServer => _server;

  ProtonProxyCredentials? get activeCredentials => _credentials;

  set onAuthRequired(ProxyAuthRefreshCallback? callback) {
    _onAuthRequired = callback;
  }

  /// Starts the loopback listener, or updates upstream configuration in place
  /// when already running. Returns the local proxy URL.
  Future<String> start({
    required ProtonLogicalServer server,
    required ProtonProxyCredentials credentials,
  }) async {
    _server = server;
    _credentials = credentials;

    if (isRunning) {
      return endpoint!;
    }

    final inFlight = _startInFlight;
    if (inFlight != null) {
      return inFlight;
    }

    final startEpoch = _lifecycleEpoch;
    late final Future<String> future;
    future = () async {
      try {
        final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        if (_lifecycleEpoch != startEpoch) {
          try {
            await socket.close();
          } catch (_) {}
          throw StateError('ProtonLocalProxy stopped while starting');
        }

        _serverSocket = socket;
        _port = socket.port;
        _serverSubscription = socket.listen(
          (client) {
            unawaited(_handleClient(client));
          },
          onError: (Object error) {
            _log('Local proxy server error: $error');
          },
        );

        final active = _server ?? server;
        _log(
          'Local proxy started on http://127.0.0.1:$_port '
          '(upstream ${active.name} ${active.exitCountry})',
        );
        return endpoint!;
      } finally {
        if (identical(_startInFlight, future)) {
          _startInFlight = null;
        }
      }
    }();

    _startInFlight = future;
    return future;
  }

  /// Hot-swaps the active upstream server and/or credentials for subsequent
  /// connections without restarting the loopback listener.
  void updateUpstream({
    ProtonLogicalServer? server,
    ProtonProxyCredentials? credentials,
  }) {
    final prevServer = _server;
    if (server != null) _server = server;
    if (credentials != null) _credentials = credentials;

    if (server != null) {
      final prevLabel = prevServer == null
          ? 'none'
          : '${prevServer.name} (${prevServer.proxyHost}:${prevServer.proxyPort})';
      final nextLabel = '${server.name} (${server.proxyHost}:${server.proxyPort})';
      _log(
        'Local proxy upstream updated: $prevLabel -> $nextLabel'
        '${credentials != null ? ' (credentials refreshed)' : ''}',
      );
    } else if (credentials != null) {
      final currentLabel = prevServer == null
          ? 'none'
          : '${prevServer.name} (${prevServer.proxyHost}:${prevServer.proxyPort})';
      _log('Local proxy credentials updated (upstream $currentLabel)');
    }
  }

  /// Closes the listener and destroys all active client and upstream sockets.
  /// Safe to call multiple times.
  Future<void> stop({String? reason}) async {
    final wasRunning = isRunning;
    final stoppedPort = _port;
    final activeCount = _activeClientSockets.length;
    final activeServer = _server;

    _lifecycleEpoch++;
    _startInFlight = null;

    final serverSub = _serverSubscription;
    final serverSocket = _serverSocket;
    _serverSubscription = null;
    _serverSocket = null;
    _port = null;

    final sockets = _activeSockets.toList(growable: false);
    _activeSockets.clear();
    _activeClientSockets.clear();

    for (final socket in sockets) {
      _safeDestroy(socket);
    }

    await serverSub?.cancel();
    if (serverSocket != null) {
      try {
        await serverSocket.close();
      } catch (_) {}
    }

    if (wasRunning || (reason != null && reason.isNotEmpty)) {
      final suffix =
          reason != null && reason.isNotEmpty ? ' (reason: $reason)' : '';
      final target = wasRunning
          ? 'port=$stoppedPort active=$activeCount '
            'upstream=${activeServer != null ? '${activeServer.name} (${activeServer.proxyHost}:${activeServer.proxyPort})' : 'none'}'
          : 'not running';
      _log('Local proxy stopped: $target$suffix');
    }
  }

  Future<void> _handleClient(Socket client) async {
    _suppressSocketDoneError(client);
    if (_activeClientSockets.length >= _maxActiveConnections) {
      _log(
        'Rejecting client with 503: active connection cap reached '
        '(${_activeClientSockets.length}/$_maxActiveConnections)',
      );
      await _sendError(client, 503, 'Service Unavailable');
      _safeDestroy(client);
      return;
    }

    final connEpoch = _lifecycleEpoch;
    _activeSockets.add(client);
    _activeClientSockets.add(client);
    final clientReader = _BufferedSocketReader(client);

    try {
      final headerBytes = await clientReader.readHeaders(
        _maxHeaderBytes,
        headerTimeout: _headerTimeout,
      );
      if (headerBytes == null) {
        return;
      }

      final request = _parseHttpRequest(headerBytes);
      if (request == null) {
        await _sendError(client, 400, 'Bad Request');
        return;
      }

      if (request.method == 'CONNECT') {
        await _handleConnect(client, clientReader, request, connEpoch);
      } else {
        await _handlePlainHttp(client, clientReader, request, connEpoch);
      }
    } on _HeaderTooLargeException {
      await _sendError(client, 431, 'Request Header Fields Too Large');
    } catch (error) {
      _log('Client handler error: $error');
    } finally {
      clientReader.dispose();
      _activeClientSockets.remove(client);
      _activeSockets.remove(client);
      _safeDestroy(client);
    }
  }

  Future<void> _handleConnect(
    Socket client,
    _BufferedSocketReader clientReader,
    _ParsedRequest request,
    int connEpoch,
  ) async {
    final authority = _parseConnectTarget(request.target);
    if (authority == null) {
      await _sendError(client, 400, 'Bad Request');
      return;
    }

    if (ProtonBypassRules.shouldBypass(
      authority.host,
      extraDomains: _extraBypassDomains,
    )) {
      Socket? direct;
      _BufferedSocketReader? directReader;
      var headersSent = false;
      try {
        final socket = await _directConnector(authority.host, authority.port);
        _suppressSocketDoneError(socket);
        if (_lifecycleEpoch != connEpoch || !isRunning) {
          _safeDestroy(socket);
          return;
        }
        direct = socket;
        _activeSockets.add(direct);
        directReader = _BufferedSocketReader(direct);

        headersSent = true;
        client.add(
          latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'),
        );
        await client.flush();

        await _pipeBidirectional(clientReader, directReader);
      } catch (error) {
        _log('Direct CONNECT failed for ${authority.formatted}: $error');
        if (!headersSent) {
          await _sendError(client, 502, 'Bad Gateway');
        }
      } finally {
        directReader?.dispose();
        if (direct != null) {
          _activeSockets.remove(direct);
          _safeDestroy(direct);
        }
      }
      return;
    }

    for (var attempt = 0; attempt < 2; attempt++) {
      final server = _server;
      final creds = _credentials;
      if (server == null || creds == null) {
        _log(
          'CONNECT rejected with 503 for ${authority.formatted}: '
          'proxy not configured',
        );
        await _sendError(client, 503, 'Service Unavailable');
        return;
      }

      Socket? upstream;
      _BufferedSocketReader? upstreamReader;
      var keepUpstreamForLoop = false;
      var headersSent = false;
      var phase = 'connect';

      try {
        final socket =
            await _upstreamConnector(server.proxyHost, server.proxyPort);
        _suppressSocketDoneError(socket);
        if (_lifecycleEpoch != connEpoch || !isRunning) {
          _safeDestroy(socket);
          return;
        }
        upstream = socket;
        _activeSockets.add(upstream);
        upstreamReader = _BufferedSocketReader(upstream);

        phase = 'send-connect';
        final connectRequest = StringBuffer()
          ..write('CONNECT ${authority.formatted} HTTP/1.1\r\n')
          ..write('Host: ${authority.formatted}\r\n')
          ..write('Proxy-Authorization: ${creds.basicAuthHeader}\r\n')
          ..write('Proxy-Connection: keep-alive\r\n')
          ..write('\r\n');
        upstream.add(latin1.encode(connectRequest.toString()));
        await upstream.flush();

        phase = 'read-headers';
        final respHeaderBytes = await upstreamReader.readHeaders(
          _maxHeaderBytes,
          headerTimeout: _headerTimeout,
        );
        if (respHeaderBytes == null) {
          final eofBytes = upstreamReader.takeBufferedBytes();
          _log(
            'Upstream CONNECT returned empty/incomplete headers (502) '
            'for ${authority.formatted} '
            '(server=${server.name} upstream=${server.proxyHost}:${server.proxyPort} '
            'bytesBeforeEof=${eofBytes.length}${_formatEofSnippetSuffix(eofBytes)})',
          );
          await _sendError(client, 502, 'Bad Gateway');
          return;
        }

        final response = _parseHttpResponse(respHeaderBytes);
        if (response == null) {
          _log(
            'Upstream CONNECT returned malformed headers (502) '
            'for ${authority.formatted} '
            '(server=${server.name} upstream=${server.proxyHost}:${server.proxyPort})',
          );
          await _sendError(client, 502, 'Bad Gateway');
          return;
        }

        if (response.statusCode == 407 &&
            attempt == 0 &&
            _onAuthRequired != null) {
          upstreamReader.dispose();
          upstreamReader = null;
          _activeSockets.remove(upstream);
          _safeDestroy(upstream);
          upstream = null;

          final refreshed = await _refreshCredentials(creds);
          if (_lifecycleEpoch != connEpoch || !isRunning) {
            return;
          }
          if (refreshed != null) {
            _log(
              'Upstream CONNECT got 407 for ${authority.formatted}; '
              'retrying with refreshed credentials',
            );
            keepUpstreamForLoop = true;
            continue;
          }

          _log(
            'Upstream CONNECT got 407 for ${authority.formatted}; '
            'credential refresh failed',
          );
          headersSent = true;
          await _sendRawResponseHeaders(
            client,
            response,
            forceClose: true,
            stripBodyHeaders: true,
          );
          return;
        }

        if (response.statusCode >= 200 && response.statusCode < 300) {
          _log(
            'Upstream CONNECT ${response.statusCode} for ${authority.formatted} '
            '(server=${server.name} upstream=${server.proxyHost}:${server.proxyPort})',
          );
          headersSent = true;
          client.add(
            latin1.encode('HTTP/1.1 200 Connection Established\r\n\r\n'),
          );
          await client.flush();

          await _pipeBidirectional(clientReader, upstreamReader);
          return;
        }

        final declaredLength = _parseContentLength(response.headers);
        final bodyBytes = await upstreamReader.readBodySnippet(
          maxBytes: declaredLength == null
              ? _diagBodyMaxBytes
              : (declaredLength < _diagBodyMaxBytes
                  ? declaredLength
                  : _diagBodyMaxBytes),
          timeout: _diagBodyTimeout,
        );
        _log(
          'Upstream CONNECT rejected with ${response.statusCode} '
          'for ${authority.formatted} '
          '(server=${server.name} upstream=${server.proxyHost}:${server.proxyPort} '
          'attempt=${attempt + 1} statusLine="${response.statusLine}" '
          'headers=${_formatHeadersForLog(response.headers)} '
          '${_formatBodySnippet(bodyBytes)})',
        );
        headersSent = true;
        await _sendRawResponseHeaders(
          client,
          response,
          forceClose: true,
          stripBodyHeaders: true,
        );
        return;
      } on _HeaderTooLargeException {
        _log(
          'Upstream CONNECT response headers too large (502) '
          'for ${authority.formatted} '
          '(server=${server.name} upstream=${server.proxyHost}:${server.proxyPort})',
        );
        if (!headersSent) {
          await _sendError(client, 502, 'Bad Gateway');
        }
        return;
      } catch (error) {
        if (error is TimeoutException) {
          final timeoutLabel = phase == 'read-headers'
              ? 'headerTimeout=$_headerTimeout'
              : 'connectTimeout=$_connectTimeout';
          _log(
            'Upstream CONNECT timed out in $phase ($timeoutLabel) '
            'for ${authority.formatted} '
            '(server=${server.name} upstream=${server.proxyHost}:${server.proxyPort}): '
            '$error',
          );
        } else {
          _log(
            'Upstream CONNECT failed in $phase for ${authority.formatted} '
            '(server=${server.name} upstream=${server.proxyHost}:${server.proxyPort}): '
            '$error',
          );
        }
        if (!headersSent) {
          await _sendError(client, 502, 'Bad Gateway');
        }
        return;
      } finally {
        if (!keepUpstreamForLoop) {
          upstreamReader?.dispose();
          if (upstream != null) {
            _activeSockets.remove(upstream);
            _safeDestroy(upstream);
          }
        }
      }
    }
  }

  Future<void> _handlePlainHttp(
    Socket client,
    _BufferedSocketReader clientReader,
    _ParsedRequest request,
    int connEpoch,
  ) async {
    final targetInfo = _resolvePlainHttpTarget(request);
    if (targetInfo == null) {
      await _sendError(client, 400, 'Bad Request');
      return;
    }

    final initialBody = clientReader.takeBufferedBytes();
    final canRetry407 = _isRetryableRequest(request, initialBody.length);

    if (ProtonBypassRules.shouldBypass(
      targetInfo.host,
      extraDomains: _extraBypassDomains,
    )) {
      Socket? direct;
      _BufferedSocketReader? directReader;
      var headersSent = false;
      try {
        final socket =
            await _directConnector(targetInfo.host, targetInfo.port);
        _suppressSocketDoneError(socket);
        if (_lifecycleEpoch != connEpoch || !isRunning) {
          _safeDestroy(socket);
          return;
        }
        direct = socket;
        _activeSockets.add(direct);
        directReader = _BufferedSocketReader(direct);

        final headerText = _buildPlainHttpHeader(
          request: request,
          requestTarget: targetInfo.originForm,
          proxyAuthHeader: null,
          fallbackHostHeader: targetInfo.hostHeaderValue,
        );
        direct.add(latin1.encode(headerText));
        if (initialBody.isNotEmpty) {
          direct.add(initialBody);
        }
        await direct.flush();

        // Start forwarding any remaining request body immediately so servers
        // waiting on a streaming POST/PUT body do not deadlock before headers.
        final clientToDirect = _forwardAndHalfClose(clientReader, direct);
        final respHeaderBytes = await directReader.readHeaders(
          _maxHeaderBytes,
          headerTimeout: _headerTimeout,
        );
        if (respHeaderBytes == null) {
          _log(
            'Direct HTTP returned empty/incomplete headers (502) '
            'for ${targetInfo.host}:${targetInfo.port}',
          );
          await _sendError(client, 502, 'Bad Gateway');
          return;
        }
        final response = _parseHttpResponse(respHeaderBytes);
        if (response == null) {
          _log(
            'Direct HTTP returned malformed headers (502) '
            'for ${targetInfo.host}:${targetInfo.port}',
          );
          await _sendError(client, 502, 'Bad Gateway');
          return;
        }

        headersSent = true;
        await _sendRawResponseHeaders(client, response, forceClose: true);
        await _pipeRemoteToClient(directReader, client);
        unawaited(clientToDirect);
      } on _HeaderTooLargeException {
        _log(
          'Direct HTTP response headers too large (502) '
          'for ${targetInfo.host}:${targetInfo.port}',
        );
        if (!headersSent) {
          await _sendError(client, 502, 'Bad Gateway');
        }
      } catch (error) {
        _log('Direct HTTP failed for ${targetInfo.host}:${targetInfo.port}: $error');
        if (!headersSent) {
          await _sendError(client, 502, 'Bad Gateway');
        }
      } finally {
        directReader?.dispose();
        if (direct != null) {
          _activeSockets.remove(direct);
          _safeDestroy(direct);
        }
      }
      return;
    }

    for (var attempt = 0; attempt < 2; attempt++) {
      final server = _server;
      final creds = _credentials;
      if (server == null || creds == null) {
        _log(
          'HTTP rejected with 503 for ${targetInfo.absoluteForm}: '
          'proxy not configured',
        );
        await _sendError(client, 503, 'Service Unavailable');
        return;
      }

      Socket? upstream;
      _BufferedSocketReader? upstreamReader;
      var keepUpstreamForLoop = false;
      var headersSent = false;
      final waitForAuthBeforeStreaming =
          attempt == 0 && _onAuthRequired != null && canRetry407;

      try {
        final socket =
            await _upstreamConnector(server.proxyHost, server.proxyPort);
        _suppressSocketDoneError(socket);
        if (_lifecycleEpoch != connEpoch || !isRunning) {
          _safeDestroy(socket);
          return;
        }
        upstream = socket;
        _activeSockets.add(upstream);
        upstreamReader = _BufferedSocketReader(upstream);

        final headerText = _buildPlainHttpHeader(
          request: request,
          requestTarget: targetInfo.absoluteForm,
          proxyAuthHeader: creds.basicAuthHeader,
          fallbackHostHeader: targetInfo.hostHeaderValue,
        );
        upstream.add(latin1.encode(headerText));
        if (initialBody.isNotEmpty) {
          upstream.add(initialBody);
        }
        await upstream.flush();

        Future<void>? clientToUpstream;
        if (!waitForAuthBeforeStreaming) {
          clientToUpstream = _forwardAndHalfClose(clientReader, upstream);
        }

        final respHeaderBytes = await upstreamReader.readHeaders(
          _maxHeaderBytes,
          headerTimeout: _headerTimeout,
        );
        if (respHeaderBytes == null) {
          final eofBytes = upstreamReader.takeBufferedBytes();
          _log(
            'Upstream HTTP returned empty/incomplete headers (502) '
            'for ${targetInfo.absoluteForm} '
            '(server=${server.name} upstream=${server.proxyHost}:${server.proxyPort} '
            'bytesBeforeEof=${eofBytes.length}${_formatEofSnippetSuffix(eofBytes)})',
          );
          await _sendError(client, 502, 'Bad Gateway');
          return;
        }

        final response = _parseHttpResponse(respHeaderBytes);
        if (response == null) {
          _log(
            'Upstream HTTP returned malformed headers (502) '
            'for ${targetInfo.absoluteForm}',
          );
          await _sendError(client, 502, 'Bad Gateway');
          return;
        }

        if (response.statusCode == 407 && waitForAuthBeforeStreaming) {
          upstreamReader.dispose();
          upstreamReader = null;
          _activeSockets.remove(upstream);
          _safeDestroy(upstream);
          upstream = null;

          final refreshed = await _refreshCredentials(creds);
          if (_lifecycleEpoch != connEpoch || !isRunning) {
            return;
          }
          if (refreshed != null) {
            _log(
              'Upstream HTTP got 407 for ${targetInfo.absoluteForm}; '
              'retrying with refreshed credentials',
            );
            keepUpstreamForLoop = true;
            continue;
          }

          _log(
            'Upstream HTTP got 407 for ${targetInfo.absoluteForm}; '
            'credential refresh failed',
          );
          headersSent = true;
          await _sendRawResponseHeaders(
            client,
            response,
            forceClose: true,
            stripBodyHeaders: true,
          );
          return;
        }

        if (response.statusCode == 407) {
          _log(
            'Upstream HTTP got 407 for ${targetInfo.absoluteForm} '
            '(attempt ${attempt + 1})',
          );
        }

        clientToUpstream ??= _forwardAndHalfClose(clientReader, upstream);
        headersSent = true;
        await _sendRawResponseHeaders(client, response, forceClose: true);
        await _pipeRemoteToClient(upstreamReader, client);
        unawaited(clientToUpstream);
        return;
      } on _HeaderTooLargeException {
        _log(
          'Upstream HTTP response headers too large (502) '
          'for ${targetInfo.absoluteForm}',
        );
        if (!headersSent) {
          await _sendError(client, 502, 'Bad Gateway');
        }
        return;
      } catch (error) {
        _log('Upstream HTTP failed for ${targetInfo.absoluteForm}: $error');
        if (!headersSent) {
          await _sendError(client, 502, 'Bad Gateway');
        }
        return;
      } finally {
        if (!keepUpstreamForLoop) {
          upstreamReader?.dispose();
          if (upstream != null) {
            _activeSockets.remove(upstream);
            _safeDestroy(upstream);
          }
        }
      }
    }
  }

  Future<ProtonProxyCredentials?> _refreshCredentials(
    ProtonProxyCredentials failedCreds,
  ) {
    final current = _credentials;
    if (current != null &&
        current.basicAuthHeader != failedCreds.basicAuthHeader) {
      return Future<ProtonProxyCredentials?>.value(current);
    }

    final existing = _refreshInFlight;
    if (existing != null) return existing;

    final callback = _onAuthRequired;
    if (callback == null) {
      return Future<ProtonProxyCredentials?>.value(null);
    }

    final future = () async {
      try {
        final refreshed = await callback();
        if (refreshed != null) {
          _credentials = refreshed;
        }
        return refreshed;
      } catch (error) {
        _log('Proxy credential refresh failed: $error');
        return null;
      } finally {
        _refreshInFlight = null;
      }
    }();

    _refreshInFlight = future;
    return future;
  }

  Future<void> _pipeBidirectional(
    _BufferedSocketReader clientReader,
    _BufferedSocketReader remoteReader,
  ) async {
    final done = Completer<void>();
    Timer? halfCloseTimer;
    Timer? idleTimer;

    void finish() {
      halfCloseTimer?.cancel();
      halfCloseTimer = null;
      idleTimer?.cancel();
      idleTimer = null;
      if (!done.isCompleted) done.complete();
    }

    void resetIdleTimer() {
      if (done.isCompleted) return;
      idleTimer?.cancel();
      idleTimer = Timer(_idleTimeout, () {
        _safeDestroy(clientReader.socket);
        _safeDestroy(remoteReader.socket);
        finish();
      });
    }

    void scheduleTeardown() {
      halfCloseTimer ??= Timer(_halfCloseTimeout, () {
        _safeDestroy(clientReader.socket);
        _safeDestroy(remoteReader.socket);
        finish();
      });
    }

    var clientDone = false;
    var remoteDone = false;

    resetIdleTimer();

    Future<void> forward(
      _BufferedSocketReader source,
      Socket destination, {
      required bool isRemoteToClient,
    }) async {
      try {
        await source.pipeTo(destination, onData: resetIdleTimer);
        await _safeFlush(destination);
        if (isRemoteToClient) {
          remoteDone = true;
        } else {
          clientDone = true;
        }
        if (clientDone && remoteDone) {
          await _safeClose(destination);
          finish();
        } else {
          scheduleTeardown();
        }
      } catch (_) {
        finish();
      }
    }

    unawaited(
      forward(clientReader, remoteReader.socket, isRemoteToClient: false),
    );
    unawaited(
      forward(remoteReader, clientReader.socket, isRemoteToClient: true),
    );

    try {
      await done.future;
    } finally {
      halfCloseTimer?.cancel();
      idleTimer?.cancel();
      _safeDestroy(clientReader.socket);
      _safeDestroy(remoteReader.socket);
    }
  }

  Future<void> _forwardAndHalfClose(
    _BufferedSocketReader source,
    Socket destination,
  ) async {
    try {
      await source.pipeTo(destination);
      await _safeFlush(destination);
    } catch (_) {}
  }

  Future<void> _pipeRemoteToClient(
    _BufferedSocketReader remoteReader,
    Socket client,
  ) async {
    Timer? idleTimer;
    var finished = false;

    void resetIdleTimer() {
      if (finished) return;
      idleTimer?.cancel();
      idleTimer = Timer(_idleTimeout, () {
        _safeDestroy(remoteReader.socket);
        _safeDestroy(client);
      });
    }

    resetIdleTimer();
    try {
      await remoteReader.pipeTo(client, onData: resetIdleTimer);
      await _safeFlush(client);
      await _safeClose(client);
    } catch (_) {
    } finally {
      finished = true;
      idleTimer?.cancel();
    }
  }

  Future<void> _sendRawResponseHeaders(
    Socket socket,
    _ParsedResponse response, {
    required bool forceClose,
    bool stripBodyHeaders = false,
  }) async {
    final buffer = StringBuffer()..write('${response.statusLine}\r\n');
    var wroteConnection = false;
    for (final header in response.headers) {
      final lower = header.name.toLowerCase();
      if (forceClose && lower == 'proxy-connection') {
        continue;
      }
      if (stripBodyHeaders &&
          (lower == 'content-length' || lower == 'transfer-encoding')) {
        continue;
      }
      if (forceClose && lower == 'connection') {
        if (!wroteConnection) {
          buffer.write('Connection: close\r\n');
          wroteConnection = true;
        }
        continue;
      }
      buffer.write('${header.rawLine}\r\n');
    }
    if (stripBodyHeaders) {
      buffer.write('Content-Length: 0\r\n');
    }
    if (forceClose && !wroteConnection) {
      buffer.write('Connection: close\r\n');
    }
    buffer.write('\r\n');

    try {
      socket.add(latin1.encode(buffer.toString()));
      await socket.flush();
    } catch (_) {}
  }

  Future<void> _sendError(Socket socket, int statusCode, String reason) async {
    try {
      socket.add(
        latin1.encode(
          'HTTP/1.1 $statusCode $reason\r\n'
          'Content-Length: 0\r\n'
          'Connection: close\r\n'
          '\r\n',
        ),
      );
      await socket.flush().timeout(const Duration(seconds: 1));
    } catch (_) {}
  }

  Future<void> _safeFlush(Socket socket) async {
    try {
      await socket.flush();
    } catch (_) {}
  }

  Future<void> _safeClose(Socket socket) async {
    try {
      await socket.close();
    } catch (_) {}
  }

  void _suppressSocketDoneError(Socket socket) {
    unawaited(socket.done.catchError((Object _) {}));
  }

  void _safeDestroy(Socket socket) {
    try {
      socket.destroy();
    } catch (_) {}
  }

  void _log(String message) {
    _onLog?.call(message);
  }
}

class _HeaderTooLargeException implements Exception {
  const _HeaderTooLargeException();
}

const int _diagBodyMaxBytes = 512;
const Duration _diagBodyTimeout = Duration(milliseconds: 1500);
const int _eofSnippetMaxBytes = 128;

const Set<String> _redactedHeaderNames = <String>{
  'authorization',
  'proxy-authorization',
  'cookie',
  'set-cookie',
  'x-pm-uid',
};

int? _parseContentLength(List<_HeaderEntry> headers) {
  for (final header in headers) {
    if (header.name.toLowerCase() == 'content-length') {
      final parsed = int.tryParse(header.value.trim());
      if (parsed != null && parsed >= 0) return parsed;
    }
  }
  return null;
}

String _formatHeadersForLog(List<_HeaderEntry> headers) {
  if (headers.isEmpty) return '{}';
  final parts = <String>[];
  for (final header in headers) {
    final lower = header.name.toLowerCase();
    final value =
        _redactedHeaderNames.contains(lower) ? '[REDACTED]' : header.value;
    parts.add('${header.name}: $value');
  }
  return '{${parts.join(', ')}}';
}

String _escapeForLog(Uint8List bytes) {
  if (bytes.isEmpty) return '';
  final decoded = utf8.decode(bytes, allowMalformed: true);
  return decoded
      .replaceAll('\r', r'\r')
      .replaceAll('\n', r'\n');
}

String _formatBodySnippet(Uint8List bytes) {
  if (bytes.isEmpty) return 'body=<empty>';
  return 'bodyLen=${bytes.length} body="${_escapeForLog(bytes)}"';
}

String _formatEofSnippetSuffix(Uint8List bytes) {
  if (bytes.isEmpty) return '';
  final capped = bytes.length > _eofSnippetMaxBytes
      ? Uint8List.sublistView(bytes, 0, _eofSnippetMaxBytes)
      : bytes;
  return ' snippet="${_escapeForLog(capped)}"';
}

class _HeaderEntry {
  const _HeaderEntry({
    required this.name,
    required this.value,
    required this.rawLine,
  });

  final String name;
  final String value;
  final String rawLine;
}

class _ParsedRequest {
  const _ParsedRequest({
    required this.method,
    required this.target,
    required this.version,
    required this.headers,
  });

  final String method;
  final String target;
  final String version;
  final List<_HeaderEntry> headers;

  String? firstHeader(String lowerName) {
    for (final header in headers) {
      if (header.name.toLowerCase() == lowerName) {
        return header.value;
      }
    }
    return null;
  }
}

class _ParsedResponse {
  const _ParsedResponse({
    required this.statusLine,
    required this.statusCode,
    required this.headers,
  });

  final String statusLine;
  final int statusCode;
  final List<_HeaderEntry> headers;
}

class _Authority {
  const _Authority({
    required this.host,
    required this.port,
  });

  final String host;
  final int port;

  String get formatted => host.contains(':') ? '[$host]:$port' : '$host:$port';
}

class _PlainHttpTarget {
  const _PlainHttpTarget({
    required this.host,
    required this.port,
    required this.originForm,
    required this.absoluteForm,
    required this.hostHeaderValue,
  });

  final String host;
  final int port;
  final String originForm;
  final String absoluteForm;
  final String hostHeaderValue;
}

_ParsedRequest? _parseHttpRequest(Uint8List headerBytes) {
  final text = latin1.decode(headerBytes);
  final lines = text.split('\r\n');
  if (lines.isEmpty) return null;

  final requestLine = lines.first;
  final parts = requestLine.split(' ');
  if (parts.length != 3) return null;

  final method = parts[0].trim();
  final target = parts[1].trim();
  final version = parts[2].trim();
  if (method.isEmpty || target.isEmpty || !version.startsWith('HTTP/1.')) {
    return null;
  }

  final headers = _parseHeaders(lines, startIndex: 1);
  if (headers == null) return null;

  return _ParsedRequest(
    method: method,
    target: target,
    version: version,
    headers: headers,
  );
}

final RegExp _statusLinePattern = RegExp(r'^HTTP/\d+\.\d+\s+(\d{3})(?:\s|$)');

_ParsedResponse? _parseHttpResponse(Uint8List headerBytes) {
  final text = latin1.decode(headerBytes);
  final lines = text.split('\r\n');
  if (lines.isEmpty) return null;

  final statusLine = lines.first;
  final match = _statusLinePattern.firstMatch(statusLine);
  if (match == null) return null;

  final statusCode = int.tryParse(match.group(1)!);
  if (statusCode == null) return null;

  final headers = _parseHeaders(lines, startIndex: 1);
  if (headers == null) return null;

  return _ParsedResponse(
    statusLine: statusLine,
    statusCode: statusCode,
    headers: headers,
  );
}

List<_HeaderEntry>? _parseHeaders(List<String> lines, {required int startIndex}) {
  final headers = <_HeaderEntry>[];
  for (var i = startIndex; i < lines.length; i++) {
    final line = lines[i];
    if (line.isEmpty) break;
    final colon = line.indexOf(':');
    if (colon <= 0) return null;
    final name = line.substring(0, colon).trim();
    final value = line.substring(colon + 1).trim();
    if (name.isEmpty) return null;
    headers.add(_HeaderEntry(name: name, value: value, rawLine: line));
  }
  return headers;
}

_Authority? _parseConnectTarget(String rawTarget) =>
    _parseAuthority(rawTarget, defaultPort: 443);

_Authority? _parseAuthority(String raw, {required int defaultPort}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;

  String host;
  int port = defaultPort;

  if (trimmed.startsWith('[')) {
    final closeBracket = trimmed.indexOf(']');
    if (closeBracket <= 1) return null;
    host = trimmed.substring(1, closeBracket);
    final remainder = trimmed.substring(closeBracket + 1);
    if (remainder.isNotEmpty) {
      if (!remainder.startsWith(':')) return null;
      final parsedPort = _parsePort(remainder.substring(1));
      if (parsedPort == null) return null;
      port = parsedPort;
    }
  } else {
    final firstColon = trimmed.indexOf(':');
    final lastColon = trimmed.lastIndexOf(':');
    if (firstColon == -1) {
      host = trimmed;
    } else if (firstColon == lastColon) {
      host = trimmed.substring(0, firstColon);
      final parsedPort = _parsePort(trimmed.substring(firstColon + 1));
      if (parsedPort == null) return null;
      port = parsedPort;
    } else {
      // Unbracketed IPv6 literal without port.
      host = trimmed;
    }
  }

  host = host.trim();
  if (host.isEmpty) return null;
  return _Authority(host: host, port: port);
}

int? _parsePort(String rawPort) {
  final parsed = int.tryParse(rawPort);
  if (parsed == null || parsed < 1 || parsed > 65535) return null;
  return parsed;
}

_PlainHttpTarget? _resolvePlainHttpTarget(_ParsedRequest request) {
  final target = request.target;
  final uri = Uri.tryParse(target);

  if (uri != null && uri.hasScheme) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    final host = uri.host;
    if (host.isEmpty) return null;
    final defaultPort = scheme == 'https' ? 443 : 80;
    final port = uri.hasPort ? uri.port : defaultPort;
    if (port < 1 || port > 65535) return null;

    final path = uri.path.isEmpty ? '/' : uri.path;
    final originForm = uri.hasQuery ? '$path?${uri.query}' : path;
    final authority = _formatAuthority(host, port, defaultPort: defaultPort);
    final absoluteForm = '$scheme://$authority$originForm';
    return _PlainHttpTarget(
      host: host,
      port: port,
      originForm: originForm,
      absoluteForm: absoluteForm,
      hostHeaderValue: authority,
    );
  }

  if (!target.startsWith('/')) return null;

  final hostHeader = request.firstHeader('host');
  if (hostHeader == null || hostHeader.isEmpty) return null;
  final parsed = _parseAuthority(hostHeader, defaultPort: 80);
  if (parsed == null) return null;

  final authority = _formatAuthority(parsed.host, parsed.port, defaultPort: 80);
  return _PlainHttpTarget(
    host: parsed.host,
    port: parsed.port,
    originForm: target,
    absoluteForm: 'http://$authority$target',
    hostHeaderValue: authority,
  );
}

String _formatAuthority(
  String host,
  int port, {
  required int defaultPort,
}) {
  var bareHost = host.trim();
  if (bareHost.startsWith('[') &&
      bareHost.endsWith(']') &&
      bareHost.length > 2) {
    bareHost = bareHost.substring(1, bareHost.length - 1);
  }
  final formattedHost = bareHost.contains(':') ? '[$bareHost]' : bareHost;
  if (port == defaultPort) return formattedHost;
  return '$formattedHost:$port';
}

bool _isRetryableRequest(_ParsedRequest request, int bufferedBodyLength) {
  for (final header in request.headers) {
    final lower = header.name.toLowerCase();
    if (lower == 'transfer-encoding' &&
        header.value.toLowerCase().contains('chunked')) {
      return false;
    }
  }

  final contentLengthRaw = request.firstHeader('content-length');
  if (contentLengthRaw == null || contentLengthRaw.isEmpty) {
    return true;
  }

  final contentLength = int.tryParse(contentLengthRaw.trim());
  if (contentLength == null || contentLength < 0) {
    return false;
  }
  return contentLength == 0 || bufferedBodyLength >= contentLength;
}

String _buildPlainHttpHeader({
  required _ParsedRequest request,
  required String requestTarget,
  required String? proxyAuthHeader,
  required String fallbackHostHeader,
}) {
  final buffer = StringBuffer()
    ..write('${request.method} $requestTarget ${request.version}\r\n');

  var hasHost = false;
  for (final header in request.headers) {
    final lower = header.name.toLowerCase();
    if (lower == 'proxy-authorization' ||
        lower == 'proxy-connection' ||
        lower == 'connection') {
      continue;
    }
    if (lower == 'host') {
      hasHost = true;
    }
    buffer.write('${header.rawLine}\r\n');
  }

  if (!hasHost) {
    buffer.write('Host: $fallbackHostHeader\r\n');
  }
  if (proxyAuthHeader != null) {
    buffer.write('Proxy-Authorization: $proxyAuthHeader\r\n');
  }
  buffer.write('Connection: close\r\n\r\n');
  return buffer.toString();
}

/// Single-subscription-safe reader over a [Socket] that preserves any leftover
/// bytes after HTTP headers and later pipes remaining bytes directly to a peer.
class _BufferedSocketReader {
  _BufferedSocketReader(this.socket) {
    _subscription = socket.listen(
      _onData,
      onError: _onError,
      onDone: _onDone,
      cancelOnError: true,
    );
  }

  final Socket socket;
  late final StreamSubscription<Uint8List> _subscription;

  final List<Uint8List> _chunks = <Uint8List>[];
  int _headOffset = 0;
  int _bufferedLength = 0;
  bool _paused = false;
  bool _disposed = false;
  bool _done = false;
  Object? _error;
  StackTrace? _stackTrace;

  Completer<void>? _dataWaiter;
  Socket? _pipeDestination;
  void Function()? _pipeOnData;
  Completer<void>? _pipeCompleter;

  void _onData(Uint8List chunk) {
    if (chunk.isEmpty || _disposed) return;

    final destination = _pipeDestination;
    if (destination != null) {
      _pause();
      _pipeOnData?.call();
      _forwardChunk(destination, chunk);
      return;
    }

    _chunks.add(chunk);
    _bufferedLength += chunk.length;
    _completeWaiter();
  }

  void _forwardChunk(Socket destination, Uint8List chunk) {
    try {
      destination.add(chunk);
    } catch (error, stackTrace) {
      if (_pipeDestination == destination) {
        _pipeDestination = null;
        _pipeOnData = null;
        _failPipe(error, stackTrace);
        _cancelSubscription();
      }
      return;
    }
    if (_disposed || _pipeDestination != destination) return;
    _resume();
  }

  void _onError(Object error, StackTrace stackTrace) {
    _error = error;
    _stackTrace = stackTrace;
    _done = true;
    _completeWaiter();
    _failPipe(error, stackTrace);
  }

  void _onDone() {
    _done = true;
    _completeWaiter();
    _completePipe();
  }

  /// Reads HTTP headers up to (and excluding) the terminating `\r\n\r\n`,
  /// keeping any subsequent bytes buffered for later forwarding.
  ///
  /// Returns `null` when the peer closes cleanly before sending any bytes or
  /// before finishing the header block.
  Future<Uint8List?> readHeaders(
    int maxHeaderBytes, {
    Duration headerTimeout = const Duration(seconds: 15),
  }) {
    return _readHeadersLoop(maxHeaderBytes).timeout(headerTimeout);
  }

  Future<Uint8List?> _readHeadersLoop(int maxHeaderBytes) async {
    var scanned = 0;
    while (true) {
      if (_disposed) return null;

      final headerEnd = _findHeaderTerminator(startFrom: scanned);
      if (headerEnd != -1) {
        if (headerEnd > maxHeaderBytes) {
          throw const _HeaderTooLargeException();
        }
        final headerBytes = _consume(headerEnd);
        // Consume the '\r\n\r\n' delimiter itself.
        _consume(4);
        _pause();
        return headerBytes;
      }

      if (_bufferedLength > maxHeaderBytes) {
        throw const _HeaderTooLargeException();
      }
      scanned = _bufferedLength > 3 ? _bufferedLength - 3 : 0;

      if (_done) {
        if (_error != null) {
          Error.throwWithStackTrace(
            _error!,
            _stackTrace ?? StackTrace.current,
          );
        }
        return null;
      }

      await _waitForData();
      if (_disposed) return null;
    }
  }

  /// Drains and returns all currently buffered bytes.
  Uint8List takeBufferedBytes() {
    if (_bufferedLength == 0) {
      return Uint8List(0);
    }
    return _consume(_bufferedLength);
  }

  /// Reads up to [maxBytes] of body bytes within [timeout], gracefully
  /// returning any bytes already buffered/received on EOF, timeout, or error.
  Future<Uint8List> readBodySnippet({
    required int maxBytes,
    required Duration timeout,
  }) async {
    if (maxBytes <= 0) return Uint8List(0);
    if (_bufferedLength >= maxBytes) {
      return _consume(maxBytes);
    }
    if (_done || _disposed) {
      final count = _bufferedLength < maxBytes ? _bufferedLength : maxBytes;
      return count > 0 ? _consume(count) : Uint8List(0);
    }

    final deadline = DateTime.now().add(timeout);
    try {
      while (_bufferedLength < maxBytes && !_done && !_disposed) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        await _waitForData().timeout(remaining);
      }
    } catch (_) {
      // Timeout or socket error while reading diagnostic body snippet.
    }

    final count = _bufferedLength < maxBytes ? _bufferedLength : maxBytes;
    return count > 0 ? _consume(count) : Uint8List(0);
  }

  /// Flushes any buffered bytes to [destination] and forwards all subsequent
  /// socket chunks until the socket closes or errors.
  Future<void> pipeTo(Socket destination, {void Function()? onData}) async {
    if (_bufferedLength > 0) {
      final leftover = _consume(_bufferedLength);
      onData?.call();
      destination.add(leftover);
      await destination.flush();
    }

    if (_disposed) return;

    if (_done) {
      if (_error != null) {
        Error.throwWithStackTrace(
          _error!,
          _stackTrace ?? StackTrace.current,
        );
      }
      return;
    }

    final completer = Completer<void>();
    _pipeDestination = destination;
    _pipeOnData = onData;
    _pipeCompleter = completer;
    _resume();
    await completer.future;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _done = true;
    _pipeDestination = null;
    _pipeOnData = null;
    _completeWaiter();
    _completePipe();
    _cancelSubscription();
  }

  int _findHeaderTerminator({required int startFrom}) {
    if (_bufferedLength < 4) return -1;

    var globalIndex = 0;
    var matchState = 0;
    for (var chunkIndex = 0; chunkIndex < _chunks.length; chunkIndex++) {
      final chunk = _chunks[chunkIndex];
      final chunkStart = chunkIndex == 0 ? _headOffset : 0;
      for (var i = chunkStart; i < chunk.length; i++, globalIndex++) {
        if (globalIndex < startFrom) continue;
        final b = chunk[i];
        switch (matchState) {
          case 0:
            matchState = b == 13 ? 1 : 0;
          case 1:
            matchState = b == 10 ? 2 : (b == 13 ? 1 : 0);
          case 2:
            matchState = b == 13 ? 3 : 0;
          case 3:
            if (b == 10) {
              return globalIndex - 3;
            }
            matchState = b == 13 ? 1 : 0;
        }
      }
    }
    return -1;
  }

  Uint8List _consume(int count) {
    if (count == 0) return Uint8List(0);

    if (_chunks.length == 1 && _headOffset == 0 && count == _chunks.first.length) {
      final whole = _chunks.removeLast();
      _bufferedLength = 0;
      return whole;
    }

    final result = Uint8List(count);
    var written = 0;
    while (written < count && _chunks.isNotEmpty) {
      final first = _chunks.first;
      final available = first.length - _headOffset;
      final toCopy = (count - written) < available ? (count - written) : available;
      result.setRange(written, written + toCopy, first, _headOffset);
      written += toCopy;
      _headOffset += toCopy;
      _bufferedLength -= toCopy;
      if (_headOffset >= first.length) {
        _chunks.removeAt(0);
        _headOffset = 0;
      }
    }
    return result;
  }

  Future<void> _waitForData() {
    _resume();
    final waiter = Completer<void>();
    _dataWaiter = waiter;
    return waiter.future;
  }

  void _completeWaiter() {
    final waiter = _dataWaiter;
    if (waiter != null && !waiter.isCompleted) {
      _dataWaiter = null;
      waiter.complete();
    }
  }

  void _completePipe() {
    final pipe = _pipeCompleter;
    if (pipe != null && !pipe.isCompleted) {
      _pipeCompleter = null;
      _pipeDestination = null;
      _pipeOnData = null;
      pipe.complete();
    }
  }

  void _failPipe(Object error, StackTrace stackTrace) {
    final pipe = _pipeCompleter;
    if (pipe != null && !pipe.isCompleted) {
      _pipeCompleter = null;
      _pipeDestination = null;
      _pipeOnData = null;
      pipe.completeError(error, stackTrace);
    }
  }

  void _pause() {
    if (!_paused && !_disposed && !_done) {
      _paused = true;
      _subscription.pause();
    }
  }

  void _resume() {
    if (_paused && !_disposed && !_done) {
      _paused = false;
      _subscription.resume();
    }
  }

  void _cancelSubscription() {
    unawaited(_subscription.cancel().catchError((_) {}));
  }
}
