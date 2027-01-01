import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usque/core/usque_theme.dart';
import 'package:usque/models/warp_endpoint_auto.dart';
import 'package:usque/widgets/warp_node_list_section.dart';

/// 配置页与 Buff 共用的节点列表本体：9 种排列、达标置顶、四国分组。
void main() {
  WarpEndpointProbe probe(String ip, List<int> samples) => WarpEndpointProbe(
    candidate: WarpEndpointCandidate(ip, '::1', 443, ip, h3: true),
    samplesMs: samples,
    attempts: samples.length,
    udpResponded: true,
  );

  Widget host({
    required List<WarpEndpointProbe> probes,
    void Function(WarpDisplaySort)? onSort,
  }) => MaterialApp(
    theme: UsqueTheme.dark(),
    home: Scaffold(
      body: SingleChildScrollView(
        child: WarpNodeListSection(
          probes: probes,
          coloByKey: const {'10.0.0.1:443': 'NRT', '10.0.0.2:443': 'ICN'},
          speedByKey: const {},
          settings: const WarpBuffSettings(),
          sort: WarpDisplaySort.latency,
          currentEndpointKey: '10.0.0.1:443',
          expandedGroups: const {'qualified'},
          visiblePerGroup: 12,
          showOthers: false,
          onSort: onSort ?? (_) {},
          onCountryFilter: (_) {},
          onToggleGroup: (_) {},
          onSelect: (_) {},
          onShowMore: () {},
          onShowLess: () {},
          onToggleOthers: () {},
        ),
      ),
    ),
  );

  testWidgets('shows 9 sorts, qualified group and country groups', (
    tester,
  ) async {
    WarpDisplaySort? picked;
    await tester.pumpWidget(
      host(
        probes: [
          probe('10.0.0.1', [28, 31, 32]),
          probe('10.0.0.2', [63, 71, 74]),
        ],
        onSort: (sort) => picked = sort,
      ),
    );
    for (final label in const [
      '延迟最低',
      '中位延迟',
      '抖动最低',
      '丢包最低',
      '吞吐最高',
      '国家机房',
      'H3优先',
      'H2优先',
      '达标优先',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.textContaining('⚡ 达标 ≤50ms（日韩台港）'), findsOneWidget);
    expect(find.textContaining('韩国机房'), findsOneWidget);
    expect(find.textContaining('●当前'), findsOneWidget);
    await tester.ensureVisible(find.text('吞吐最高'));
    await tester.tap(find.text('吞吐最高'));
    expect(picked, WarpDisplaySort.throughput);
  });

  testWidgets('empty probes keep sort card and honest empty state', (
    tester,
  ) async {
    await tester.pumpWidget(host(probes: const []));
    expect(find.text('排列方式（探测完成后）'), findsOneWidget);
    expect(find.textContaining('尚未探测'), findsOneWidget);
  });
}
