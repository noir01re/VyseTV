import 'dart:async';

import 'package:flutter/material.dart';

import '../core/layout.dart';
import '../core/theme.dart';
import '../data/vpn/proton_models.dart';
import '../data/vpn/proton_speedtest.dart';
import '../data/vpn/proton_vpn_service.dart';
import 'proton_speedtest_dialog.dart';

const _vpnGreen = Color(0xFF3DDC97);
const _vpnError = Color(0xFFF26B6B);

/// Settings → Playback → Network panel for Proton VPN (Linux desktop only).
class ProtonVpnPanel extends StatefulWidget {
  const ProtonVpnPanel({
    super.key,
    this.service,
    this.speedtestService,
  });

  final ProtonVpnService? service;
  final ProtonSpeedtestService? speedtestService;

  @override
  State<ProtonVpnPanel> createState() => _ProtonVpnPanelState();
}

class _ProtonVpnPanelState extends State<ProtonVpnPanel> {
  bool _loadingServers = false;
  bool _switchingServer = false;
  String? _serverError;

  ProtonVpnService get _vpn => widget.service ?? ProtonVpnService.instance;

  Future<void> _openSignIn() async {
    await showDialog<bool>(
      context: context,
      builder: (_) => _ProtonLoginDialog(service: _vpn),
    );
  }

  Future<void> _openSpeedtest() async {
    await ProtonSpeedtestDialog.show(
      context,
      speedtestService: widget.speedtestService,
      vpnService: _vpn,
    );
  }

  Future<void> _refreshServers({bool force = false}) async {
    if (_loadingServers) return;
    setState(() {
      _loadingServers = true;
      _serverError = null;
    });
    try {
      await _vpn.refreshServers(force: force);
    } catch (e) {
      if (mounted) {
        setState(() => _serverError = e.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _loadingServers = false);
      }
    }
  }

  Future<void> _changeServer() async {
    if (_switchingServer) return;
    setState(() {
      _switchingServer = true;
      _serverError = null;
    });
    try {
      await _vpn.changeServerToDifferentCountry();
    } catch (e) {
      if (mounted) {
        setState(() => _serverError = e.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _switchingServer = false);
      }
    }
  }

  Future<void> _onModeChanged(ProtonSelectionMode mode) async {
    final state = _vpn.state;
    if (mode != ProtonSelectionMode.fastest && state.servers.isEmpty) {
      await _refreshServers();
    }
    if (!mounted) return;
    switch (mode) {
      case ProtonSelectionMode.fastest:
        await _vpn.setSelectionMode(ProtonSelectionMode.fastest);
      case ProtonSelectionMode.country:
        final countries = _vpn.availableCountries;
        final country = state.preferences.country != null &&
                countries.contains(state.preferences.country)
            ? state.preferences.country
            : (countries.isNotEmpty ? countries.first : null);
        await _vpn.setSelectionMode(
          ProtonSelectionMode.country,
          country: country,
        );
      case ProtonSelectionMode.server:
        final servers = _vpn.state.servers;
        final currentId = state.preferences.serverId;
        final server = currentId != null &&
                servers.any((s) => s.id == currentId)
            ? servers.firstWhere((s) => s.id == currentId)
            : (servers.isNotEmpty ? servers.first : null);
        await _vpn.setSelectionMode(
          ProtonSelectionMode.server,
          country: server?.exitCountry,
          serverId: server?.id,
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _vpn,
      builder: (context, _) {
        final state = _vpn.state;
        final rows = <Widget>[
          _buildAuthRow(context, state),
          if (state.isAuthenticated) ...[
            _buildConnectionRow(context, state),
            _buildAutoConnectRow(context, state),
            _buildServerRow(context, state),
          ],
          _buildSpeedtestRow(context, state),
        ];

        return Padding(
          padding: const EdgeInsets.only(bottom: 34),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Proton VPN',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -.4,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                'Route VyseTV traffic through Proton VPN on Linux desktop.',
                style: TextStyle(fontSize: 13, color: VyseColors.textDim),
              ),
              const SizedBox(height: 14),
              Container(
                decoration: BoxDecoration(
                  color: VyseColors.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: VyseColors.stroke),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 22),
                child: Column(
                  children: [
                    for (var i = 0; i < rows.length; i++) ...[
                      if (i > 0)
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: VyseColors.stroke,
                        ),
                      rows[i],
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildAuthRow(BuildContext context, ProtonVpnState state) {
    if (!state.isAuthenticated) {
      return _PanelRow(
        title: 'Account',
        subtitle: 'Sign in with your Proton account to connect.',
        trailing: FilledButton.icon(
          onPressed: _openSignIn,
          icon: const Icon(Icons.login_rounded, size: 18),
          label: const Text('Sign in'),
          style: FilledButton.styleFrom(
            backgroundColor: VyseColors.accent,
            foregroundColor: Colors.black,
            textStyle: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      );
    }

    final isPaid = state.userVpn?.isPaid ?? false;
    final badgeLabel = isPaid ? 'Plus' : 'Free';
    final badgeColor = isPaid ? VyseColors.accent : VyseColors.textDim;

    return _PanelRow(
      title: 'Account',
      titleTrailing: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: badgeColor.withValues(alpha: .16),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: badgeColor.withValues(alpha: .45)),
        ),
        child: Text(
          badgeLabel,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w800,
            color: badgeColor,
          ),
        ),
      ),
      subtitle: state.userVpn != null
          ? 'Plan: ${state.userVpn!.planName}'
          : 'Signed in to Proton VPN',
      trailing: OutlinedButton.icon(
        onPressed: () => unawaited(_vpn.logout()),
        icon: const Icon(Icons.logout_rounded, size: 16),
        label: const Text('Sign out'),
        style: OutlinedButton.styleFrom(
          foregroundColor: VyseColors.text,
          side: BorderSide(color: VyseColors.stroke),
        ),
      ),
    );
  }

  Widget _buildConnectionRow(BuildContext context, ProtonVpnState state) {
    final active = state.isConnected || state.isConnecting;
    final color = _statusColor(state);

    return _PanelRow(
      leading: Icon(
        _statusIcon(state),
        color: color,
        size: 22,
      ),
      title: 'VPN',
      subtitleWidget: Text(
        state.statusLabel,
        style: TextStyle(
          fontSize: 13,
          color: state.status == ProtonVpnStatus.disconnected
              ? VyseColors.textDim
              : color,
          height: 1.35,
          fontWeight: state.status == ProtonVpnStatus.disconnected
              ? FontWeight.w400
              : FontWeight.w600,
        ),
      ),
      trailing: Switch(
        value: active,
        activeThumbColor: _vpnGreen,
        onChanged: (on) {
          unawaited(on ? _vpn.connect() : _vpn.disconnect());
        },
      ),
    );
  }

  Widget _buildSpeedtestRow(BuildContext context, ProtonVpnState state) {
    return _PanelRow(
      leading: Icon(
        Icons.speed_rounded,
        color: state.isConnected ? _vpnGreen : VyseColors.textDim,
        size: 22,
      ),
      title: 'Test connection',
      subtitle: state.isConnected
          ? 'Verify exit IP, latency, and download speed via Proton VPN.'
          : 'Run a direct baseline check or compare after connecting.',
      trailing: OutlinedButton.icon(
        onPressed: _openSpeedtest,
        icon: const Icon(Icons.speed_rounded, size: 16),
        label: const Text('Run test'),
        style: OutlinedButton.styleFrom(
          foregroundColor: VyseColors.text,
          side: BorderSide(color: VyseColors.stroke),
        ),
      ),
    );
  }

  Widget _buildAutoConnectRow(BuildContext context, ProtonVpnState state) {
    return _PanelRow(
      title: 'Auto-connect on launch',
      subtitle: 'Automatically connect to Proton VPN when VyseTV starts.',
      trailing: Switch(
        value: state.preferences.autoConnect,
        activeThumbColor: VyseColors.accent,
        onChanged: (value) => unawaited(_vpn.setAutoConnect(value)),
      ),
    );
  }

  Widget _buildServerRow(BuildContext context, ProtonVpnState state) {
    final prefs = state.preferences;
    final countries = _vpn.availableCountries;
    final servers = state.servers;

    final summary = switch (prefs.mode) {
      ProtonSelectionMode.fastest => 'Fastest available server',
      ProtonSelectionMode.country =>
        prefs.country != null ? 'Country: ${prefs.country}' : 'Select a country',
      ProtonSelectionMode.server => () {
          if (prefs.serverId == null) return 'Select a server';
          for (final s in servers) {
            if (s.id == prefs.serverId) {
              return '${s.name} (${s.exitCountry})';
            }
          }
          return prefs.serverId!;
        }(),
    };

    final onlineCountries = {
      for (final s in servers)
        if (s.isOnline && s.exitCountry.trim().isNotEmpty)
          s.exitCountry.trim().toUpperCase(),
    };
    final canChangeServer = state.isConnected &&
        !state.isConnecting &&
        !_switchingServer &&
        !_loadingServers &&
        (servers.isEmpty || onlineCountries.length > 1);

    return _PanelRow(
      title: 'Server',
      subtitle: summary,
      trailing: IconButton(
        tooltip: 'Refresh servers',
        onPressed: _loadingServers ? null : () => _refreshServers(force: true),
        icon: _loadingServers
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(Icons.refresh_rounded, color: VyseColors.textDim),
      ),
      below: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final mode in ProtonSelectionMode.values)
                ChoiceChip(
                  label: Text(switch (mode) {
                    ProtonSelectionMode.fastest => 'Fastest',
                    ProtonSelectionMode.country => 'Country',
                    ProtonSelectionMode.server => 'Server',
                  }),
                  selected: prefs.mode == mode,
                  onSelected: (selected) {
                    if (selected) unawaited(_onModeChanged(mode));
                  },
                  selectedColor: VyseColors.accent.withValues(alpha: .22),
                  side: BorderSide(
                    color: prefs.mode == mode
                        ? VyseColors.accent
                        : VyseColors.stroke,
                  ),
                  labelStyle: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: prefs.mode == mode
                        ? VyseColors.text
                        : VyseColors.textDim,
                  ),
                ),
            ],
          ),
          if (prefs.mode == ProtonSelectionMode.fastest) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Tooltip(
                  message: 'Switch to the fastest server in a different country',
                  child: OutlinedButton.icon(
                    onPressed: canChangeServer ? _changeServer : null,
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
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Switch to the fastest server in a different country',
                    style: TextStyle(fontSize: 12.5, color: VyseColors.textFaint),
                  ),
                ),
              ],
            ),
          ],
          if (prefs.mode == ProtonSelectionMode.country) ...[
            const SizedBox(height: 12),
            if (countries.isEmpty)
              Text(
                'No countries loaded yet. Tap refresh to load servers.',
                style: TextStyle(fontSize: 12.5, color: VyseColors.textFaint),
              )
            else
              DropdownButtonFormField<String>(
                key: ValueKey('vpn-country-${prefs.country}'),
                initialValue: countries.contains(prefs.country)
                    ? prefs.country
                    : countries.first,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: 'Country',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
                dropdownColor: VyseColors.surface,
                items: [
                  for (final code in countries)
                    DropdownMenuItem(value: code, child: Text(code)),
                ],
                onChanged: (code) {
                  if (code != null) {
                    unawaited(
                      _vpn.setSelectionMode(
                        ProtonSelectionMode.country,
                        country: code,
                      ),
                    );
                  }
                },
              ),
          ],
          if (prefs.mode == ProtonSelectionMode.server) ...[
            const SizedBox(height: 12),
            if (servers.isEmpty)
              Text(
                'No servers loaded yet. Tap refresh to load servers.',
                style: TextStyle(fontSize: 12.5, color: VyseColors.textFaint),
              )
            else
              DropdownButtonFormField<String>(
                key: ValueKey('vpn-server-${prefs.serverId}'),
                initialValue: servers.any((s) => s.id == prefs.serverId)
                    ? prefs.serverId
                    : servers.first.id,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: 'Server',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
                dropdownColor: VyseColors.surface,
                items: [
                  for (final s in servers)
                    DropdownMenuItem(
                      value: s.id,
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${s.name} · ${s.exitCountry} (${s.load}%)',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          _TierTag(isPaid: s.tier >= 2),
                        ],
                      ),
                    ),
                ],
                onChanged: (id) {
                  if (id == null) return;
                  final server = servers.firstWhere((s) => s.id == id);
                  unawaited(
                    _vpn.setSelectionMode(
                      ProtonSelectionMode.server,
                      country: server.exitCountry,
                      serverId: server.id,
                    ),
                  );
                },
              ),
          ],
          if (_serverError != null) ...[
            const SizedBox(height: 8),
            Text(
              _serverError!,
              style: const TextStyle(fontSize: 12, color: _vpnError),
            ),
          ],
        ],
      ),
    );
  }
}

class _TierTag extends StatelessWidget {
  const _TierTag({required this.isPaid});

  final bool isPaid;

  @override
  Widget build(BuildContext context) {
    final color = isPaid ? VyseColors.accent : VyseColors.textDim;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        isPaid ? 'Plus' : 'Free',
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _PanelRow extends StatelessWidget {
  const _PanelRow({
    required this.title,
    this.titleTrailing,
    this.subtitle,
    this.subtitleWidget,
    this.leading,
    this.trailing,
    this.below,
  });

  final String title;
  final Widget? titleTrailing;
  final String? subtitle;
  final Widget? subtitleWidget;
  final Widget? leading;
  final Widget? trailing;
  final Widget? below;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (leading != null) ...[leading!, const SizedBox(width: 14)],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (titleTrailing != null) ...[
                          const SizedBox(width: 8),
                          titleTrailing!,
                        ],
                      ],
                    ),
                    if (subtitleWidget != null || subtitle != null) ...[
                      const SizedBox(height: 4),
                      subtitleWidget ??
                          Text(
                            subtitle!,
                            style: TextStyle(
                              fontSize: 13,
                              color: VyseColors.textDim,
                              height: 1.35,
                            ),
                          ),
                    ],
                  ],
                ),
              ),
              if (trailing != null) ...[const SizedBox(width: 16), trailing!],
            ],
          ),
          if (below != null) ...[const SizedBox(height: 14), below!],
        ],
      ),
    );
  }
}

class _ProtonLoginDialog extends StatefulWidget {
  const _ProtonLoginDialog({required this.service});

  final ProtonVpnService service;

  @override
  State<_ProtonLoginDialog> createState() => _ProtonLoginDialogState();
}

class _ProtonLoginDialogState extends State<_ProtonLoginDialog> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _totp = TextEditingController();

  bool _busy = false;
  bool _needsTwoFactor = false;
  String? _error;
  ProtonAuthCaptchaRequired? _captcha;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    _totp.dispose();
    super.dispose();
  }

  Future<void> _submitCredentials() async {
    final username = _email.text.trim();
    final password = _password.text;
    if (_busy || username.isEmpty || password.isEmpty) return;

    final pendingCaptcha = _captcha;
    final hvToken = pendingCaptcha?.humanVerificationToken.trim();
    final hasHvToken = hvToken != null && hvToken.isNotEmpty;
    final hvType = pendingCaptcha == null
        ? null
        : (pendingCaptcha.methods.contains('captcha')
            ? 'captcha'
            : (pendingCaptcha.methods.isNotEmpty
                ? pendingCaptcha.methods.first
                : 'captcha'));

    setState(() {
      _busy = true;
      _error = null;
    });

    try {
      final result = await widget.service.login(
        username: username,
        password: password,
        humanVerificationToken: hasHvToken ? hvToken : null,
        humanVerificationType: hasHvToken ? hvType : null,
      );
      if (!mounted) return;
      switch (result) {
        case ProtonAuthSuccess(:final requiresTwoFactor):
          _captcha = null;
          if (requiresTwoFactor) {
            setState(() {
              _busy = false;
              _needsTwoFactor = true;
            });
          } else {
            Navigator.pop(context, true);
          }
        case ProtonAuthCaptchaRequired():
          setState(() {
            _busy = false;
            _captcha = result;
            if (hasHvToken) {
              _error = 'Verification was not accepted yet. Complete the '
                  'updated link below, then retry sign in.';
            }
          });
        case ProtonAuthFailure(:final message, :final code):
          setState(() {
            _busy = false;
            _captcha = null;
            _error = code == 12087
                ? '$message (CAPTCHA token rejected or expired — sign in again '
                    'to get a fresh verification link.)'
                : message;
          });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _submitTwoFactor() async {
    final code = _totp.text.trim();
    if (_busy || code.isEmpty) return;

    setState(() {
      _busy = true;
      _error = null;
    });

    try {
      await widget.service.submitTwoFactor(code);
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: VyseColors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Text(
        _needsTwoFactor ? 'Two-factor authentication' : 'Sign in to Proton VPN',
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
      ),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!_needsTwoFactor) ...[
              TextField(
                controller: _email,
                autofocus: true,
                enabled: !_busy,
                keyboardType: TextInputType.emailAddress,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Proton email or username',
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _password,
                enabled: !_busy,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'Password'),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _submitCredentials(),
              ),
            ] else ...[
              Text(
                'Enter the 6-digit code from your authenticator app.',
                style: TextStyle(color: VyseColors.textDim, fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _totp,
                autofocus: true,
                enabled: !_busy,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: '2FA code'),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _submitTwoFactor(),
              ),
            ],
            if (_captcha != null) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: VyseColors.accent.withValues(alpha: .1),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: VyseColors.accent.withValues(alpha: .35),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Verification required',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        color: VyseColors.accent,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${_captcha!.message} Open the link below in your '
                      'browser to complete verification, then click '
                      '"Retry sign in" (do not close this dialog).',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: VyseColors.textDim,
                        height: 1.35,
                      ),
                    ),
                    if (_captcha!.webUrl != null &&
                        _captcha!.webUrl!.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      SelectableText(
                        _captcha!.webUrl!,
                        style: TextStyle(
                          fontSize: 12,
                          color: VyseColors.accent,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: const TextStyle(color: _vpnError, fontSize: 13),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: VyseColors.accent,
            foregroundColor: Colors.black,
          ),
          onPressed: _busy
              ? null
              : _needsTwoFactor
                  ? (_totp.text.trim().isEmpty ? null : _submitTwoFactor)
                  : (_email.text.trim().isEmpty || _password.text.isEmpty
                      ? null
                      : _submitCredentials),
          child: Text(
            _busy
                ? 'Working…'
                : _needsTwoFactor
                    ? 'Verify'
                    : _captcha != null
                        ? 'Retry sign in'
                        : 'Sign in',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      ],
    );
  }
}

/// Compact one-click Proton VPN toggle button for the desktop shell.
class ProtonVpnQuickToggle extends StatelessWidget {
  const ProtonVpnQuickToggle({
    super.key,
    this.service,
    this.onOpenSettings,
    this.open = false,
  });

  final ProtonVpnService? service;
  final VoidCallback? onOpenSettings;
  final bool open;

  @override
  Widget build(BuildContext context) {
    final vpn = service ?? ProtonVpnService.instance;
    return ListenableBuilder(
      listenable: vpn,
      builder: (context, _) {
        final state = vpn.state;
        final tooltip = state.isAuthenticated
            ? 'Proton VPN: ${state.statusLabel}'
            : 'Proton VPN: Not signed in (Settings → Playback → Network)';
        final color = state.isAuthenticated
            ? _statusColor(state)
            : VyseColors.textFaint;
        final icon = state.isAuthenticated
            ? _statusIcon(state)
            : Icons.shield_outlined;
        final label = _quickToggleLabel(state);
        final iconWidget = state.isConnecting
            ? Stack(
                alignment: Alignment.center,
                children: [
                  Icon(icon, color: color, size: 22),
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: color,
                    ),
                  ),
                ],
              )
            : Icon(icon, color: color, size: 22);

        void handleTap() {
          if (state.isAuthenticated) {
            unawaited(vpn.toggle());
            return;
          }
          if (onOpenSettings != null) {
            onOpenSettings!();
            return;
          }
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(
              content: Text(
                'Sign in to Proton VPN under Settings → Playback → Network.',
              ),
              duration: Duration(seconds: 3),
            ),
          );
        }

        return Tooltip(
          message: tooltip,
          child: InkWell(
            onTap: handleTap,
            borderRadius: BorderRadius.circular(14),
            child: SizedBox(
              height: 44,
              child: Row(
                children: [
                  SizedBox(
                    width: Layout.railCollapsed,
                    child: Center(child: iconWidget),
                  ),
                  Expanded(
                    child: AnimatedOpacity(
                      opacity: open ? 1 : 0,
                      duration: Duration(milliseconds: open ? 200 : 80),
                      child: Text(
                        label,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.clip,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: color,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Dedicated quick speedtest button for the desktop shell rail.
/// Enabled whether Proton VPN is Off (direct baseline) or On.
class ProtonSpeedtestButton extends StatelessWidget {
  const ProtonSpeedtestButton({
    super.key,
    this.service,
    this.speedtestService,
    this.open = false,
  });

  final ProtonVpnService? service;
  final ProtonSpeedtestService? speedtestService;
  final bool open;

  @override
  Widget build(BuildContext context) {
    final vpn = service ?? ProtonVpnService.instance;
    return ListenableBuilder(
      listenable: vpn,
      builder: (context, _) {
        final state = vpn.state;
        final color = state.isConnected ? _vpnGreen : VyseColors.textDim;
        final tooltip = state.isConnected
            ? 'Speed test (Via Proton)'
            : 'Speed test (Direct baseline)';

        return Tooltip(
          message: tooltip,
          child: InkWell(
            onTap: () => unawaited(
              ProtonSpeedtestDialog.show(
                context,
                speedtestService: speedtestService,
                vpnService: vpn,
              ),
            ),
            borderRadius: BorderRadius.circular(14),
            child: SizedBox(
              height: 44,
              child: Row(
                children: [
                  SizedBox(
                    width: Layout.railCollapsed,
                    child: Center(
                      child: Icon(
                        Icons.speed_rounded,
                        color: color,
                        size: 22,
                      ),
                    ),
                  ),
                  Expanded(
                    child: AnimatedOpacity(
                      opacity: open ? 1 : 0,
                      duration: Duration(milliseconds: open ? 200 : 80),
                      child: Text(
                        'Speed test',
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.clip,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: color,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

String _quickToggleLabel(ProtonVpnState state) {
  if (!state.isAuthenticated) return 'Proton VPN';
  return switch (state.status) {
    ProtonVpnStatus.connected => 'VPN On',
    ProtonVpnStatus.connecting => 'Connecting…',
    ProtonVpnStatus.error => 'VPN Error',
    ProtonVpnStatus.disconnected => 'VPN Off',
  };
}

Color _statusColor(ProtonVpnState state) => switch (state.status) {
      ProtonVpnStatus.connected => _vpnGreen,
      ProtonVpnStatus.connecting => VyseColors.accent,
      ProtonVpnStatus.error => _vpnError,
      ProtonVpnStatus.disconnected => VyseColors.textDim,
    };

IconData _statusIcon(ProtonVpnState state) => switch (state.status) {
      ProtonVpnStatus.connected => Icons.gpp_good_rounded,
      ProtonVpnStatus.connecting => Icons.shield_outlined,
      ProtonVpnStatus.error => Icons.gpp_bad_rounded,
      ProtonVpnStatus.disconnected => Icons.shield_outlined,
    };
