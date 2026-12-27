import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_strings.dart';
import '../../core/chain_home_status.dart';
import '../../core/chain_scope_presentation.dart';
import '../../core/chain_strings.dart';
import '../../core/usque_motion.dart';
import '../../core/usque_theme.dart';
import '../../models/app_models.dart';
import '../../models/openvpn_buff.dart';
import '../../state/app_controller.dart';
import '../chain_exit_summary.dart';
import '../chain_source_icon.dart';
import '../common.dart';
import '../controller_selector.dart';
import '../live_duration.dart';
import 'home_details.dart';
import 'home_endpoint_subscription.dart';
import 'home_scenario.dart';

/// Phone page heading: the brand and the active account, which opens
/// Accounts.
class HomePhoneHeader extends StatelessWidget {
  const HomePhoneHeader({required this.controller, super.key});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Semantics(
          label: 'ZERO',
          header: true,
          excludeSemantics: true,
          child: Text(
            'ZERO',
            style: theme.textTheme.titleLarge?.copyWith(
              letterSpacing: 4,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        const SizedBox(width: UsqueSpace.m),
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: ControllerSelector<(String, String)>(
              controller: controller,
              active: (app) => app.section == AppSection.home,
              selector: (app) => (
                app.strings.accountName(app.activeProfile),
                app.strings.catalogId,
              ),
              builder: (context, view) =>
                  _AccountChip(controller: controller, name: view.$1),
            ),
          ),
        ),
      ],
    );
  }
}

class _AccountChip extends StatelessWidget {
  const _AccountChip({required this.controller, required this.name});

  final AppController controller;
  final String name;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = '${controller.strings.get('active_profile')}: $name';
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: Material(
          key: const ValueKey('home-account-chip'),
          color: theme.brightness == Brightness.dark
              ? const Color(0xCC1C1C20)
              : theme.colorScheme.surfaceContainerHigh,
          shape: StadiumBorder(
            side: BorderSide(color: UsqueTokens.of(context).hairline),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: controller.openAccounts,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 40),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 14, 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      LucideIcons.circleUserRound,
                      size: 18,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: UsqueSpace.xs - 2),
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Phone summary of the chain above the connection control. The ring and
/// headline below already carry the overall status, so this names the path,
/// the chosen exit and the WARP hop only.
class HomeChainSummary extends StatelessWidget {
  const HomeChainSummary({
    required this.controller,
    required this.strings,
    required this.onOpen,
    super.key,
  });
  final AppController controller;
  final AppStrings strings;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) =>
      ControllerSelector<
        ({
          bool show,
          ConnectionPhase phase,
          String chainStage,
          String gateStage,
          String? reportedWarpStage,
        })
      >(
        controller: controller,
        active: (app) => app.section == AppSection.home,
        selector: (app) {
          final snapshot = app.snapshot;
          final homeStatus = ChainHomeStatus.of(
            phase: snapshot.phase,
            chainEnabled: app.activeProfile.chainEnabled,
            chainStage: snapshot.chainExit.stage,
            gateStage: snapshot.vpnGate.stage,
            hasCurrentProfile: snapshot.chainExit.currentProfile != null,
            hasGateServer: snapshot.vpnGate.server != null,
          );
          final scope = ChainScopePresentation.of(
            snapshot,
            app.networkSettings.state?.appliedProfile,
            isAndroid: defaultTargetPlatform == TargetPlatform.android,
          );
          return (
            show: homeStatus.showChainRow || !scope.isEmpty,
            phase: snapshot.phase,
            chainStage: snapshot.chainExit.stage,
            gateStage: snapshot.vpnGate.stage,
            reportedWarpStage:
                snapshot.chainExit.warpStage ?? snapshot.vpnGate.warpStage,
          );
        },
        builder: (context, view) {
          if (!view.show) return const SizedBox.shrink();
          final theme = Theme.of(context);
          final muted = theme.colorScheme.onSurfaceVariant;
          final warpKey = ChainHomeStatus.warpLabelKey(
            phase: view.phase,
            chainStage: view.chainStage,
            gateStage: view.gateStage,
            reportedStage: view.reportedWarpStage,
          );
          return ChainExitSummaryBuilder(
            controller: controller,
            section: AppSection.home,
            builder: (context, chain) => Padding(
              padding: const EdgeInsets.only(bottom: UsqueSpace.l),
              child: Semantics(
                container: true,
                liveRegion: true,
                child: Panel(
                  key: const ValueKey('home-vpn-gate-settings'),
                  onTap: onOpen,
                  padding: const EdgeInsetsDirectional.fromSTEB(20, 18, 16, 18),
                  child: Row(
                    children: [
                      ChainSourceIcon(source: chain.source, size: 20),
                      const SizedBox(width: UsqueSpace.s),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'WARP → ${controller.strings.chainSourceLabel(chain.source)}',
                              style: theme.textTheme.titleSmall,
                            ),
                            if (chain.selection != null) ...[
                              const SizedBox(height: 2),
                              ChainSelectionText(
                                chain,
                                strings: controller.strings,
                                key: const ValueKey('home-chain-selection'),
                                showSource: false,
                                style: theme.textTheme.bodyMedium,
                              ),
                            ],
                            const SizedBox(height: 2),
                            Text(
                              'WARP: ${warpKey == null ? '—' : strings.get(warpKey)}',
                              key: const ValueKey('home-chain-warp-status'),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: UsqueSpace.xs),
                      Icon(LucideIcons.chevronRightDir, size: 18, color: muted),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );
}

typedef _StatusView = ({
  bool scenes,
  String killKey,
  bool alwaysOn,
  bool lockdown,
  bool connected,
  String? transport,
  String? family,
  (bool, bool, bool) outputs,
  bool systemProxy,
});

/// Protection, the session protocol or the outputs a connection will use,
/// and the folded connection details, in one card under the traffic.
class HomeStatusCard extends StatelessWidget {
  const HomeStatusCard({
    required this.controller,
    required this.strings,
    super.key,
  });

  final AppController controller;
  final AppStrings strings;

  @override
  Widget build(BuildContext context) => ControllerSelector<_StatusView>(
    controller: controller,
    active: (app) => app.section == AppSection.home,
    selector: (app) => (
      scenes: app.scenarios.supported,
      killKey: killSwitchStatusKey(
        profile: app.activeProfile,
        snapshot: app.snapshot,
      ),
      alwaysOn: app.snapshot.alwaysOn,
      lockdown: app.snapshot.platformLockdown,
      connected: app.snapshot.isConnected,
      transport: app.snapshot.transport,
      family: app.snapshot.addressFamily,
      outputs: switch (app.activeProfile.frontends) {
        final frontends => (frontends.tunnel, frontends.socks5, frontends.http),
      },
      systemProxy: app.activeProfile.proxy.systemProxy,
    ),
    builder: _build,
  );

  Widget _build(BuildContext context, _StatusView view) {
    final theme = Theme.of(context);
    final (killIcon, killTone) = killSwitchPresentation(view.killKey);
    final protocol = [
      view.transport,
      view.family,
    ].whereType<String>().where((value) => value.isNotEmpty).join(' · ');
    Widget value(String text, {Color? color}) => Text(
      text,
      textAlign: TextAlign.end,
      style: theme.textTheme.titleSmall?.copyWith(color: color),
    );
    final rows = <Widget>[
      ReadoutRow(
        key: const ValueKey('home-kill-switch'),
        label: strings.get('home_kill_switch'),
        leading: Icon(
          killIcon,
          size: 18,
          color: statusToneColor(context, killTone),
        ),
        value: value(
          strings.get(view.killKey),
          color: killTone == StatusTone.neutral
              ? null
              : statusToneColor(context, killTone),
        ),
      ),
      if (view.alwaysOn)
        ReadoutRow(
          label: strings.get('always_on'),
          icon: LucideIcons.shield,
          value: value(strings.get('on')),
        ),
      if (view.lockdown)
        ReadoutRow(
          label: strings.get('lockdown'),
          icon: LucideIcons.shieldBan,
          value: value(strings.get('on')),
        ),
      if (view.connected)
        ReadoutRow(
          key: const ValueKey('home-protocol'),
          label: strings.get('protocol'),
          icon: LucideIcons.activity,
          value: Text(
            protocol.isEmpty ? strings.get('not_available') : protocol,
            textAlign: TextAlign.end,
            style: UsqueTheme.readout(context, size: 14),
          ),
        )
      else
        // Idle and failed sessions both list what the next connection
        // will enable.
        Column(
          key: const ValueKey('home-next-outputs'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              strings.get('home_outputs_retry'),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: UsqueSpace.xs),
            if (!view.outputs.$1 &&
                !view.outputs.$2 &&
                !view.outputs.$3 &&
                !view.systemProxy)
              Text(strings.get('channel_only_warning'))
            else
              Wrap(
                spacing: UsqueSpace.xs,
                runSpacing: UsqueSpace.xs,
                children: [
                  if (view.outputs.$1)
                    _OutputTag(strings.tunnelOutputLabel(theme.platform)),
                  if (view.outputs.$2) const _OutputTag('SOCKS5'),
                  if (view.outputs.$3) const _OutputTag('HTTP'),
                  if (view.systemProxy)
                    _OutputTag(strings.get('home_system_proxy')),
                ],
              ),
          ],
        ),
    ];
    return Panel(
      key: const ValueKey('home-status'),
      padding: EdgeInsetsDirectional.fromSTEB(20, view.scenes ? 8 : 18, 20, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ScenarioHomeLink(controller: controller, compact: true),
          EndpointSubscriptionHomeLink(controller: controller, compact: true),
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const SizedBox(height: UsqueSpace.m),
            rows[i],
          ],
          const SizedBox(height: UsqueSpace.s),
          Divider(height: 1, color: UsqueTokens.of(context).hairline),
          HomeDetails(controller: controller, strings: strings),
        ],
      ),
    );
  }
}

/// A configured output named in a quiet tag.
class _OutputTag extends StatelessWidget {
  const _OutputTag(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(UsqueRadii.chip - 2),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Text(
          label,
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}


/// Always-visible current node / exit card (phone home). Reads only the
/// engine snapshot: connected shows the real exit location + transport,
/// otherwise an honest waiting line. Tapping opens the chain/proxy page.
class HomeCurrentNodeCard extends StatelessWidget {
  const HomeCurrentNodeCard({
    required this.controller,
    required this.strings,
    required this.onOpen,
    super.key,
  });

  final AppController controller;
  final AppStrings strings;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) =>
      ControllerSelector<
        ({bool connected, String location, String? code, String? transport})
      >(
        controller: controller,
        active: (app) => app.section == AppSection.home,
        selector: (app) {
          final s = app.snapshot;
          final loc = s.exit.location.trim();
          return (
            connected: s.isConnected,
            location: loc.isNotEmpty
                ? loc
                : (s.exit.country?.trim().isNotEmpty == true
                      ? s.exit.country!.trim()
                      : strings.get('home_exit_unknown')),
            code: s.exit.countryCode,
            transport: s.transport,
          );
        },
        builder: (context, view) {
          final theme = Theme.of(context);
          final muted = theme.colorScheme.onSurfaceVariant;
          return Padding(
            padding: const EdgeInsets.only(bottom: UsqueSpace.m),
            child: Panel(
              key: const ValueKey('home-current-node'),
              onTap: onOpen,
              padding: const EdgeInsetsDirectional.fromSTEB(22, 18, 18, 18),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primary.withValues(
                        alpha: UsqueTokens.of(context).tint,
                      ),
                      borderRadius: const BorderRadius.all(Radius.circular(13)),
                    ),
                    child: Icon(
                      LucideIcons.globe,
                      size: 19,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  const SizedBox(width: UsqueSpace.s),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          strings.get('home_exit_region'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: muted,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          view.connected
                              ? view.location
                              : strings.get('location_disconnected'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall,
                        ),
                        if (view.connected &&
                            (view.transport?.isNotEmpty ?? false))
                          Text(
                            view.transport!,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: muted,
                            ),
                          ),
                      ],
                    ),
                  ),
                  AnimatedContainer(
                    duration: UsqueMotion.of(context, UsqueMotion.base),
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: view.connected
                          ? theme.colorScheme.primary
                          : muted.withValues(alpha: 0.45),
                      boxShadow: view.connected
                          ? [
                              BoxShadow(
                                color: UsqueTokens.of(
                                  context,
                                ).glow.withValues(alpha: 0.55),
                                blurRadius: 10,
                              ),
                            ]
                          : const [],
                    ),
                  ),
                  const SizedBox(width: UsqueSpace.xs),
                  Icon(LucideIcons.chevronRightDir, size: 18, color: muted),
                ],
              ),
            ),
          );
        },
      );
}

/// Current connection config, shown in the space freed by the smaller
/// connect button. Every row reads the real snapshot/profile/stored Buff
/// settings; unknown values are hidden, never invented.
class HomeConnectionConfigCard extends StatefulWidget {
  const HomeConnectionConfigCard({
    required this.controller,
    required this.strings,
    super.key,
  });
  final AppController controller;
  final AppStrings strings;

  @override
  State<HomeConnectionConfigCard> createState() =>
      _HomeConnectionConfigCardState();
}

class _HomeConnectionConfigCardState extends State<HomeConnectionConfigCard> {
  // Cached: recreating this future in build re-read SharedPreferences (and
  // reset the FutureBuilder) on every selector rebuild. Refresh only when
  // Home becomes the visible section again (e.g. after editing Buff in
  // Settings) — a parent rebuild while offstage must not re-read prefs.
  late Future<OvpnBuffSettings> _buffFuture;
  bool _wasHome = true;

  AppController get controller => widget.controller;
  AppStrings get strings => widget.strings;

  @override
  void initState() {
    super.initState();
    _buffFuture = _loadBuff();
    _wasHome = controller.section == AppSection.home;
    controller.addListener(_sectionChanged);
  }

  void _sectionChanged() {
    final isHome = controller.section == AppSection.home;
    if (isHome && !_wasHome && mounted) {
      setState(() => _buffFuture = _loadBuff());
    }
    _wasHome = isHome;
  }

  @override
  void didUpdateWidget(covariant HomeConnectionConfigCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_sectionChanged);
      controller.addListener(_sectionChanged);
      _wasHome = controller.section == AppSection.home;
      _buffFuture = _loadBuff();
    }
  }

  @override
  void dispose() {
    controller.removeListener(_sectionChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ControllerSelector<
    (
      ConnectionPhase,
      String?,
      String?,
      DateTime?,
      String,
      String?,
      String?,
      String?,
      int?,
      String?,
      String?,
      String?,
      String?,
      EndpointSelection,
      String,
      int,
      String,
      int,
      bool,
      String?,
    )
  >(
    controller: controller,
    active: (app) => app.section == AppSection.home,
    // Rebuild when any displayed real value changes. A record compares by
    // value without allocating a joined string on every notification.
    selector: (app) {
      final s = app.snapshot;
      final p = app.activeProfile;
      return (
        s.phase,
        s.transport,
        s.addressFamily,
        s.connectedAt,
        s.exit.location,
        s.exit.ipv4,
        s.chainExit.currentProfile?.name,
        s.chainExit.currentProfile?.host,
        s.chainExit.currentProfile?.port,
        s.chainExit.currentProfile?.protocol,
        s.chainExit.activeEndpoint,
        s.vpnGate.server?.hostname,
        s.vpnGate.server?.protocol,
        p.endpointSelection,
        p.endpointIpv4,
        p.endpointPort,
        p.dnsIpv4,
        p.mtu,
        p.killSwitch,
        s.killSwitchState,
      );
    },
    builder: (context, _) => FutureBuilder<OvpnBuffSettings>(
      future: _buffFuture,
      builder: (context, buffSnap) =>
          _build(context, buffSnap.data ?? const OvpnBuffSettings()),
    ),
  );

  static Future<OvpnBuffSettings> _loadBuff() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('zero_ovpn_buff');
      if (raw != null) return OvpnBuffSettings.fromJson(jsonDecode(raw));
    } on Object {
      // Fall through to the real default preset （日常稳定）.
    }
    return const OvpnBuffSettings();
  }

  Widget _build(BuildContext context, OvpnBuffSettings buff) {
    final theme = Theme.of(context);
    final s = controller.snapshot;
    final p = controller.activeProfile;
    final chain = s.chainExit.currentProfile;
    final gate = s.vpnGate.server;
    String proto(String? v) => switch (v) {
      'openvpn_tcp' => 'OpenVPN TCP',
      'openvpn_udp' => 'OpenVPN UDP',
      'wireguard' => 'WireGuard',
      'tcp' => 'OpenVPN TCP',
      'udp' => 'OpenVPN UDP',
      _ => v ?? '',
    };
    final transport = [
      if (s.transport?.isNotEmpty ?? false) s.transport!,
      if (chain != null) proto(chain.protocol),
      if (chain == null && gate?.protocol != null) proto(gate!.protocol),
      if (s.addressFamily?.isNotEmpty ?? false) s.addressFamily!,
    ].where((v) => v.isNotEmpty).join(' · ');
    final presetLabel = ovpnBuffPresets
        .where((e) => e.$1 == buff.preset)
        .map((e) => e.$2)
        .firstOrNull;
    final rows = <(String, String)>[
      if (s.isConnected && s.exit.location.isNotEmpty)
        ('出口地区', s.exit.location),
      if (s.isConnected && (s.exit.ipv4?.isNotEmpty ?? false))
        ('出口 IP', s.exit.ipv4!),
      if (chain != null) ('当前节点', '${chain.name} · ${chain.host}:${chain.port}'),
      if (chain == null && gate != null)
        ('当前节点', '${gate.countryName ?? gate.hostname} · ${gate.ip}'),
      if (transport.isNotEmpty) ('传输方式', transport),
      (
        'WARP 端点',
        s.chainExit.activeEndpoint ??
            (p.endpointSelection == EndpointSelection.custom
                ? '${p.endpointIpv4}:${p.endpointPort}'
                : '自动分配'),
      ),
      (
        'DNS',
        chain != null && chain.dns.isNotEmpty
            ? chain.dns.join(' · ')
            : p.dnsIpv4,
      ),
      ('MTU', chain?.mtu != null ? '${chain!.mtu}' : 'WARP ${p.mtu} · OpenVPN ${buff.mtu}'),
      if (presetLabel != null)
        ('OpenVPN 预设', '$presetLabel · ${buff.mode == 'warp' ? 'WARP→OpenVPN' : '直连'}'),
      (
        'Kill Switch',
        strings.get(killSwitchStatusKey(profile: p, snapshot: s)),
      ),
    ];
    return Panel(
      key: const ValueKey('home-connection-config'),
      padding: const EdgeInsetsDirectional.fromSTEB(24, 20, 24, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '当前连接配置',
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: UsqueSpace.s),
          for (final (label, value) in rows) ...[
            ReadoutRow(
              label: label,
              value: Text(
                  value,
                  textAlign: TextAlign.end,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall,
                ),
            ),
            const SizedBox(height: UsqueSpace.s),
          ],
          if (s.connectedAt != null)
            ReadoutRow(
              label: strings.get('duration'),
              value: LiveDuration(
                since: s.connectedAt,
                style: UsqueTheme.readout(context, size: 14),
              ),
            ),
        ],
      ),
    );
  }
}
