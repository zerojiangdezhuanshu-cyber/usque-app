import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/models/l4_transport.dart';

L4TransportDraft draft({
  TransportPolicy transport = TransportPolicy.automatic,
  DataPlaneMode dataPlane = DataPlaneMode.connectIp,
  CongestionControlAlgorithm congestion = CongestionControlAlgorithm.bbr3,
  int mtu = 1400,
  int parallel = 8,
  bool disableQuic = false,
  bool udpChain = false,
}) => L4TransportDraft(
  transport: transport,
  dataPlane: dataPlane,
  congestionControl: congestion,
  mtu: mtu,
  masqueConnections: parallel,
  disableQuic: disableQuic,
  udpChain: udpChain,
);

void main() {
  test('五档预设字段与规格一致，日本50ms为默认推荐', () {
    expect(l4TransportPresets.length, 5);
    final daily = l4TransportPresetById(L4TransportPresetId.dailyStable);
    expect(daily.transport, TransportPolicy.automatic);
    expect(daily.dataPlane, DataPlaneMode.connectIp);
    expect(daily.congestionControl, CongestionControlAlgorithm.bbr3);
    expect(daily.mtu, 1400);
    expect(daily.masqueConnections, 8);

    final japan = l4RecommendedPreset;
    expect(japan.id, L4TransportPresetId.japan50ms);
    expect(japan.transport, TransportPolicy.http3);
    expect(japan.congestionControl, CongestionControlAlgorithm.bbr3);
    expect(japan.mtu, 1400);
    expect(japan.masqueConnections, 8);
    expect(japan.disableQuic, isFalse);

    final anti = l4TransportPresetById(L4TransportPresetId.antiBlock);
    expect(anti.transport, TransportPolicy.http2);
    expect(anti.mtu, 1360);
    expect(anti.masqueConnections, 4);

    final l4 = l4TransportPresetById(L4TransportPresetId.l4Direct);
    expect(l4.dataPlane, DataPlaneMode.l4Proxy);
    expect(l4.congestionControl, CongestionControlAlgorithm.bbr3);
    expect(l4.mtu, 1400);
    expect(l4.masqueConnections, 8);
    expect(l4.description, contains('VPN Gate'));
    expect(l4.description, contains('UDP'));

    final saver = l4TransportPresetById(L4TransportPresetId.powerSaver);
    expect(saver.transport, TransportPolicy.automatic);
    expect(saver.mtu, 1280);
    expect(saver.masqueConnections, 1);
  });

  test('应用预设写既有 profile 字段（saveNetwork 引擎字段）', () {
    const profile = UsqueProfile(id: 'a', name: 'A');
    final applied = draft(disableQuic: true)
        .applyPreset(l4RecommendedPreset, maxMasqueConnections: 8)
        .applyToProfile(profile);
    expect(applied.transport, TransportPolicy.http3);
    expect(applied.dataPlane, DataPlaneMode.connectIp);
    expect(applied.congestionControl, CongestionControlAlgorithm.bbr3);
    expect(applied.mtu, 1400);
    expect(applied.masqueConnections, 8);
    // H3 与禁用 QUIC 冲突，应用预设自动关。
    expect(applied.disableQuic, isFalse);
  });

  test('并行数按引擎上限夹取，不支持调节时保留当前值', () {
    final clamped = draft(parallel: 1).applyPreset(
      l4RecommendedPreset,
      maxMasqueConnections: 4,
    );
    expect(clamped.masqueConnections, 4);
    expect(
      l4MatchingPreset(clamped, maxMasqueConnections: 4)?.id,
      L4TransportPresetId.japan50ms,
    );
    final kept = draft(parallel: 2).applyPreset(l4RecommendedPreset);
    expect(kept.masqueConnections, 2);
  });

  test('匹配预设：改任一项即自定义', () {
    final japanDraft = draft().applyPreset(
      l4RecommendedPreset,
      maxMasqueConnections: 8,
    );
    expect(
      l4MatchingPreset(japanDraft, maxMasqueConnections: 8)?.id,
      L4TransportPresetId.japan50ms,
    );
    final tweaked = draft(
      transport: TransportPolicy.http3,
      mtu: 1380,
    );
    expect(l4MatchingPreset(tweaked, maxMasqueConnections: 8), isNull);
  });

  test('冲突：H2 拥塞不生效 / disableQuic×H3 / L4×UDP链 / MTU分片 / 并行8耗电', () {
    List<L4TransportConflictCode> codes(L4TransportDraft d) =>
        l4TransportConflicts(d).map((c) => c.code).toList();

    expect(
      codes(draft(transport: TransportPolicy.http2, parallel: 4, mtu: 1360)),
      contains(L4TransportConflictCode.congestionIneffectiveOnH2),
    );
    expect(
      codes(draft(transport: TransportPolicy.http3, disableQuic: true)),
      contains(L4TransportConflictCode.disableQuicConflictsH3),
    );
    expect(
      codes(draft(dataPlane: DataPlaneMode.l4Proxy, udpChain: true)),
      contains(L4TransportConflictCode.l4BlocksUdpChain),
    );
    // L4 无 UDP 链时不报此冲突。
    expect(
      codes(draft(dataPlane: DataPlaneMode.l4Proxy)),
      isNot(contains(L4TransportConflictCode.l4BlocksUdpChain)),
    );
    expect(
      codes(draft(mtu: 1500, parallel: 1)),
      contains(L4TransportConflictCode.mtuFragmentation),
    );
    expect(
      codes(draft(parallel: 8)),
      contains(L4TransportConflictCode.parallelBattery),
    );
    // 省电档无冲突。
    final saver = draft().applyPreset(
      l4TransportPresetById(L4TransportPresetId.powerSaver),
      maxMasqueConnections: 8,
    );
    expect(l4TransportConflicts(saver), isEmpty);
  });

  test('模式说明与生效摘要', () {
    expect(
      l4TransportModeExplanation(draft(transport: TransportPolicy.http2)),
      contains('TCP 443'),
    );
    expect(
      l4TransportModeExplanation(draft(transport: TransportPolicy.http3)),
      contains('UDP/QUIC'),
    );
    expect(
      l4TransportModeExplanation(draft(dataPlane: DataPlaneMode.l4Proxy)),
      contains('VPN Gate'),
    );
    expect(
      l4TransportEffectiveSummary(draft(transport: TransportPolicy.http3)),
      '生效：HTTP/3(UDP/QUIC) · BBRv3 · MTU 1400 · 并行 8 · 禁用QUIC 关',
    );
    expect(
      l4TransportEffectiveSummary(
        draft(transport: TransportPolicy.http2, mtu: 1360, parallel: 4),
      ),
      contains('拥塞控制不生效'),
    );
  });

  test('引擎并行上限为 0 不崩，自动+禁用QUIC 冲突提示', () {
    final applied = draft().applyPreset(
      l4RecommendedPreset,
      maxMasqueConnections: 0,
    );
    expect(applied.masqueConnections, 1);
    final autoNoQuic = draft(disableQuic: true, parallel: 4);
    expect(autoNoQuic.effectiveHttp2, isTrue);
    expect(autoNoQuic.congestionEffective, isFalse);
    expect(
      l4TransportConflicts(autoNoQuic).map((c) => c.code),
      contains(L4TransportConflictCode.disableQuicForcesH2),
    );
  });
}
