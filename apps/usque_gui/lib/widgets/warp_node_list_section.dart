import 'package:flutter/material.dart';

import '../models/warp_endpoint_auto.dart';
import 'common.dart';
import 'zero/zero_design.dart';

/// WARP 节点列表本体（预览配置页与 Buff WARP调试共用同一组件）：
/// 国家筛选 → 排列方式（9 种）→ ⚡达标区 → 日韩台港分组 → 其他机房。
/// 纯展示 + 回调：探测/选择/持久化仍由调用方（Buff 状态机）负责，
/// 两处不各写一份排序/分组逻辑。
class WarpNodeListSection extends StatelessWidget {
  const WarpNodeListSection({
    required this.probes,
    required this.coloByKey,
    required this.speedByKey,
    required this.settings,
    required this.sort,
    required this.currentEndpointKey,
    required this.expandedGroups,
    required this.visiblePerGroup,
    required this.showOthers,
    required this.onSort,
    required this.onCountryFilter,
    required this.onToggleGroup,
    required this.onSelect,
    required this.onShowMore,
    required this.onShowLess,
    required this.onToggleOthers,
    this.showWhenEmpty = true,
    super.key,
  });

  final List<WarpEndpointProbe> probes;
  final Map<String, String> coloByKey;
  final Map<String, WarpSpeedResult> speedByKey;
  final WarpBuffSettings settings;
  final WarpDisplaySort sort;
  final String currentEndpointKey;
  final Set<String> expandedGroups;
  final int visiblePerGroup;
  final bool showOthers;
  final ValueChanged<WarpDisplaySort> onSort;
  final ValueChanged<String> onCountryFilter;
  final ValueChanged<String> onToggleGroup;
  final ValueChanged<WarpEndpointProbe> onSelect;
  final VoidCallback onShowMore;
  final VoidCallback onShowLess;
  final VoidCallback onToggleOthers;

  /// 配置页无探测结果时也展示排列卡 + 空状态（预览顺序不塌陷）；
  /// Buff 页传 false，保持原「有结果才出列表」。
  final bool showWhenEmpty;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    if (probes.isEmpty && !showWhenEmpty) return const SizedBox.shrink();

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    List<WarpEndpointProbe> sorted(List<WarpEndpointProbe> list) =>
        sortWarpDisplay(
          list,
          sort: sort,
          coloByKey: coloByKey,
          speedByKey: speedByKey,
          targetMs: settings.targetMs,
          nowMs: nowMs,
        );
    final qualified = sorted(
      warpQualified(probes, coloByKey, targetMs: settings.targetMs)
          .where(
            (p) =>
                settings.sameCountry.isEmpty ||
                warpCountryOfColo(coloByKey[p.candidate.key]) ==
                    settings.sameCountry,
          )
          .toList(),
    );
    final groups = <String, List<WarpEndpointProbe>>{
      for (final e in warpTargetCountryGroups(probes, coloByKey).entries)
        if (settings.sameCountry.isEmpty || settings.sameCountry == e.key)
          e.key: sorted(
            e.value
                .where((p) => !warpIsQualified(p, settings.targetMs))
                .toList(),
          ),
    };
    final others = sorted(
      probes
          .where(
            (p) =>
                p.endpointSelectable &&
                !warpIsTargetColo(coloByKey[p.candidate.key]),
          )
          .toList(),
    );

    Widget nodeRow(int rank, WarpEndpointProbe probe) {
      final colo = coloByKey[probe.candidate.key];
      final country = warpCountryOfColo(colo);
      final speed = speedByKey[probe.candidate.key];
      final qualifiedNode =
          warpIsQualified(probe, settings.targetMs) &&
          warpIsTargetColo(colo);
      return ListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        leading: Container(
          width: 30,
          height: 30,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: rank == 0
                ? theme.colorScheme.primary
                : theme.colorScheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: theme.colorScheme.outlineVariant),
          ),
          child: Text(
            '${rank + 1}',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: rank == 0
                  ? theme.colorScheme.onPrimary
                  : theme.colorScheme.onSurface,
            ),
          ),
        ),
        title: Text(
          '${probe.candidate.key}'
          '${probe.candidate.key == currentEndpointKey ? ' ●当前' : ''}'
          '${qualifiedNode ? ' ⚡达标' : ' 未达标'}',
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
        ),
        subtitle: Text(
          '${warpCountryFlag[country] ?? ''} ${country ?? '其他'}机房 · '
          '落点 colo ${colo ?? '未确认'} · '
          '${probe.quicOk ? 'H3/QUIC 实测通' : 'H2/TCP'}\n'
          '最低 ${probe.minMs ?? '-'}ms / 中位 ${probe.medianMs ?? '-'}ms · '
          '平均 ${probe.avgMs ?? '-'}ms · p95 ${probe.p95Ms ?? '-'}ms\n'
          '抖动 ${probe.jitterMs}ms · 丢包 ${probe.lossPercent}%'
          '（${probe.samplesMs.length}/${probe.attempts} 样本）'
          ' · 吞吐 ${speed != null && warpSpeedFresh(speed, nowMs) ? '实测 ${speed.label}' : '未测速（不估算）'}'
          ' · ${probe.verificationBadge}'
          '\n为什么排这里：${warpRankExplanation(probe, colo: colo, settings: settings)}',
        ),
        trailing: Text(
          '${probe.minMs ?? '-'}ms',
          style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
        ),
        onTap: () => onSelect(probe),
      );
    }

    Widget groupCard(
      String groupKey,
      String title,
      List<WarpEndpointProbe> group,
    ) {
      if (group.isEmpty) return const SizedBox.shrink();
      final expanded = expandedGroups.contains(groupKey);
      return Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Panel(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
          child: ZeroGroupTile(
            key: ValueKey('warp-group-$groupKey'),
            title: '$title · ${group.length} 个',
            subtitle: expanded
                ? null
                : '最佳 ${group.first.candidate.key} · '
                      '最低 ${group.first.minMs ?? '-'}ms · 点按展开',
            expanded: expanded,
            onToggle: () => onToggleGroup(groupKey),
            children: <Widget>[
              for (final (rank, probe)
                  in group.take(visiblePerGroup).indexed)
                nodeRow(rank, probe),
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // 预览国家筛选 chips：四国 / 日本 / 韩国 / 台湾 / 香港。
        Wrap(
          key: const ValueKey('warp-country-filter'),
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (final option in const <(String, String)>[
              ('', '四国'),
              ('日本', '🇯🇵 日本'),
              ('韩国', '🇰🇷 韩国'),
              ('台湾', '🇹🇼 台湾'),
              ('香港', '🇭🇰 香港'),
            ])
              ChoiceChip(
                label: Text(option.$2),
                selected: settings.sameCountry == option.$1,
                onSelected: (_) => onCountryFilter(option.$1),
              ),
          ],
        ),
        const SizedBox(height: 14),
        // 预览排列卡：9 种排列，切换即时重排各区内部，
        // 手动选择（●当前）与达标置顶/四国分组结构不受影响。
        Panel(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                '排列方式（探测完成后）',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '当前：${warpDisplaySortLabel(sort)}优先，切换后立刻重排，手动选择不丢。'
                '${sort == WarpDisplaySort.throughput ? '未测吞吐排后，不估算。' : ''}'
                '${sort == WarpDisplaySort.qualifiedFirst ? '达标区始终置顶，区内按延迟。' : ''}',
                style: theme.textTheme.bodySmall?.copyWith(color: muted),
              ),
              const SizedBox(height: 12),
              Semantics(
                container: true,
                label: 'WARP 节点排列方式',
                child: Wrap(
                  key: const ValueKey('warp-display-sort'),
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    for (final option in warpDisplaySortOptions)
                      ChoiceChip(
                        label: Text(option.$2),
                        selected: sort == option.$1,
                        onSelected: (_) => onSort(option.$1),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        if (probes.isEmpty)
          Panel(
            padding: const EdgeInsets.all(18),
            child: Text(
              '尚未探测：点上方「极速探测（四国）」，达标 ≤${settings.targetMs}ms '
              '节点会置顶，日韩台港按国家分组列在这里，猎不到如实显示，不假标。',
              style: theme.textTheme.bodySmall?.copyWith(color: muted),
            ),
          )
        else ...<Widget>[
          Text(
            '点节点手动选择。只认日韩台港机房（trace 实测 colo），按国家分组；'
            '达标 ≤${settings.targetMs}ms 置顶，未达标如实分开，其他机房折叠。'
            '$warpProbeUnverifiedNote'
            '${probes.any((p) => p.probedViaTunnel) ? '含隧道内探测结果（已逐行标注，不算达标）。' : ''}',
            style: theme.textTheme.bodySmall?.copyWith(color: muted),
          ),
          const SizedBox(height: 10),
          groupCard(
            'qualified',
            '⚡ 达标 ≤${settings.targetMs}ms（日韩台港）',
            qualified,
          ),
          for (final e in groups.entries)
            groupCard(
              'country-${e.key}',
              '${warpCountryFlag[e.key]} ${e.key}机房 · '
                  '${warpDisplaySortLabel(sort)}排行',
              e.value,
            ),
          if (showOthers)
            groupCard('others', '其他机房/未确认（诚实折叠）', others),
          if (probes.length > 24)
            Wrap(
              spacing: 8,
              children: <Widget>[
                TextButton(
                  onPressed: onShowMore,
                  child: Text(
                    '显示更多节点（每组已显示 $visiblePerGroup 个，共 ${probes.length} 个）',
                  ),
                ),
                if (visiblePerGroup > 12)
                  TextButton(onPressed: onShowLess, child: const Text('收起')),
              ],
            ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              onPressed: onToggleOthers,
              child: Text(
                showOthers
                    ? '隐藏其他机房/未确认节点'
                    : '显示其他机房/未确认节点（${others.length} 个）',
              ),
            ),
          ),
        ],
      ],
    );
  }
}
