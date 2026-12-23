import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ChangeNotifier, immutable;

import '../net.dart' show ProtonVpnProxy;
import 'proton_models.dart' show ProtonLogicalServer;
import 'proton_vpn_service.dart' show ProtonVpnService;

/// Exit-IP verification outcome comparing the measured egress address against
/// the active Proton VPN server snapshot taken when the test started.
enum ProtonExitIpMatch {
  /// Returned IP matches one of `activeServer.servers[].exitIp`.
  exactMatch,

  /// Returned IP differs, but the returned country code matches
  /// `activeServer.exitCountry` (case-insensitive).
  countryMatch,

  /// Neither IP nor country matches, or the fallback returned an IP without
  /// country metadata.
  mismatchOrUnknown,

  /// VPN was disconnected when the test started (direct baseline mode).
  direct,
}

/// Lifecycle phase of a [ProtonSpeedtestService] run.
enum ProtonSpeedtestPhase {
  idle,
  checkingIp,
  testingLatency,
  testingDownload,
  completed,
  cancelled,
  failed,
}

/// Thrown when a speedtest fails without being cancelled or aborted as stale.
class ProtonSpeedtestException implements Exception {
  const ProtonSpeedtestException(
    this.message, {
    this.phase,
    this.cause,
  });

  final String message;
  final ProtonSpeedtestPhase? phase;
  final Object? cause;

  @override
  String toString() {
    final parts = <String>['ProtonSpeedtestException: $message'];
    if (phase != null) parts.add('phase=${phase!.name}');
    if (cause != null) parts.add('cause=${cause.runtimeType}');
    return parts.join(', ');
  }
}

/// Thrown when a speedtest is cancelled by the caller or aborted as stale due
/// to a VPN connection state or active-server change mid-run.
class ProtonSpeedtestCancelledException implements Exception {
  const ProtonSpeedtestCancelledException({
    required this.stale,
    String? message,
  }) : message = message ??
            (stale
                ? 'Speedtest aborted because VPN state changed'
                : 'Speedtest cancelled');

  /// `true` when aborted automatically because VPN connection status or
  /// `activeServer.id` changed during the run.
  final bool stale;

  final String message;

  @override
  String toString() =>
      'ProtonSpeedtestCancelledException(stale=$stale): $message';
}

/// Parsed egress IP metadata returned by an exit-IP endpoint.
@immutable
class ProtonExitIpInfo {
  const ProtonExitIpInfo({
    required this.ip,
    required this.endpointUsed,
    this.country,
    this.city,
    this.isp,
  });

  final String ip;
  final String? country;
  final String? city;
  final String? isp;
  final String endpointUsed;
}

/// Immutable snapshot of a completed quick speedtest run.
@immutable
class ProtonSpeedtestResult {
  const ProtonSpeedtestResult({
    required this.ip,
    required this.country,
    required this.city,
    required this.isp,
    required this.viaProton,
    required this.serverId,
    required this.serverName,
    required this.exitCountry,
    required this.matchState,
    required this.latencyMs,
    required this.downloadMbps,
    required this.bytesDownloaded,
    required this.durationMs,
    required this.endpointUsed,
    required this.timestamp,
  });

  final String ip;
  final String? country;
  final String? city;
  final String? isp;
  final bool viaProton;
  final String? serverId;
  final String? serverName;
  final String? exitCountry;
  final ProtonExitIpMatch matchState;
  final double latencyMs;
  final double downloadMbps;
  final int bytesDownloaded;
  final int durationMs;
  final String endpointUsed;
  final DateTime timestamp;
}

/// Live progress snapshot published by [ProtonSpeedtestService].
@immutable
class ProtonSpeedtestProgress {
  const ProtonSpeedtestProgress({
    this.phase = ProtonSpeedtestPhase.idle,
    this.ip,
    this.country,
    this.latencyMs,
    this.downloadMbps,
    this.bytesDownloaded = 0,
    this.abortedAsStale = false,
    this.errorMessage,
    this.result,
  });

  final ProtonSpeedtestPhase phase;
  final String? ip;
  final String? country;
  final double? latencyMs;
  final double? downloadMbps;
  final int bytesDownloaded;
  final bool abortedAsStale;
  final String? errorMessage;
  final ProtonSpeedtestResult? result;

  ProtonSpeedtestProgress copyWith({
    ProtonSpeedtestPhase? phase,
    String? ip,
    String? country,
    double? latencyMs,
    double? downloadMbps,
    int? bytesDownloaded,
    bool? abortedAsStale,
    String? errorMessage,
    ProtonSpeedtestResult? result,
    bool clearError = false,
  }) {
    return ProtonSpeedtestProgress(
      phase: phase ?? this.phase,
      ip: ip ?? this.ip,
      country: country ?? this.country,
      latencyMs: latencyMs ?? this.latencyMs,
      downloadMbps: downloadMbps ?? this.downloadMbps,
      bytesDownloaded: bytesDownloaded ?? this.bytesDownloaded,
      abortedAsStale: abortedAsStale ?? this.abortedAsStale,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      result: result ?? this.result,
    );
  }
}

class _RunContext {
  _RunContext({
    required this.client,
    required this.snapshotConnected,
    required this.snapshotServer,
  });

  final HttpClient client;
  final bool snapshotConnected;
  final ProtonLogicalServer? snapshotServer;

  bool cancelled = false;
  bool stale = false;
  bool clientClosed = false;
  Timer? capTimer;
  StreamSubscription<List<int>>? activeSubscription;
  Completer<int>? downloadCompleter;

  String? get snapshotServerId => snapshotServer?.id;
  bool get isAborted => cancelled || stale;

  void abort({required bool isStale}) {
    if (isAborted) return;
    if (isStale) {
      stale = true;
    } else {
      cancelled = true;
    }
    capTimer?.cancel();
    capTimer = null;

    final sub = activeSubscription;
    activeSubscription = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }

    final completer = downloadCompleter;
    downloadCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(ProtonSpeedtestCancelledException(stale: stale));
    }

    closeClientOnce();
  }

  void closeClientOnce() {
    if (clientClosed) return;
    clientClosed = true;
    client.close(force: true);
  }
}

/// Runs a quick (~5–8s) egress IP, median TTFB latency, and download
/// throughput check over a dedicated `dart:io` [HttpClient] configured with
/// [ProtonVpnProxy.findProxyForClient] (from `lib/data/net.dart`).
class ProtonSpeedtestService extends ChangeNotifier {
  ProtonSpeedtestService({
    ProtonVpnService? vpnService,
    HttpClient Function()? clientFactory,
    List<Uri>? ipEndpoints,
    Uri? latencyUrl,
    List<Uri>? downloadUrls,
    int latencySamples = defaultLatencySamples,
    Duration downloadTimeCap = defaultDownloadTimeCap,
    Duration requestTimeout = defaultRequestTimeout,
    void Function(String line)? logFn,
    DateTime Function()? nowFn,
  })  : _vpnService = vpnService ?? ProtonVpnService.instance,
        _clientFactory = clientFactory ?? _defaultClientFactory,
        _ipEndpoints = List<Uri>.unmodifiable(ipEndpoints ?? defaultIpEndpoints),
        _latencyUrl = latencyUrl ?? defaultLatencyUrl,
        _downloadUrls =
            List<Uri>.unmodifiable(downloadUrls ?? defaultDownloadUrls),
        _latencySamples = latencySamples > 0 ? latencySamples : 1,
        _downloadTimeCap = downloadTimeCap,
        _requestTimeout = requestTimeout,
        _log = logFn ?? _defaultLog,
        _now = nowFn ?? DateTime.now;

  static final ProtonSpeedtestService instance = ProtonSpeedtestService();

  static const int _maxExitIpBodyBytes = 64 * 1024;
  static const int _progressThrottleMs = 100;
  static const int defaultLatencySamples = 3;
  static const Duration defaultDownloadTimeCap = Duration(seconds: 6);
  static const Duration defaultRequestTimeout = Duration(seconds: 8);

  static final List<Uri> defaultIpEndpoints = List<Uri>.unmodifiable(<Uri>[
    Uri.parse('https://ipwho.is/'),
    Uri.parse('https://ipinfo.io/json'),
    Uri.parse('https://api.ipify.org?format=json'),
  ]);

  static final Uri defaultLatencyUrl =
      Uri.parse('https://speed.cloudflare.com/__down?bytes=0');

  static final List<Uri> defaultDownloadUrls = List<Uri>.unmodifiable(<Uri>[
    Uri.parse('https://speed.cloudflare.com/__down?bytes=15000000'),
    Uri.parse('https://proof.ovh.net/files/10Mb.dat'),
  ]);

  final ProtonVpnService _vpnService;
  final HttpClient Function() _clientFactory;
  final List<Uri> _ipEndpoints;
  final Uri _latencyUrl;
  final List<Uri> _downloadUrls;
  final int _latencySamples;
  final Duration _downloadTimeCap;
  final Duration _requestTimeout;
  final void Function(String line) _log;
  final DateTime Function() _now;

  ProtonSpeedtestProgress _progress = const ProtonSpeedtestProgress();
  ProtonSpeedtestResult? _lastResult;
  _RunContext? _activeRun;
  bool _disposed = false;

  ProtonSpeedtestProgress get progress => _progress;
  ProtonSpeedtestPhase get phase => _progress.phase;

  /// Last completed speedtest result kept in memory for before/after VPN
  /// comparison.
  ProtonSpeedtestResult? get lastResult => _lastResult;

  bool get isRunning => _activeRun != null;

  static HttpClient _defaultClientFactory() {
    return HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..idleTimeout = const Duration(seconds: 5)
      ..findProxy = ProtonVpnProxy.findProxyForClient;
  }

  static void _defaultLog(String line) {
    stderr.writeln(line);
  }

  /// Evaluates the 3-state exit-IP match when [viaProton] is `true`, or
  /// [ProtonExitIpMatch.direct] when VPN was off at snapshot time.
  static ProtonExitIpMatch evaluateExitIpMatch({
    required bool viaProton,
    required ProtonLogicalServer? activeServer,
    required String? ip,
    required String? country,
  }) {
    if (!viaProton) return ProtonExitIpMatch.direct;
    if (activeServer == null) return ProtonExitIpMatch.mismatchOrUnknown;

    final normalizedIp = ip?.trim().toLowerCase();
    if (normalizedIp != null && normalizedIp.isNotEmpty) {
      for (final physical in activeServer.servers) {
        final exitIp = physical.exitIp.trim().toLowerCase();
        if (exitIp.isNotEmpty && exitIp == normalizedIp) {
          return ProtonExitIpMatch.exactMatch;
        }
      }
    }

    final returnedCountry = country?.trim().toUpperCase();
    final expectedCountry = activeServer.exitCountry.trim().toUpperCase();
    if (returnedCountry != null &&
        returnedCountry.isNotEmpty &&
        expectedCountry.isNotEmpty &&
        returnedCountry == expectedCountry) {
      return ProtonExitIpMatch.countryMatch;
    }

    return ProtonExitIpMatch.mismatchOrUnknown;
  }

  /// Parses exit-IP JSON payloads from `ipwho.is`, `ipinfo.io/json`, or
  /// `api.ipify.org?format=json`. Returns `null` when the payload indicates
  /// failure or lacks a usable IP address.
  static ProtonExitIpInfo? parseExitIpJson(
    Map<String, dynamic> json,
    Uri endpoint,
  ) {
    if (json['success'] == false) return null;

    final ip = _nonEmptyString(json['ip']);
    if (ip == null) return null;

    final country =
        _nonEmptyString(json['country_code']) ?? _nonEmptyString(json['country']);
    final city = _nonEmptyString(json['city']);

    String? isp = _nonEmptyString(json['isp']);
    if (isp == null) {
      final connection = json['connection'];
      if (connection is Map) {
        isp = _nonEmptyString(connection['isp']);
      }
    }
    isp ??= _nonEmptyString(json['org']);

    return ProtonExitIpInfo(
      ip: ip,
      country: country,
      city: city,
      isp: isp,
      endpointUsed: endpoint.toString(),
    );
  }

  /// Computes the median of a non-empty list of numeric samples.
  static double computeMedian(List<double> values) {
    if (values.isEmpty) {
      throw ArgumentError.value(values, 'values', 'must not be empty');
    }
    final sorted = List<double>.from(values)..sort();
    final mid = sorted.length ~/ 2;
    if (sorted.length.isOdd) return sorted[mid];
    return (sorted[mid - 1] + sorted[mid]) / 2.0;
  }

  /// Computes throughput in megabits per second (decimal 1e6 bps).
  static double computeMbps(int bytes, Duration elapsed) {
    final micros = elapsed.inMicroseconds;
    if (bytes <= 0 || micros <= 0) return 0.0;
    final seconds = micros / 1e6;
    return (bytes * 8) / seconds / 1e6;
  }

  static String? _nonEmptyString(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Runs a full quick speedtest (exit IP → 3x TTFB latency → capped download).
  ///
  /// Throws [ProtonSpeedtestCancelledException] if cancelled via [cancel] or
  /// aborted as stale because VPN connection state or `activeServer.id`
  /// changed mid-run. Throws [ProtonSpeedtestException] if a phase fails.
  Future<ProtonSpeedtestResult> run({
    void Function(ProtonSpeedtestProgress progress)? onProgress,
  }) async {
    if (_activeRun != null) {
      _activeRun!.abort(isStale: false);
    }

    final initialVpnState = _vpnService.state;
    final client = _clientFactory()..findProxy = ProtonVpnProxy.findProxyForClient;

    final ctx = _RunContext(
      client: client,
      snapshotConnected: initialVpnState.isConnected,
      snapshotServer: initialVpnState.activeServer,
    );
    _activeRun = ctx;

    void onVpnChanged() {
      if (!identical(_activeRun, ctx)) return;
      final current = _vpnService.state;
      if (current.isConnected != ctx.snapshotConnected ||
          current.activeServer?.id != ctx.snapshotServerId) {
        _log(
          '[ProtonSpeedtest] abort=stale '
          'connected=${current.isConnected} '
          'prevConnected=${ctx.snapshotConnected}',
        );
        ctx.abort(isStale: true);
      }
    }

    _vpnService.addListener(onVpnChanged);

    final totalWatch = Stopwatch()..start();

    void emit(ProtonSpeedtestProgress next) {
      if (!identical(_activeRun, ctx)) return;
      _progress = next;
      onProgress?.call(next);
      if (!_disposed) notifyListeners();
    }

    try {
      // Phase 1: Exit IP check
      emit(const ProtonSpeedtestProgress(phase: ProtonSpeedtestPhase.checkingIp));
      _throwIfAborted(ctx);
      final ipInfo = await _measureExitIp(ctx);
      _throwIfAborted(ctx);

      final matchState = evaluateExitIpMatch(
        viaProton: ctx.snapshotConnected,
        activeServer: ctx.snapshotServer,
        ip: ipInfo.ip,
        country: ipInfo.country,
      );

      // Phase 2: Latency (3x median TTFB)
      emit(
        _progress.copyWith(
          phase: ProtonSpeedtestPhase.testingLatency,
          ip: ipInfo.ip,
          country: ipInfo.country,
        ),
      );
      final latencyMs = await _measureLatency(ctx);
      _throwIfAborted(ctx);

      // Phase 3: Download throughput (time-capped)
      emit(
        _progress.copyWith(
          phase: ProtonSpeedtestPhase.testingDownload,
          latencyMs: latencyMs,
        ),
      );
      final download = await _measureDownload(
        ctx,
        onBytes: (bytes, mbps) {
          emit(
            _progress.copyWith(
              bytesDownloaded: bytes,
              downloadMbps: mbps,
            ),
          );
        },
      );
      _throwIfAborted(ctx);

      totalWatch.stop();

      final result = ProtonSpeedtestResult(
        ip: ipInfo.ip,
        country: ipInfo.country,
        city: ipInfo.city,
        isp: ipInfo.isp,
        viaProton: ctx.snapshotConnected,
        serverId: ctx.snapshotConnected ? ctx.snapshotServer?.id : null,
        serverName: ctx.snapshotConnected ? ctx.snapshotServer?.name : null,
        exitCountry:
            ctx.snapshotConnected ? ctx.snapshotServer?.exitCountry : null,
        matchState: matchState,
        latencyMs: latencyMs,
        downloadMbps: download.mbps,
        bytesDownloaded: download.bytes,
        durationMs: totalWatch.elapsedMilliseconds,
        endpointUsed: ipInfo.endpointUsed,
        timestamp: _now(),
      );

      _lastResult = result;
      emit(
        _progress.copyWith(
          phase: ProtonSpeedtestPhase.completed,
          downloadMbps: result.downloadMbps,
          bytesDownloaded: result.bytesDownloaded,
          result: result,
        ),
      );
      _log(
        '[ProtonSpeedtest] phase=completed '
        'viaProton=${result.viaProton} '
        'match=${result.matchState.name} '
        'latencyMs=${result.latencyMs.toStringAsFixed(1)} '
        'downloadMbps=${result.downloadMbps.toStringAsFixed(2)} '
        'durationMs=${result.durationMs}',
      );
      return result;
    } on ProtonSpeedtestCancelledException catch (e) {
      emit(
        _progress.copyWith(
          phase: ProtonSpeedtestPhase.cancelled,
          abortedAsStale: e.stale,
          errorMessage: e.message,
        ),
      );
      _log('[ProtonSpeedtest] phase=cancelled stale=${e.stale}');
      rethrow;
    } catch (error) {
      if (ctx.isAborted) {
        final cancelled = ProtonSpeedtestCancelledException(stale: ctx.stale);
        emit(
          _progress.copyWith(
            phase: ProtonSpeedtestPhase.cancelled,
            abortedAsStale: cancelled.stale,
            errorMessage: cancelled.message,
          ),
        );
        _log('[ProtonSpeedtest] phase=cancelled stale=${cancelled.stale}');
        throw cancelled;
      }
      final wrapped = error is ProtonSpeedtestException
          ? error
          : ProtonSpeedtestException(
              'Speedtest failed',
              phase: _progress.phase,
              cause: error,
            );
      emit(
        _progress.copyWith(
          phase: ProtonSpeedtestPhase.failed,
          errorMessage: wrapped.message,
        ),
      );
      _log(
        '[ProtonSpeedtest] phase=failed '
        'at=${wrapped.phase?.name ?? _progress.phase.name} '
        'error=${error.runtimeType}',
      );
      throw wrapped;
    } finally {
      _vpnService.removeListener(onVpnChanged);
      ctx.capTimer?.cancel();
      ctx.capTimer = null;
      final sub = ctx.activeSubscription;
      ctx.activeSubscription = null;
      if (sub != null) {
        unawaited(sub.cancel().catchError((Object _) {}));
      }
      ctx.closeClientOnce();
      if (identical(_activeRun, ctx)) {
        _activeRun = null;
      }
    }
  }

  /// Cancels any active speedtest run and forcibly closes its `HttpClient`.
  void cancel() {
    final active = _activeRun;
    if (active == null) return;
    _log('[ProtonSpeedtest] action=cancel');
    active.abort(isStale: false);
  }

  @override
  void dispose() {
    _disposed = true;
    cancel();
    super.dispose();
  }

  void _throwIfAborted(_RunContext ctx) {
    if (ctx.isAborted) {
      throw ProtonSpeedtestCancelledException(stale: ctx.stale);
    }
  }

  Future<ProtonExitIpInfo> _measureExitIp(_RunContext ctx) async {
    Object? lastError;

    for (final endpoint in _ipEndpoints) {
      _throwIfAborted(ctx);
      final sw = Stopwatch()..start();
      try {
        final request = await ctx.client.getUrl(endpoint).timeout(_requestTimeout);
        _throwIfAborted(ctx);
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        final response = await request.close().timeout(_requestTimeout);
        _throwIfAborted(ctx);

        final status = response.statusCode;
        if (status < 200 || status >= 300) {
          await _drainSafely(response);
          _log(
            '[ProtonSpeedtest] phase=checkingIp '
            'host=${endpoint.host} status=$status ms=${sw.elapsedMilliseconds}',
          );
          lastError = HttpException('HTTP $status', uri: endpoint);
          continue;
        }

        final body = await _readBoundedUtf8(response, _maxExitIpBodyBytes, ctx);
        final decoded = jsonDecode(body);
        if (decoded is! Map) {
          _log(
            '[ProtonSpeedtest] phase=checkingIp '
            'host=${endpoint.host} status=$status error=InvalidJsonShape',
          );
          lastError = const FormatException('Exit-IP response was not a JSON object');
          continue;
        }

        final parsed = parseExitIpJson(
          decoded is Map<String, dynamic>
              ? decoded
              : Map<String, dynamic>.from(decoded),
          endpoint,
        );
        if (parsed == null) {
          _log(
            '[ProtonSpeedtest] phase=checkingIp '
            'host=${endpoint.host} status=$status error=MissingIpField',
          );
          lastError = const FormatException('Exit-IP response missing ip');
          continue;
        }

        _log(
          '[ProtonSpeedtest] phase=checkingIp '
          'host=${endpoint.host} status=$status ms=${sw.elapsedMilliseconds}',
        );
        return parsed;
      } catch (error) {
        _throwIfAborted(ctx);
        lastError = error;
        _log(
          '[ProtonSpeedtest] phase=checkingIp '
          'host=${endpoint.host} ms=${sw.elapsedMilliseconds} '
          'error=${error.runtimeType}',
        );
      }
    }

    throw ProtonSpeedtestException(
      'Unable to determine exit IP from configured endpoints',
      phase: ProtonSpeedtestPhase.checkingIp,
      cause: lastError,
    );
  }

  Future<double> _measureLatency(_RunContext ctx) async {
    final samplesMs = <double>[];
    Object? lastError;

    for (var i = 0; i < _latencySamples; i++) {
      _throwIfAborted(ctx);
      final sw = Stopwatch()..start();
      try {
        final request =
            await ctx.client.getUrl(_latencyUrl).timeout(_requestTimeout);
        _throwIfAborted(ctx);
        final response = await request.close().timeout(_requestTimeout);
        sw.stop();
        _throwIfAborted(ctx);

        final status = response.statusCode;
        await _drainSafely(response);
        _throwIfAborted(ctx);

        if (status < 200 || status >= 300) {
          _log(
            '[ProtonSpeedtest] phase=testingLatency '
            'host=${_latencyUrl.host} status=$status sample=${i + 1}',
          );
          lastError = HttpException('HTTP $status', uri: _latencyUrl);
          continue;
        }

        final ttfbMs = sw.elapsedMicroseconds / 1000.0;
        samplesMs.add(ttfbMs);
        _log(
          '[ProtonSpeedtest] phase=testingLatency '
          'host=${_latencyUrl.host} status=$status '
          'sample=${i + 1} ms=${ttfbMs.toStringAsFixed(1)}',
        );
      } catch (error) {
        _throwIfAborted(ctx);
        lastError = error;
        _log(
          '[ProtonSpeedtest] phase=testingLatency '
          'host=${_latencyUrl.host} sample=${i + 1} '
          'error=${error.runtimeType}',
        );
      }
    }

    if (samplesMs.isEmpty) {
      throw ProtonSpeedtestException(
        'Latency measurement failed',
        phase: ProtonSpeedtestPhase.testingLatency,
        cause: lastError,
      );
    }

    return computeMedian(samplesMs);
  }

  Future<({double mbps, int bytes})> _measureDownload(
    _RunContext ctx, {
    required void Function(int bytes, double mbps) onBytes,
  }) async {
    Object? lastError;

    for (final url in _downloadUrls) {
      _throwIfAborted(ctx);
      try {
        final request = await ctx.client.getUrl(url).timeout(_requestTimeout);
        _throwIfAborted(ctx);
        final response = await request.close().timeout(_requestTimeout);
        _throwIfAborted(ctx);

        final status = response.statusCode;
        if (status < 200 || status >= 300) {
          await _drainSafely(response);
          _log(
            '[ProtonSpeedtest] phase=testingDownload '
            'host=${url.host} status=$status',
          );
          lastError = HttpException('HTTP $status', uri: url);
          continue;
        }

        final result = await _streamDownloadWithCap(
          ctx,
          response,
          onBytes: onBytes,
        );
        _throwIfAborted(ctx);

        if (result.bytes <= 0) {
          _log(
            '[ProtonSpeedtest] phase=testingDownload '
            'host=${url.host} status=$status error=EmptyBody',
          );
          lastError = const HttpException('Empty download response');
          continue;
        }

        _log(
          '[ProtonSpeedtest] phase=testingDownload '
          'host=${url.host} status=$status '
          'ms=${result.elapsed.inMilliseconds} '
          'mbps=${result.mbps.toStringAsFixed(2)} '
          'capped=${result.capped}',
        );
        return (mbps: result.mbps, bytes: result.bytes);
      } catch (error) {
        _throwIfAborted(ctx);
        lastError = error;
        _log(
          '[ProtonSpeedtest] phase=testingDownload '
          'host=${url.host} error=${error.runtimeType}',
        );
      }
    }

    throw ProtonSpeedtestException(
      'Download throughput test failed',
      phase: ProtonSpeedtestPhase.testingDownload,
      cause: lastError,
    );
  }

  Future<({int bytes, Duration elapsed, double mbps, bool capped})>
      _streamDownloadWithCap(
    _RunContext ctx,
    HttpClientResponse response, {
    required void Function(int bytes, double mbps) onBytes,
  }) async {
    final completer = Completer<int>();
    ctx.downloadCompleter = completer;

    final sw = Stopwatch()..start();
    var bytes = 0;
    var capped = false;
    var lastReportMs = -_progressThrottleMs;

    void finishOk() {
      ctx.capTimer?.cancel();
      ctx.capTimer = null;
      final sub = ctx.activeSubscription;
      ctx.activeSubscription = null;
      if (sub != null) {
        unawaited(sub.cancel().catchError((Object _) {}));
      }
      if (!completer.isCompleted) {
        completer.complete(bytes);
      }
    }

    ctx.capTimer = Timer(_downloadTimeCap, () {
      if (ctx.isAborted || completer.isCompleted) return;
      capped = true;
      sw.stop();
      finishOk();
    });

    final sub = response.listen(
      (chunk) {
        if (ctx.isAborted || completer.isCompleted) return;
        bytes += chunk.length;
        final elapsedMs = sw.elapsedMilliseconds;
        if (elapsedMs - lastReportMs >= _progressThrottleMs) {
          lastReportMs = elapsedMs;
          onBytes(bytes, computeMbps(bytes, sw.elapsed));
        }
      },
      onDone: () {
        if (ctx.isAborted || completer.isCompleted) return;
        sw.stop();
        finishOk();
      },
      onError: (Object error, StackTrace stackTrace) {
        ctx.capTimer?.cancel();
        ctx.capTimer = null;
        ctx.activeSubscription = null;
        sw.stop();
        if (!completer.isCompleted) {
          if (ctx.isAborted) {
            completer.completeError(
              ProtonSpeedtestCancelledException(stale: ctx.stale),
            );
          } else {
            completer.completeError(error, stackTrace);
          }
        }
      },
      cancelOnError: true,
    );
    ctx.activeSubscription = sub;

    try {
      final totalBytes = await completer.future;
      final elapsed = sw.elapsed;
      final mbps = computeMbps(totalBytes, elapsed);
      return (bytes: totalBytes, elapsed: elapsed, mbps: mbps, capped: capped);
    } finally {
      if (identical(ctx.downloadCompleter, completer)) {
        ctx.downloadCompleter = null;
      }
      ctx.capTimer?.cancel();
      ctx.capTimer = null;
      if (identical(ctx.activeSubscription, sub)) {
        ctx.activeSubscription = null;
        unawaited(sub.cancel().catchError((Object _) {}));
      }
      sw.stop();
    }
  }

  Future<String> _readBoundedUtf8(
    HttpClientResponse response,
    int maxBytes,
    _RunContext ctx,
  ) async {
    final chunks = <int>[];
    await for (final chunk in response.timeout(_requestTimeout)) {
      _throwIfAborted(ctx);
      final remaining = maxBytes - chunks.length;
      if (remaining <= 0) {
        throw const FormatException('Exit-IP response exceeded size limit');
      }
      if (chunk.length > remaining) {
        throw const FormatException('Exit-IP response exceeded size limit');
      }
      chunks.addAll(chunk);
    }
    return utf8.decode(chunks);
  }

  Future<void> _drainSafely(HttpClientResponse response) async {
    try {
      await response.drain<void>().timeout(const Duration(seconds: 2));
    } catch (_) {
      // Best-effort drain only.
    }
  }
}
