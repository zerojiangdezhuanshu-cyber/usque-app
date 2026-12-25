import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../state/app_controller.dart';
import 'common.dart';

/// Lean utility rows (audit additions, no new page):
/// copy connection summary, backup/restore ZERO settings via clipboard,
/// clear probe caches. Backup excludes anything secret-looking and the
/// raw .ovpn text (may contain keys) — settings only.
const _backupKeys = <String>[
  'zero_ovpn_buff',
  'zero_warp_buff',
  'zero_warp_best_japan',
  'zero_warp_endpoint_memory',
];
const _cacheKeys = <String>[
  'zero_warp_probe_cache',
  'zero_warp_speed_cache',
  'zero_warp_endpoint_history',
];

class ZeroToolsSection extends StatelessWidget {
  const ZeroToolsSection({required this.controller, super.key});
  final AppController controller;

  void _snack(BuildContext context, String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _copySummary(BuildContext context) async {
    final s = controller.snapshot;
    final exit = s.exit;
    final lines = <String>[
      'ZERO 连接摘要',
      '状态: ${s.phase.name}',
      if (exit.ipv4 != null) '出口IPv4: ${exit.ipv4}',
      if (exit.ipv6 != null) '出口IPv6: ${exit.ipv6}',
      if (exit.country != null)
        '出口地区: ${exit.country}${exit.city == null ? '' : ' · ${exit.city}'}',
      if (s.transport != null) '传输: ${s.transport}',
      if (s.connectedAt != null) '连接于: ${s.connectedAt!.toLocal()}',
      '会话流量: ↓${s.downloadedBytes} B ↑${s.uploadedBytes} B',
      if (s.reconnectCount > 0) '重连: ${s.reconnectCount} 次',
      if (s.vpnGate.server != null)
        'VPN Gate出口: ${s.vpnGate.server!.countryCode ?? ''} ${s.vpnGate.server!.ip}',
    ];
    await Clipboard.setData(ClipboardData(text: lines.join('\n')));
    if (context.mounted) _snack(context, '连接摘要已复制');
  }

  Future<void> _backup(BuildContext context) async {
    final prefs = await SharedPreferences.getInstance();
    final data = <String, Object?>{
      'zero_backup_v1': true,
      for (final key in _backupKeys)
        if (prefs.getString(key) case final value?) key: value,
    };
    await Clipboard.setData(ClipboardData(text: jsonEncode(data)));
    if (context.mounted) {
      _snack(context, '设置备份已复制（${data.length - 1} 项，不含密钥/配置原文）');
    }
  }

  Future<void> _restore(BuildContext context) async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    try {
      final decoded = jsonDecode(clip?.text ?? '');
      if (decoded is! Map || decoded['zero_backup_v1'] != true) {
        throw const FormatException('not a ZERO backup');
      }
      final prefs = await SharedPreferences.getInstance();
      var restored = 0;
      for (final key in _backupKeys) {
        final value = decoded[key];
        if (value is! String) continue;
        // Every backed-up value is itself JSON; refuse to write junk
        // that would only fail later when the Buff page loads it.
        try {
          jsonDecode(value);
        } on Object {
          continue;
        }
        await prefs.setString(key, value);
        restored++;
      }
      if (context.mounted) {
        _snack(context, '已恢复 $restored 项设置，重新打开 Buff 页生效');
      }
    } on Object {
      if (context.mounted) _snack(context, '剪贴板里不是 ZERO 设置备份，未做更改');
    }
  }

  Future<void> _clearCaches(BuildContext context) async {
    final prefs = await SharedPreferences.getInstance();
    for (final key in _cacheKeys) {
      await prefs.remove(key);
    }
    if (context.mounted) _snack(context, '探测/测速缓存已清除，下次重新猎取');
  }

  @override
  Widget build(BuildContext context) => ContentSection(
    padding: RowInsets.row,
    child: Column(
      children: [
        LinkRow(
          icon: LucideIcons.clipboardCopy,
          title: '复制连接摘要',
          subtitle: '出口IP/地区/传输/会话流量，一键复制',
          onTap: () => unawaited(_copySummary(context).catchError((Object _) {})),
        ),
        LinkRow(
          icon: LucideIcons.archive,
          title: '备份设置到剪贴板',
          subtitle: 'Buff/WARP设置JSON，不含密钥与配置原文',
          onTap: () => unawaited(_backup(context).catchError((Object _) {})),
        ),
        LinkRow(
          icon: LucideIcons.archiveRestore,
          title: '从剪贴板恢复设置',
          subtitle: '粘贴备份JSON恢复Buff/WARP设置',
          onTap: () => unawaited(_restore(context).catchError((Object _) {})),
        ),
        LinkRow(
          icon: LucideIcons.eraser,
          title: '清除探测缓存',
          subtitle: '清WARP探测/测速缓存，重新猎取节点',
          onTap: () => unawaited(_clearCaches(context).catchError((Object _) {})),
        ),
      ],
    ),
  );
}
