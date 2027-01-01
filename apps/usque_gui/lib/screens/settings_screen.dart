import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../core/usque_theme.dart';
import '../models/app_models.dart';
import '../models/network_settings.dart';
import '../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/zero_tools_section.dart';
import 'about_screen.dart';
import 'advanced_settings_screen.dart';
import 'diagnostics_screen.dart';
import 'error_center_screen.dart';
import 'openvpn_buff_screen.dart';
import 'geo_direct_settings_screen.dart';
import 'network_quality_screen.dart';
import 'per_app_proxy_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({required this.controller, super.key});

  final AppController controller;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _savingKillSwitch = false;
  AppController get controller => widget.controller;

  Future<void> _savePreference(Future<bool> result) async {
    if (await result || !mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(controller.strings.get('operation_failed'))),
      );
  }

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
              spacing: 14,
              children: <Widget>[
                ContentGroup(
                  title: strings.get('connection_protection_group'),
                  children: [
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
                          strings.get('kill_switch_help_android'),
                        ),
                        value: controller.activeProfile.killSwitch,
                        onChanged:
                            _savingKillSwitch ||
                                controller.networkShortcutsLocked
                            ? null
                            : _setKillSwitch,
                      ),
                    ),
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
                    LinkRow(
                        icon: LucideIcons.layers3,
                        title: strings.get('per_app_proxy'),
                        subtitle: switch (controller.perAppProxy.mode) {
                                PerAppMode.off => strings.get(
                                  'per_app_proxy_off',
                                ),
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
                          onChanged: (value) =>
                              _savePreference(controller.setTheme(value)),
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
                          onChanged: (value) =>
                              _savePreference(controller.setLocale(value)),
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
                        subtitle: Text(
                          strings.get('start_on_boot_android'),
                        ),
                        value: controller.startOnBoot,
                        onChanged: controller.setStartOnBoot,
                      ),
                    ),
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
                    ContentSection(
                      padding: RowInsets.tile,
                      child: ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(LucideIcons.info),
                        title: Text(strings.get('app_version')),
                      ),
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
    final theme = Theme.of(context);
    final faint = theme.colorScheme.outline;
    // Preview credits: numbered rows, then capsules （ゼロ inverted).
    return Semantics(
      label: '制作人：${_names.join('、')}，${_capsules.join('、')}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            for (int i = 0; i < _names.length; i++)
              Container(
                padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 2),
                decoration: BoxDecoration(
                  border: i == _names.length - 1
                      ? null
                      : Border(
                          bottom: BorderSide(
                            color: UsqueTokens.of(context).hairline,
                          ),
                        ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: <Widget>[
                    Text(
                      '0${i + 1}',
                      style: TextStyle(
                        fontSize: 12,
                        color: faint,
                        letterSpacing: 1,
                        fontFeatures: UsqueTheme.tabularFigures,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Text(
                      _names[i],
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 3,
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 9,
              runSpacing: 9,
              children: <Widget>[
                for (int i = 0; i < _capsules.length; i++)
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: i == 0
                          ? theme.colorScheme.primary
                          : theme.colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: UsqueTokens.of(context).hairline,
                      ),
                      boxShadow: i == 0
                          ? <BoxShadow>[
                              BoxShadow(
                                color: UsqueTokens.of(
                                  context,
                                ).glow.withValues(alpha: 0.4),
                                blurRadius: 18,
                              ),
                            ]
                          : null,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 8,
                      ),
                      child: Text(
                        _capsules[i],
                        style: TextStyle(
                          fontSize: 15,
                          letterSpacing: 2,
                          fontWeight: i == 0
                              ? FontWeight.w700
                              : FontWeight.w400,
                          color: i == 0
                              ? theme.colorScheme.onPrimary
                              : theme.colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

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
