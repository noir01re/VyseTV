import 'dart:async';

import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../data/vpn/proton_speedtest.dart';
import '../data/vpn/proton_vpn_service.dart';

const _vpnGreen = Color(0xFF3DDC97);
const _vpnAmber = Color(0xFFF5B749);
const _vpnError = Color(0xFFF26B6B);

/// Modal dialog displaying quick Proton VPN speedtest status, egress IP
/// verification, latency/download metrics, and before/after comparison.
class ProtonSpeedtestDialog extends StatefulWidget {
  const ProtonSpeedtestDialog({
    super.key,
    this.speedtestService,
    this.vpnService,
  });

  final ProtonSpeedtestService? speedtestService;
  final ProtonVpnService? vpnService;

  static Future<void> show(
    BuildContext context, {
    ProtonSpeedtestService? speedtestService,
    ProtonVpnService? vpnService,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => ProtonSpeedtestDialog(
        speedtestService: speedtestService,
        vpnService: vpnService,
      ),
    );
  }

  @override
  State<ProtonSpeedtestDialog> createState() => _ProtonSpeedtestDialogState();
}

class _ProtonSpeedtestDialogState extends State<ProtonSpeedtestDialog> {
  ProtonSpeedtestService get _speedtest =>
      widget.speedtestService ?? ProtonSpeedtestService.instance;
  ProtonVpnService get _vpn => widget.vpnService ?? ProtonVpnService.instance;

  ProtonSpeedtestResult? _previousResult;
  bool _switchingServer = false;
  String? _switchError;

  @override
  void initState() {
    super.initState();
    _previousResult = _speedtest.lastResult;
  }

  @override
  void dispose() {
    if (_speedtest.isRunning) {
      _speedtest.cancel();
    }
    super.dispose();
  }

  Future<void> _startTest() async {
    if (_speedtest.isRunning) return;
    setState(() {
      _previousResult = _speedtest.lastResult;
      _switchError = null;
    });
    try {
      await _speedtest.run();
    } on ProtonSpeedtestCancelledException {
      // Phase/notice is published through _speedtest.progress.
    } on ProtonSpeedtestException {
      // Phase/errorMessage is published through _speedtest.progress.
    } catch (_) {
      // Defensive: service wraps unexpected errors into failed progress.
    }
  }

  void _cancelTest() {
    _speedtest.cancel();
  }

  Future<void> _changeServer() async {
    if (_switchingServer) return;
    if (_speedtest.isRunning) {
      _speedtest.cancel();
    }
    setState(() {
      _switchingServer = true;
      _switchError = null;
    });
    try {
      await _vpn.changeServerToDifferentCountry();
    } catch (e) {
      if (mounted) {
        setState(() => _switchError = e.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _switchingServer = false);
      }
    }
  }

  bool _isRunningPhase(ProtonSpeedtestPhase phase) =>
      phase == ProtonSpeedtestPhase.checkingIp ||
      phase == ProtonSpeedtestPhase.testingLatency ||
      phase == ProtonSpeedtestPhase.testingDownload;

  bool _canChangeServer(ProtonVpnState vpnState) {
    if (!vpnState.isConnected || vpnState.isConnecting || _switchingServer) {
      return false;
    }
    final servers = vpnState.servers;
    if (servers.isEmpty) return true;
    final onlineCountries = {
      for (final s in servers)
        if (s.isOnline && s.exitCountry.trim().isNotEmpty)
          s.exitCountry.trim().toUpperCase(),
    };
    return onlineCountries.length > 1;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([_speedtest, _vpn]),
      builder: (context, _) {
        final progress = _speedtest.progress;
        final vpnState = _vpn.state;
        final phase = progress.phase;
        final isRunning = _isRunningPhase(phase);
        final lastResult = _speedtest.lastResult;
        final completedResult = progress.result ?? lastResult;

        final viaProton = switch (phase) {
          ProtonSpeedtestPhase.completed =>
            completedResult?.viaProton ?? vpnState.isConnected,
          _ => vpnState.isConnected,
        };

        return AlertDialog(
          backgroundColor: VyseColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          titlePadding: const EdgeInsets.fromLTRB(22, 20, 22, 0),
          contentPadding: const EdgeInsets.fromLTRB(22, 16, 22, 8),
          actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
          title: Row(
            children: [
              const Icon(Icons.speed_rounded, size: 22),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'Connection test',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                ),
              ),
              _ModePill(viaProton: viaProton),
            ],
          ),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (phase == ProtonSpeedtestPhase.idle)
                    _buildIdleBody(vpnState, lastResult),
                  if (isRunning) _buildRunningBody(progress),
                  if (phase == ProtonSpeedtestPhase.completed &&
                      completedResult != null)
                    _buildCompletedBody(completedResult, vpnState),
                  if (phase == ProtonSpeedtestPhase.cancelled)
                    _buildCancelledBody(progress),
                  if (phase == ProtonSpeedtestPhase.failed)
                    _buildFailedBody(progress, vpnState),
                  if (_switchError != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      _switchError!,
                      style: const TextStyle(fontSize: 12, color: _vpnError),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: _buildActions(phase, vpnState, isRunning),
        );
      },
    );
  }

  Widget _buildIdleBody(
    ProtonVpnState vpnState,
    ProtonSpeedtestResult? lastResult,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          vpnState.isConnected
              ? 'Verify your exit IP, latency, and download speed through Proton VPN.'
              : 'VPN is off. Run a direct baseline check to compare before and after connecting.',
          style: TextStyle(
            fontSize: 13,
            color: VyseColors.textDim,
            height: 1.4,
          ),
        ),
        if (lastResult != null) ...[
          const SizedBox(height: 16),
          _PreviousResultCard(
            title: 'Last result',
            result: lastResult,
          ),
        ],
      ],
    );
  }

  Widget _buildRunningBody(ProtonSpeedtestProgress progress) {
    final phaseLabel = switch (progress.phase) {
      ProtonSpeedtestPhase.checkingIp => 'Checking IP…',
      ProtonSpeedtestPhase.testingLatency => 'Testing latency…',
      ProtonSpeedtestPhase.testingDownload => 'Testing download…',
      _ => 'Running…',
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2.4),
            ),
            const SizedBox(width: 12),
            Text(
              phaseLabel,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: const LinearProgressIndicator(minHeight: 5),
        ),
        if (progress.ip != null ||
            progress.latencyMs != null ||
            progress.bytesDownloaded > 0) ...[
          const SizedBox(height: 16),
          _MetricStrip(
            children: [
              if (progress.ip != null)
                _MetricTile(
                  label: 'Exit IP',
                  value: progress.ip!,
                  caption: progress.country,
                ),
              if (progress.latencyMs != null)
                _MetricTile(
                  label: 'Latency',
                  value: _formatLatency(progress.latencyMs!),
                ),
              if (progress.bytesDownloaded > 0)
                _MetricTile(
                  label: 'Download',
                  value: _formatMbps(progress.downloadMbps ?? 0),
                  caption: _formatBytes(progress.bytesDownloaded),
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildCompletedBody(
    ProtonSpeedtestResult result,
    ProtonVpnState vpnState,
  ) {
    final location = _formatLocation(result.city, result.country);
    final previous = _previousResult;
    final showComparison =
        previous != null && !identical(previous, result) && previous.timestamp != result.timestamp;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            _ExitIpMatchBadge(matchState: result.matchState),
            if (result.viaProton && result.serverName != null) ...[
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  result.exitCountry != null && result.exitCountry!.isNotEmpty
                      ? '${result.serverName} (${result.exitCountry})'
                      : result.serverName!,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: VyseColors.textDim,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 16),
        _MetricStrip(
          children: [
            _MetricTile(
              label: 'Latency',
              value: _formatLatency(result.latencyMs),
            ),
            _MetricTile(
              label: 'Download',
              value: _formatMbps(result.downloadMbps),
              caption: _formatBytes(result.bytesDownloaded),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: VyseColors.surfaceHi,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: VyseColors.stroke),
          ),
          child: Column(
            children: [
              _DetailRow(label: 'Exit IP', value: result.ip),
              if (location != null) ...[
                const SizedBox(height: 6),
                _DetailRow(label: 'Location', value: location),
              ],
              if (result.isp != null && result.isp!.isNotEmpty) ...[
                const SizedBox(height: 6),
                _DetailRow(label: 'ISP', value: result.isp!),
              ],
              const SizedBox(height: 6),
              _DetailRow(
                label: 'Endpoint',
                value: _endpointHost(result.endpointUsed),
              ),
            ],
          ),
        ),
        if (showComparison) ...[
          const SizedBox(height: 12),
          _PreviousResultCard(
            title: 'Previous run',
            result: previous,
          ),
        ],
      ],
    );
  }

  Widget _buildCancelledBody(ProtonSpeedtestProgress progress) {
    final stale = progress.abortedAsStale;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _vpnAmber.withValues(alpha: .1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _vpnAmber.withValues(alpha: .35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            stale ? Icons.sync_problem_rounded : Icons.cancel_outlined,
            color: _vpnAmber,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  stale ? 'Test stopped (VPN changed)' : 'Test cancelled',
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: _vpnAmber,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  progress.errorMessage ??
                      (stale
                          ? 'The VPN connection or server changed during the test.'
                          : 'You cancelled the speedtest before it finished.'),
                  style: TextStyle(
                    fontSize: 12.5,
                    color: VyseColors.textDim,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFailedBody(
    ProtonSpeedtestProgress progress,
    ProtonVpnState vpnState,
  ) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _vpnError.withValues(alpha: .1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _vpnError.withValues(alpha: .35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.error_outline_rounded, color: _vpnError, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Test failed',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: _vpnError,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  progress.errorMessage ?? 'Unable to complete speedtest.',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: VyseColors.textDim,
                    height: 1.35,
                  ),
                ),
                if (vpnState.isConnected) ...[
                  const SizedBox(height: 6),
                  Text(
                    'Try changing servers if this exit node is blocked or slow.',
                    style: TextStyle(
                      fontSize: 12,
                      color: VyseColors.textFaint,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildActions(
    ProtonSpeedtestPhase phase,
    ProtonVpnState vpnState,
    bool isRunning,
  ) {
    if (isRunning) {
      return [
        TextButton(
          onPressed: _cancelTest,
          child: const Text('Cancel'),
        ),
      ];
    }

    final actions = <Widget>[
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Close'),
      ),
    ];

    if (vpnState.isConnected &&
        (phase == ProtonSpeedtestPhase.completed ||
            phase == ProtonSpeedtestPhase.failed)) {
      actions.add(
        OutlinedButton.icon(
          onPressed: _canChangeServer(vpnState) ? _changeServer : null,
          icon: _switchingServer
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.swap_horiz_rounded, size: 16),
          label: const Text('Change server'),
          style: OutlinedButton.styleFrom(
            foregroundColor: VyseColors.text,
            side: BorderSide(color: VyseColors.stroke),
          ),
        ),
      );
    }

    final primaryLabel = switch (phase) {
      ProtonSpeedtestPhase.idle => 'Run test',
      ProtonSpeedtestPhase.failed => 'Retry',
      _ => 'Run again',
    };

    actions.add(
      FilledButton.icon(
        onPressed: _startTest,
        icon: const Icon(Icons.play_arrow_rounded, size: 18),
        label: Text(
          primaryLabel,
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
        style: FilledButton.styleFrom(
          backgroundColor: VyseColors.accent,
          foregroundColor: Colors.black,
        ),
      ),
    );

    return actions;
  }
}

class _ModePill extends StatelessWidget {
  const _ModePill({required this.viaProton});

  final bool viaProton;

  @override
  Widget build(BuildContext context) {
    final color = viaProton ? _vpnGreen : VyseColors.textDim;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: .42)),
      ),
      child: Text(
        viaProton ? 'Via Proton' : 'Direct (VPN Off)',
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w800,
          color: color,
        ),
      ),
    );
  }
}

class _ExitIpMatchBadge extends StatelessWidget {
  const _ExitIpMatchBadge({required this.matchState});

  final ProtonExitIpMatch matchState;

  @override
  Widget build(BuildContext context) {
    final (label, color, icon) = switch (matchState) {
      ProtonExitIpMatch.exactMatch => (
          'Exit IP verified',
          _vpnGreen,
          Icons.verified_rounded,
        ),
      ProtonExitIpMatch.countryMatch => (
          'Country match',
          _vpnAmber,
          Icons.public_rounded,
        ),
      ProtonExitIpMatch.mismatchOrUnknown => (
          'Unverified / mismatch',
          _vpnError,
          Icons.warning_amber_rounded,
        ),
      ProtonExitIpMatch.direct => (
          'Direct baseline',
          VyseColors.textDim,
          Icons.router_rounded,
        ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: .45)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _MetricStrip extends StatelessWidget {
  const _MetricStrip({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) const SizedBox(width: 10),
          Expanded(child: children[i]),
        ],
      ],
    );
  }
}

class _MetricTile extends StatelessWidget {
  const _MetricTile({
    required this.label,
    required this.value,
    this.caption,
  });

  final String label;
  final String value;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: VyseColors.surfaceHi,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: VyseColors.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: VyseColors.textFaint,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w800,
            ),
          ),
          if (caption != null && caption!.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              caption!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: VyseColors.textDim,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 74,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: VyseColors.textFaint,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        Expanded(
          child: SelectableText(
            value,
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}

class _PreviousResultCard extends StatelessWidget {
  const _PreviousResultCard({
    required this.title,
    required this.result,
  });

  final String title;
  final ProtonSpeedtestResult result;

  @override
  Widget build(BuildContext context) {
    final mode = result.viaProton ? 'Via Proton' : 'Direct';
    final location = _formatLocation(result.city, result.country);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: VyseColors.surfaceHi.withValues(alpha: .65),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: VyseColors.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: VyseColors.textFaint,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                mode,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: result.viaProton ? _vpnGreen : VyseColors.textDim,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '${result.ip}${location != null ? ' · $location' : ''}',
            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 2),
          Text(
            '${_formatLatency(result.latencyMs)} · ${_formatMbps(result.downloadMbps)}',
            style: TextStyle(fontSize: 12, color: VyseColors.textDim),
          ),
        ],
      ),
    );
  }
}

String _formatLatency(double ms) => '${ms.round()} ms';

String _formatMbps(double mbps) => '${mbps.toStringAsFixed(1)} Mbps';

String _formatBytes(int bytes) {
  if (bytes >= 1000 * 1000) {
    return '${(bytes / (1000 * 1000)).toStringAsFixed(1)} MB';
  }
  if (bytes >= 1000) {
    return '${(bytes / 1000).toStringAsFixed(0)} KB';
  }
  return '$bytes B';
}

String? _formatLocation(String? city, String? country) {
  final parts = <String>[
    if (city != null && city.trim().isNotEmpty) city.trim(),
    if (country != null && country.trim().isNotEmpty) country.trim(),
  ];
  if (parts.isEmpty) return null;
  return parts.join(', ');
}

String _endpointHost(String endpoint) {
  final uri = Uri.tryParse(endpoint);
  if (uri != null && uri.host.isNotEmpty) return uri.host;
  return endpoint;
}
