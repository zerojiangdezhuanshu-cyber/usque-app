import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/openvpn_buff.dart';
import '../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/usque_dialog.dart';
import 'advanced_settings_screen.dart';
import 'diagnostics_screen.dart';
import 'openvpn_buff_screen.dart';

/// 错误中心：常见问题中文原因 + 一键修复（能真执行的才给按钮）+ 分步教程。
///
/// 一键动作按 [ErrorGuide.fixActionId] 真实执行：清缓存只清缓存类键与
/// 临时目录 mono 缓存文件，不动账号/订阅/设置；其余跳转现有页面或给教程。
class ErrorCenterScreen extends StatefulWidget {
  const ErrorCenterScreen({required this.controller, super.key});

  final AppController controller;

  @override
  State<ErrorCenterScreen> createState() => _ErrorCenterScreenState();
}

class _ErrorCenterScreenState extends State<ErrorCenterScreen> {
  String? _notice;
  bool _clearing = false;

  AppController get controller => widget.controller;

  void _open(Widget page) {
    unawaited(
      Navigator.of(
        context,
      ).push(MaterialPageRoute<void>(builder: (_) => page)),
    );
  }

  Future<void> _runFix(ErrorGuide guide) async {
    switch (guide.fixActionId) {
      case ErrorFixAction.clearCache:
        await _confirmClearCache();
      case ErrorFixAction.openDiagnostics:
        openDiagnostics(context, controller);
      case ErrorFixAction.openOpenVpn:
        _open(OpenVpnBuffScreen(controller: controller));
      case ErrorFixAction.openAdvanced:
        _open(AdvancedSettingsScreen(controller: controller));
      default:
        await _showTutorial(guide);
    }
  }

  Future<void> _showTutorial(ErrorGuide guide) async {
    await showDialog<void>(
      context: context,
      builder: (context) => UsqueDialog(
        icon: LucideIcons.bookOpen,
        title: guide.title,
        width: 520,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(guide.cause),
            const SizedBox(height: 16),
            for (var index = 0; index < guide.steps.length; index++)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '${index + 1}.',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(width: 8),
                    Expanded(child: Text(guide.steps[index])),
                  ],
                ),
              ),
          ],
        ),
        actions: <Widget>[
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmClearCache() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => UsqueDialog(
        icon: LucideIcons.trash2,
        title: '只清缓存？',
        width: 460,
        content: const Text(
          '将只删除：\n'
          '· 本地缓存类记录（检查时间戳等缓存键）\n'
          '· 系统临时目录里的 mono 缓存文件与旧版前置核心临时配置（已移除功能残留）\n\n'
          '不会动：账号、订阅链接与节点、全部设置、诊断记录。\n'
          '清完建议重启 Mono 让缓存重新生成。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('只清缓存'),
          ),
        ],
      ),
    );
    if (confirmed != true || _clearing || !mounted) return;
    setState(() => _clearing = true);
    var removedKeys = 0;
    var removedFiles = 0;
    try {
      final prefs = await SharedPreferences.getInstance();
      // 只清缓存类键：键名含 cache 的，加上已知的检查时间戳缓存键。
      // 账号/设置键一律不动（旧 mono_front_* 订阅数据不再读取）。
      const cacheKeys = <String>{
        'ads_last_checked',
        'ads_next_check',
        'ads_check_failed',
      };
      for (final key in prefs.getKeys().toList()) {
        if (key.toLowerCase().contains('cache') || cacheKeys.contains(key)) {
          if (await prefs.remove(key)) removedKeys++;
        }
      }
      // 临时目录 mono 缓存 + 旧前置核心临时配置残留（含凭据，顺手清掉）。
      final tempDir = Directory.systemTemp;
      await for (final entity in tempDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last.toLowerCase();
        final isMonoCache =
            name.startsWith('mono') &&
            (name.contains('cache') || name == 'mono_front_core.json');
        if (!isMonoCache) continue;
        try {
          await entity.delete();
          removedFiles++;
        } on Object {
          // 被占用删不掉就跳过，结果里如实报实际删除数。
        }
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _clearing = false;
          _notice = '清缓存失败：$error';
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _clearing = false;
      _notice =
          '缓存已清：删除缓存记录 $removedKeys 项、临时文件 $removedFiles 个。'
          '账号/订阅/设置未动，建议重启 Mono。';
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SubPage(
      title: '错误中心（一键修复/教程）',
      backLabel: controller.strings.get('back'),
      subtitle: '先诊断定位，再一键修或按教程分步处理',
      child: PanelStack(
        spacing: 32,
        children: <Widget>[
          if (_notice != null)
            WarningBanner(
              title: '错误中心',
              message: _notice!,
              onDismiss: () => setState(() => _notice = null),
            ),
          ContentGroup(
            title: '完整诊断',
            hint: '标准诊断不发流量、不改设置，先跑一遍看是哪一项出问题。',
            children: <Widget>[
              ContentSection(
                padding: RowInsets.row,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: FilledButton.icon(
                    onPressed: () => openDiagnostics(context, controller),
                    icon: const Icon(LucideIcons.stethoscope, size: 16),
                    label: const Text('运行完整诊断'),
                  ),
                ),
              ),
            ],
          ),
          ContentGroup(
            title: '常见错误',
            children: <Widget>[
              for (final guide in errorGuides)
                ContentSection(
                  padding: RowInsets.row,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Icon(
                          LucideIcons.triangleAlert,
                          size: 20,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            guide.title,
                            style: theme.textTheme.titleMedium,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Padding(
                      padding: const EdgeInsetsDirectional.only(
                        start: RowInsets.textIndent,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            guide.cause,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: <Widget>[
                              if (guide.hasOneTapFix)
                                FilledButton.icon(
                                  onPressed: _clearing
                                      ? null
                                      : () => unawaited(_runFix(guide)),
                                  icon: const Icon(LucideIcons.wrench, size: 16),
                                  label: Text(
                                    guide.fixActionId ==
                                                ErrorFixAction.clearCache &&
                                            _clearing
                                        ? '清理中…'
                                        : guide.fixLabel,
                                  ),
                                ),
                              OutlinedButton.icon(
                                onPressed: () =>
                                    unawaited(_showTutorial(guide)),
                                icon: const Icon(LucideIcons.bookOpen, size: 16),
                                label: const Text('分步教程'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
            ],
          ),
          ContentGroup(
            title: 'DNS 预设速查',
            hint: '在高级设置 DNS 区可直接选预设填入；'
                'DoH/DoT 加密查询，防泄漏优先选 DoH。',
            children: <Widget>[
              for (final preset in dnsPresets)
                if (preset.id != 'custom')
                  ContentSection(
                    padding: RowInsets.row,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          preset.name,
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '明文 ${preset.plainV4} / ${preset.plainV6}\n'
                          'DoH ${preset.dohUrl}\n'
                          'DoT ${preset.dotHost}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
            ],
          ),
        ],
      ),
    );
  }
}
