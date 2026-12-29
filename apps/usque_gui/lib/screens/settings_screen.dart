import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../core/usque_theme.dart';
import '../models/app_models.dart';
import '../models/network_settings.dart';
import '../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/controller_selector.dart';
import '../widgets/external_link.dart';
import '../widgets/linux_service_section.dart';
import '../widgets/macos_service_section.dart';
import '../widgets/usque_dialog.dart';
import '../widgets/zero_tools_section.dart';
import 'about_screen.dart';
import 'advanced_settings_screen.dart';
import 'diagnostics_screen.dart';
import 'error_center_screen.dart';
import 'openvpn_buff_screen.dart';
import 'geo_direct_settings_screen.dart';
import 'network_quality_screen.dart';
import 'per_app_proxy_screen.dart';
import 'professional_center_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({required this.controller, super.key});

  final AppController controller;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _savingKillSwitch = false;
  AppController get controller => widget.controller;

  Future<void> _setKillSwitch(bool value) async {
    if (_savingKillSwitch || controller.networkShortcutsLocked) return;
    setState(() => _savingKillSwitch = true);
    try {
      await controller.saveNetwork(
        controller.activeProfile.copyWith(killSwitch: value),
        changedFields: const ['kill_switch'],
      );
    } finally {
      if (mounted) setState(() => _savingKillSwitch = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = controller.strings;
    final bool android = defaultTargetPlatform == TargetPlatform.android;
    final bool desktop =
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux ||
        defaultTargetPlatform == TargetPlatform.macOS;
    return PageFrame(
      title: strings.get('settings'),
      contentWidth: 880,
      subtitle: strings.get('settings_subtitle'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          BannerSlot(
            child: controller.lastError == null
                ? null
                : WarningBanner(
                    title: strings.get('error_generic'),
                    message: controller.lastError!,
                    danger: true,
                    onDismiss: controller.clearError,
                  ),
          ),
          BannerSlot(
            child: controller.lastNotice == null
                ? null
                : WarningBanner(
                    title: strings.get('notice'),
                    message: controller.lastNotice!,
                    onDismiss: controller.clearNotice,
                  ),
          ),
          BannerSlot(child: _networkSettingsProblem(controller)),
          RowTileTheme(
            child: PanelStack(
              spacing: 24,
              children: <Widget>[
                ContentGroup(
                  title: strings.get('connection_protection_group'),
                  children: [
                    if (controller.supportsMacosServiceMaintenance)
                      MacosServiceSection(controller: controller),
                    if (controller.supportsLinuxServiceMaintenance)
                      LinuxServiceSection(controller: controller),
                    ContentSection(
                      padding: RowInsets.tile,
                      child: SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        secondary: const Icon(LucideIcons.zap),
                        title: Text(strings.get('auto_connect')),
                        value: controller.activeProfile.autoConnect,
                        onChanged: (value) => controller.updateNetwork(
                          controller.activeProfile.copyWith(autoConnect: value),
                          changedFields: const ['auto_connect'],
                        ),
                      ),
                    ),
                    ContentSection(
                      padding: RowInsets.tile,
                      child: SwitchListTile(
                        key: const ValueKey('settings-kill-switch-row'),
                        contentPadding: EdgeInsets.zero,
                        secondary: const Icon(LucideIcons.shieldCheck),
                        title: Text(strings.get('kill_switch')),
                        subtitle: Text(
                          strings.get(
                            android
                                ? 'kill_switch_help_android'
                                : defaultTargetPlatform ==
                                          TargetPlatform.macOS &&
                                      !controller.tunnelOutputSupported
                                ? 'macos_kill_switch_unavailable'
                                : 'kill_switch_help',
                          ),
                        ),
                        value: controller.activeProfile.killSwitch,
                        onChanged:
                            _savingKillSwitch ||
                                controller.networkShortcutsLocked
                            ? null
                            : _setKillSwitch,
                      ),
                    ),
                    if (android)
                      LinkRow(
                        icon: LucideIcons.shield,
                        title: strings.get('always_on_vpn'),
                        subtitle: strings.get('always_on_vpn_help'),
                        onTap: controller.openAlwaysOnVpnSettings,
                      ),
                    LinkRow(
                      icon: LucideIcons.slidersHorizontal,
                      title: strings.get('advanced'),
                      subtitle: strings.get('advanced_subtitle'),
                      onTap: () => _open(
                        context,
                        AdvancedSettingsScreen(controller: controller),
                      ),
                    ),
                  ],
                ),
                ContentGroup(
                  title: strings.get('proxy_routing_group'),
                  children: [
                    LinkRow(
                      icon: LucideIcons.route,
                      title: strings.get('geo_direct'),
                      subtitle: _bypassSummary(controller),
                      onTap: () => _open(
                        context,
                        GeoDirectSettingsScreen(controller: controller),
                      ),
                    ),
                    if (android)
                      LinkRow(
                        icon: LucideIcons.layers3,
                        title: strings.get('per_app_proxy'),
                        subtitle: switch (controller.perAppProxy.mode) {
                          PerAppMode.off => strings.get('per_app_proxy_off'),
                          PerAppMode.include =>
                            strings
                                .get('per_app_proxy_on')
                                .replaceAll(
                                  '{count}',
                                  '${controller.perAppProxy.packageNames.length}',
                                ),
                          PerAppMode.exclude =>
                            strings
                                .get('per_app_bypass_on')
                                .replaceAll(
                                  '{count}',
                                  '${controller.perAppProxy.bypassPackageNames.length}',
                                ),
                        },
                        onTap: () => _open(
                          context,
                          PerAppProxyScreen(controller: controller),
                        ),
                      ),
                  ],
                ),
                ContentGroup(
                  title: strings.get('tools_group'),
                  children: [
                    LinkRow(
                      icon: LucideIcons.sparkles,
                      title: '专业中心',
                      subtitle: '实测传输/WARP/OpenVPN 值 · 健康 · 故障转移 · 路由测试 · DNS',
                      onTap: () => _open(
                        context,
                        ProfessionalCenterScreen(controller: controller),
                      ),
                    ),
                    if (controller.engineCapabilities?.networkQuality ?? false)
                      LinkRow(
                        icon: LucideIcons.gauge,
                        title: strings.get('network_quality'),
                        subtitle: strings.get('nq_subtitle'),
                        onTap: () => _open(
                          context,
                          NetworkQualityScreen(controller: controller),
                        ),
                      ),
                    LinkRow(
                      icon: LucideIcons.activity,
                      title: strings.get('diagnostics'),
                      subtitle: strings.get('diagnostics_subtitle'),
                      onTap: () => _open(
                        context,
                        DiagnosticsScreen(controller: controller),
                      ),
                    ),
                    LinkRow(
                      icon: LucideIcons.waypoints,
                      title: 'OpenVPN 优化（Buff）',
                      subtitle: 'WARP→OpenVPN / 直连 OpenVPN，TCP·UDP 优化开关',
                      onTap: () => _open(
                        context,
                        OpenVpnBuffScreen(controller: controller),
                      ),
                    ),
                    ZeroToolsSection(controller: controller),
                    LinkRow(
                      icon: LucideIcons.wrench,
                      title: '错误中心（一键修复/教程）',
                      subtitle: '常见问题原因、一键修复与分步教程',
                      onTap: () => _open(
                        context,
                        ErrorCenterScreen(controller: controller),
                      ),
                    ),
                  ],
                ),
                ContentGroup(
                  title: strings.get('application_group'),
                  children: [
                    ContentSection(
                      padding: RowInsets.row,
                      child: _SettingRow(
                        icon: LucideIcons.sunMoon,
                        title: strings.get('theme'),
                        control: _Picker<ThemePreference>(
                          semanticLabel: strings.get('theme'),
                          value: controller.themePreference,
                          values: ThemePreference.values,
                          onChanged: controller.setTheme,
                          labelOf: (value) => strings.get(switch (value) {
                            ThemePreference.system => 'theme_system',
                            ThemePreference.light => 'theme_light',
                            ThemePreference.dark => 'theme_dark',
                          }),
                        ),
                      ),
                    ),
                    ContentSection(
                      padding: RowInsets.row,
                      child: _SettingRow(
                        icon: LucideIcons.languages,
                        title: strings.get('language'),
                        control: _Picker<LocalePreference>(
                          semanticLabel: strings.get('language'),
                          value: controller.localePreference,
                          values: LocalePreference.pickerOrder,
                          onChanged: controller.setLocale,
                          labelOf: (value) =>
                              strings.get(value.languageLabelKey),
                        ),
                      ),
                    ),
                    ContentSection(
                      padding: RowInsets.tile,
                      child: SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        secondary: const Icon(LucideIcons.power),
                        title: Text(strings.get('start_on_boot')),
                        subtitle: android
                            ? Text(strings.get('start_on_boot_android'))
                            : null,
                        value: controller.startOnBoot,
                        onChanged: controller.setStartOnBoot,
                      ),
                    ),
                    if (android)
                      ContentSection(
                        padding: RowInsets.tile,
                        children: [
                          SwitchListTile(
                            key: const ValueKey('settings-hide-recents'),
                            contentPadding: EdgeInsets.zero,
                            secondary: const Icon(LucideIcons.layers3),
                            title: Text(strings.get('hide_from_recents')),
                            subtitle: Text(
                              controller.recentsSettingsError
                                  ? strings.get('hide_recents_failed')
                                  : !controller.hideFromRecentsKnown
                                  ? strings.get('hide_recents_loading')
                                  : strings.get('hide_from_recents_help'),
                            ),
                            value: controller.hideFromRecents,
                            onChanged: controller.canSetHideFromRecents
                                ? controller.setHideFromRecents
                                : null,
                          ),
                          if (controller.recentsSettingsError)
                            Align(
                              alignment: AlignmentDirectional.centerEnd,
                              child: TextButton(
                                key: const ValueKey('settings-recents-retry'),
                                onPressed: controller.canRefreshRecents
                                    ? controller.refreshHideFromRecents
                                    : null,
                                child: Text(strings.get('retry')),
                              ),
                            ),
                        ],
                      ),
                    if (desktop)
                      ContentSection(
                        padding: RowInsets.tile,
                        child: SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          secondary: const Icon(LucideIcons.panelTopClose),
                          title: Text(strings.get('close_to_tray')),
                          subtitle: controller.trayAvailable
                              ? null
                              : Text(strings.get('linux_tray_unavailable')),
                          value: controller.closeToTray,
                          onChanged: controller.trayAvailable
                              ? controller.setCloseToTray
                              : null,
                        ),
                      ),
                    if (android)
                      LinkRow(
                        icon: LucideIcons.panelTop,
                        title: strings.get('add_quick_settings_tile'),
                        subtitle: strings.get('add_quick_settings_tile_help'),
                        onTap: controller.requestAddQuickSettingsTile,
                      ),
                    ContentSection(
                      padding: RowInsets.tile.copyWith(bottom: 12),
                      children: <Widget>[
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          secondary: const Icon(LucideIcons.bell),
                          title: Text(strings.get('check_updates')),
                          subtitle: Text(
                            strings.get('update_startup_description'),
                          ),
                          value: controller.updateChecksEnabled,
                          onChanged: controller.setUpdateChecks,
                        ),
                        const SizedBox(height: 6),
                        _UpdateActions(controller: controller),
                      ],
                    ),
                    LinkRow(
                      key: const ValueKey('settings-about'),
                      icon: LucideIcons.info,
                      title: MaterialLocalizations.of(
                        context,
                      ).aboutListTileTitle('ZERO'),
                      onTap: () =>
                          _open(context, AboutScreen(controller: controller)),
                    ),
                  ],
                ),
                const ContentGroup(
                  title: '制作人',
                  children: <Widget>[_ProducerCredits()],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Editorial credits card: numbered names over a hairline, then the four
/// katakana names as glass capsules (the first inverted). Monochrome only,
/// matching the OLED black / white micro-glow design language.
class _ProducerCredits extends StatelessWidget {
  const _ProducerCredits();

  static const List<String> _names = <String>['贯傲硕', '白周梓', '白洛伊'];
  static const List<String> _capsules = <String>['ゼロ', 'ロイ', 'なな', 'へき'];

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final UsqueTokens tokens = UsqueTokens.of(context);
    final Color muted = theme.colorScheme.onSurfaceVariant;
    return Semantics(
      label: '制作人：${_names.join('、')}，${_capsules.join('、')}',
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(UsqueRadii.card - 6),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: <Color>[
              tokens.brandSoft.withValues(alpha: 0.55),
              tokens.brandSoft.withValues(alpha: 0.08),
            ],
          ),
          border: Border.all(color: tokens.hairline),
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: tokens.glow.withValues(alpha: 0.10),
              blurRadius: 24,
              spreadRadius: -6,
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 20, 22, 22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Text(
                    'CREDITS',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: muted,
                      letterSpacing: 3.2,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(child: Divider(height: 1, color: tokens.hairline)),
                  const SizedBox(width: 14),
                  Text(
                    'ZERO',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: muted,
                      letterSpacing: 3.2,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              LayoutBuilder(
                builder: (context, constraints) {
                  Widget nameCell(int index, {required bool divided}) {
                    return DecoratedBox(
                      decoration: BoxDecoration(
                        border: divided
                            ? Border(
                                left: BorderSide(color: tokens.hairline),
                              )
                            : null,
                      ),
                      child: Padding(
                        padding: EdgeInsetsDirectional.only(
                          start: divided ? 18 : 0,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              '0${index + 1}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: muted,
                                letterSpacing: 1.6,
                                fontFeatures: UsqueTheme.tabularFigures,
                              ),
                            ),
                            const SizedBox(height: 7),
                            Text(
                              _names[index],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontSize: 21,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 2.5,
                                height: 1.15,
                              ),
                            ),
                            const SizedBox(height: 10),
                            Container(
                              width: 18,
                              height: 2,
                              decoration: BoxDecoration(
                                color: tokens.brand,
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }

                  if (constraints.maxWidth < 330 ||
                      MediaQuery.textScalerOf(context).scale(21) > 30) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        for (int i = 0; i < _names.length; i++) ...<Widget>[
                          if (i != 0) const SizedBox(height: 18),
                          nameCell(i, divided: false),
                        ],
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      for (int i = 0; i < _names.length; i++)
                        Expanded(child: nameCell(i, divided: i != 0)),
                    ],
                  );
                },
              ),
              const SizedBox(height: 22),
              Divider(height: 1, color: tokens.hairline),
              const SizedBox(height: 18),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: <Widget>[
                  for (int i = 0; i < _capsules.length; i++)
                    _ProducerCapsule(label: _capsules[i], filled: i == 0),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProducerCapsule extends StatelessWidget {
  const _ProducerCapsule({required this.label, required this.filled});

  final String label;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final UsqueTokens tokens = UsqueTokens.of(context);
    final Color foreground = filled
        ? theme.colorScheme.onPrimary
        : theme.colorScheme.onSurface;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: filled
            ? tokens.brand
            : tokens.brandSoft.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(UsqueRadii.pill),
        border: Border.all(
          color: filled ? tokens.brand : tokens.hairlineStrong,
        ),
        boxShadow: filled
            ? <BoxShadow>[
                BoxShadow(
                  color: tokens.glow.withValues(alpha: 0.22),
                  blurRadius: 16,
                  spreadRadius: -4,
                ),
              ]
            : null,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 17, vertical: 9),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                color: foreground.withValues(alpha: filled ? 0.9 : 0.55),
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 9),
            Text(
              label,
              style: theme.textTheme.titleSmall?.copyWith(
                color: foreground,
                fontSize: 15,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.8,
                height: 1.1,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final RegExp _leadingV = RegExp(r'^v');

void _open(BuildContext context, Widget page) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

String _bypassSummary(AppController controller) {
  final profile = controller.activeProfile;
  return controller.strings
      .get('bypass_summary')
      .replaceAll('{countries}', '${profile.geoDirectCountries.length}')
      .replaceAll(
        '{targets}',
        '${profile.routing.rules.length + profile.bypassCidrs.length + profile.bypassDomains.length}',
      );
}

/// Settings has no apply bar of its own, so only a network-settings problem
/// that still needs attention is surfaced here. Success results stay with the
/// page that made the change.
Widget? _networkSettingsProblem(AppController controller) {
  final settings = controller.networkSettings;
  final status = settings.state?.status;
  final failed =
      settings.saveError != null || status == NetworkSettingsApplyStatus.failed;
  final message = controller.networkSettingsMessage;
  if (message == null ||
      !(failed ||
          settings.unconfirmed ||
          status == NetworkSettingsApplyStatus.unknown)) {
    return null;
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      Semantics(
        liveRegion: true,
        child: WarningBanner(title: null, message: message, danger: failed),
      ),
      if (settings.canRefresh) ...<Widget>[
        const SizedBox(height: 8),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: OutlinedButton(
            onPressed: settings.refreshing
                ? null
                : () => settings.refresh(requireRuntime: true),
            child: Text(controller.strings.get('settings_refresh')),
          ),
        ),
      ] else if (controller.networkSettingsCanReconnect) ...<Widget>[
        const SizedBox(height: 8),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: OutlinedButton(
            onPressed: controller.retry,
            child: Text(controller.strings.get('settings_reconnect')),
          ),
        ),
      ],
    ],
  );
}

class _UpdateActions extends StatelessWidget {
  const _UpdateActions({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) =>
      ControllerSelector<Object?>(
        controller: controller,
        active: (controller) =>
            controller.section == AppSection.settings,
        // Every field _build reads, as primitives: phase/result changes
        // with unchanged byte counts previously left stale actions when
        // the parent page selector deduped the same notification.
        selector: (controller) => (
          controller.strings.catalogId,
          controller.updateDownloadedBytes,
          controller.updateTotalBytes,
          controller.busy,
          controller.updateOperationActive,
          controller.updatePhase,
          controller.updateError,
          controller.downloadedUpdatePath,
          controller.updateResult?.available,
          controller.updateResult?.version,
          controller.updateResult?.releaseUrl,
          controller.updateResult?.package?.variant,
          controller.updateResult?.package?.size,
          controller.updateResult?.package?.platform,
        ),
        builder: (context, _) => _build(context),
      );

  Widget _build(BuildContext context) {
    final strings = controller.strings;
    final UpdateCheckResult? update = controller.updateResult;
    final UpdatePackage? package = update?.package;
    final bool offerRelease =
        update != null &&
        update.available &&
        (update.releaseUrl?.isNotEmpty ?? false);
    final bool canDownload =
        update?.available == true &&
        package != null &&
        (controller.updatePhase == UpdateOperationPhase.available ||
            controller.updatePhase == UpdateOperationPhase.failed);
    final bool canInstall =
        controller.updatePhase == UpdateOperationPhase.ready &&
        controller.downloadedUpdatePath != null;
    final String? statusKey = switch (controller.updatePhase) {
      UpdateOperationPhase.checking => 'update_checking',
      UpdateOperationPhase.downloading => 'update_downloading',
      UpdateOperationPhase.verifying => 'update_verifying',
      UpdateOperationPhase.ready => 'update_ready',
      UpdateOperationPhase.installing => 'update_installing',
      _ => null,
    };
    final bool showProgress =
        controller.updatePhase == UpdateOperationPhase.downloading ||
        controller.updatePhase == UpdateOperationPhase.verifying;
    final Widget actions = Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.end,
      children: <Widget>[
        OutlinedButton.icon(
          onPressed: controller.busy || controller.updateOperationActive
              ? null
              : controller.checkForUpdates,
          icon: const Icon(LucideIcons.refreshCw),
          label: Text(strings.get('check_now')),
        ),
        if (canDownload)
          FilledButton.icon(
            onPressed: controller.downloadUpdate,
            icon: const Icon(LucideIcons.download),
            label: Text(
              controller.updatePhase == UpdateOperationPhase.failed
                  ? strings.get('retry')
                  : strings.get('download'),
            ),
          ),
        if (controller.updatePhase == UpdateOperationPhase.downloading)
          OutlinedButton.icon(
            onPressed: controller.cancelUpdateDownload,
            icon: const Icon(LucideIcons.x),
            label: Text(strings.get('cancel')),
          ),
        if (canInstall)
          FilledButton.icon(
            onPressed: () => _confirmInstall(context),
            icon: const Icon(LucideIcons.rotateCw),
            label: Text(
              package?.platform == 'android'
                  ? strings.get('update_install_android')
                  : strings.get('update_restart_install'),
            ),
          ),
        if (offerRelease)
          FilledButton.tonalIcon(
            onPressed: () =>
                openExternalLink(context, strings, update.releaseUrl!),
            icon: const Icon(LucideIcons.externalLink),
            label: Text(strings.get('open_release')),
          ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (update?.available == true) ...<Widget>[
          Row(
            children: <Widget>[
              Icon(
                LucideIcons.packageCheck,
                size: 20,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  <String>[
                    'v${(update?.version ?? '').replaceFirst(_leadingV, '')}',
                    if (package != null) package.variant,
                    if (package != null) _formatUpdateBytes(package.size),
                  ].join('  •  '),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ],
          ),
          if (package == null) ...<Widget>[
            const SizedBox(height: 10),
            WarningBanner(
              title: strings.get('updates'),
              message: strings.get('update_package_unavailable'),
            ),
          ],
          const SizedBox(height: 12),
        ],
        if (statusKey != null) ...<Widget>[
          Text(
            strings.get(statusKey),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (showProgress) ...<Widget>[
          Semantics(
            label: strings.get(statusKey ?? 'update_downloading'),
            value: controller.updateProgress == null
                ? null
                : '${(controller.updateProgress! * 100).round()}%',
            child: LinearProgressIndicator(
              value: controller.updatePhase == UpdateOperationPhase.downloading
                  ? controller.updateProgress
                  : null,
            ),
          ),
          if (controller.updatePhase ==
              UpdateOperationPhase.downloading) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              '${_formatUpdateBytes(controller.updateDownloadedBytes)} / '
              '${_formatUpdateBytes(controller.updateTotalBytes)}',
              textAlign: TextAlign.end,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 12),
        ],
        if (controller.updateError case final message?) ...<Widget>[
          WarningBanner(
            title: strings.get('error_generic'),
            message: message,
            danger: true,
          ),
          const SizedBox(height: 12),
        ],
        LayoutBuilder(
          builder: (context, constraints) {
            // The installed version sits in the switch's text column, so the
            // update actions always read against what is running now.
            final version = Padding(
              padding: const EdgeInsetsDirectional.only(
                start: RowInsets.textIndent,
              ),
              child: Text(
                strings.get('app_version'),
                key: const ValueKey('settings-app-version'),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontFeatures: UsqueTheme.tabularFigures,
                ),
              ),
            );
            if (constraints.maxWidth < 280 ||
                MediaQuery.textScalerOf(context).scale(14) > 21) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[version, const SizedBox(height: 8), actions],
              );
            }
            return Row(
              children: <Widget>[
                Expanded(child: version),
                const SizedBox(width: 16),
                Expanded(child: actions),
              ],
            );
          },
        ),
      ],
    );
  }

  Future<void> _confirmInstall(BuildContext context) async {
    final strings = controller.strings;
    final package = controller.updateResult?.package;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => UsqueDialog(
        icon: LucideIcons.refreshCw,
        title: strings.get('update_confirm_title'),
        width: 430,
        content: Text(strings.get('update_confirm_body')),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(strings.get('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              package?.platform == 'android'
                  ? strings.get('update_install_android')
                  : strings.get('update_restart_install'),
            ),
          ),
        ],
      ),
    );
    if (confirmed ?? false) await controller.installDownloadedUpdate();
  }
}

String _formatUpdateBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
}

class _SettingRow extends StatelessWidget {
  const _SettingRow({
    required this.icon,
    required this.title,
    required this.control,
  });

  final IconData icon;
  final String title;
  final Widget control;

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    // The same icon size, gap and title style as the neighbouring list rows.
    Widget label() => Row(
      children: <Widget>[
        Icon(
          icon,
          size: 20,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(title, style: Theme.of(context).textTheme.titleMedium),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 520 || textScale > 1.3) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[label(), const SizedBox(height: 10), control],
          );
        }
        return Row(
          children: <Widget>[
            Expanded(child: label()),
            const SizedBox(width: 12),
            SizedBox(
              width: constraints.maxWidth < 680
                  ? constraints.maxWidth * 0.48
                  : 320,
              child: control,
            ),
          ],
        );
      },
    );
  }
}

/// Enum picker drawn as a bordered control rather than Material's underlined
/// dropdown, so it matches the text fields elsewhere in the app.
class _Picker<T> extends StatelessWidget {
  const _Picker({
    required this.semanticLabel,
    required this.value,
    required this.values,
    required this.labelOf,
    required this.onChanged,
  });

  final String semanticLabel;
  final T value;
  final List<T> values;
  final String Function(T value) labelOf;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool touchPlatform = theme.platform == TargetPlatform.android;
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: touchPlatform ? 48 : 0),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(UsqueRadii.control),
          border: Border.all(color: UsqueTokens.of(context).hairline),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: DropdownButtonHideUnderline(
            child: Semantics(
              label: semanticLabel,
              child: DropdownButton<T>(
                value: value,
                isExpanded: true,
                isDense: true,
                borderRadius: BorderRadius.circular(UsqueRadii.control),
                icon: const Padding(
                  padding: EdgeInsetsDirectional.only(start: 6),
                  child: Icon(LucideIcons.chevronDown, size: 16),
                ),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurface,
                ),
                padding: const EdgeInsets.symmetric(vertical: 11),
                onChanged: (next) {
                  if (next != null) {
                    onChanged(next);
                  }
                },
                items: values
                    .map(
                      (item) => DropdownMenuItem<T>(
                        value: item,
                        child: Text(
                          labelOf(item),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    )
                    .toList(growable: false),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
