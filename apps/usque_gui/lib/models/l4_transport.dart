/// L4 / 传输形式化预设层（纯函数，可单测）。
///
/// 预设只组合既有真实引擎字段，不新增持久化字段：保存时仍走
/// `saveNetwork` 的 transport / data_plane / congestion_control / mtu /
/// masque_connections / disable_quic。应用预设 = 把这些值写进高级设置
/// 的现有状态字段，再由用户点保存落到引擎。
library;

import 'app_models.dart';

enum L4TransportPresetId {
  dailyStable,
  japan50ms,
  antiBlock,
  l4Direct,
  powerSaver,
}

class L4TransportPreset {
  const L4TransportPreset({
    required this.id,
    required this.name,
    required this.description,
    required this.transport,
    required this.dataPlane,
    required this.congestionControl,
    required this.mtu,
    required this.masqueConnections,
    required this.disableQuic,
    this.recommended = false,
  });

  final L4TransportPresetId id;
  final String name;
  final String description;
  final TransportPolicy transport;
  final DataPlaneMode dataPlane;
  final CongestionControlAlgorithm congestionControl;
  final int mtu;

  /// 并行 MASQUE 连接数（引擎上限 1–8，应用时按引擎能力再夹取）。
  final int masqueConnections;
  final bool disableQuic;

  /// 默认推荐档（日本 50ms 极速），仅标记推荐，不自动改已保存设置。
  final bool recommended;
}

/// 五档正式预设。日常默认求稳；日本 50ms 为默认推荐（日本节点低延迟场景）。
const List<L4TransportPreset> l4TransportPresets = <L4TransportPreset>[
  L4TransportPreset(
    id: L4TransportPresetId.dailyStable,
    name: '日常稳定',
    description: '自动竞速 H3/H2 谁先通谁上，BBRv3 + MTU 1400 + 并行 8，日常稳定性优先。',
    transport: TransportPolicy.automatic,
    dataPlane: DataPlaneMode.connectIp,
    congestionControl: CongestionControlAlgorithm.bbr3,
    mtu: 1400,
    masqueConnections: 8,
    disableQuic: false,
  ),
  L4TransportPreset(
    id: L4TransportPresetId.japan50ms,
    name: '日本50ms极速',
    description: '直走 HTTP/3（UDP/QUIC）+ BBRv3 + MTU 1400 + 并行 8，禁用 QUIC 关闭；'
        '配日本低延迟节点冲 ~50ms，默认推荐。',
    transport: TransportPolicy.http3,
    dataPlane: DataPlaneMode.connectIp,
    congestionControl: CongestionControlAlgorithm.bbr3,
    mtu: 1400,
    masqueConnections: 8,
    disableQuic: false,
    recommended: true,
  ),
  L4TransportPreset(
    id: L4TransportPresetId.antiBlock,
    name: '抗封锁',
    description: 'HTTP/2 走 TCP 443，像普通 HTTPS 一样过墙；MTU 1360 避分片 + 并行 4，'
        '同时禁用应用 QUIC 逼流量走 TCP。',
    transport: TransportPolicy.http2,
    dataPlane: DataPlaneMode.connectIp,
    congestionControl: CongestionControlAlgorithm.bbr3,
    mtu: 1360,
    masqueConnections: 4,
    disableQuic: true,
  ),
  L4TransportPreset(
    id: L4TransportPresetId.l4Direct,
    name: 'L4直通',
    description: 'L4 代理数据面直通 + BBRv3 + MTU 1400 + 并行 8。注意：UDP 链式出口'
        '（含 VPN Gate 的 UDP 节点）在 L4 下会被阻断，链式请改 TCP。',
    transport: TransportPolicy.automatic,
    dataPlane: DataPlaneMode.l4Proxy,
    congestionControl: CongestionControlAlgorithm.bbr3,
    mtu: 1400,
    masqueConnections: 8,
    disableQuic: false,
  ),
  L4TransportPreset(
    id: L4TransportPresetId.powerSaver,
    name: '省电',
    description: '自动竞速 + MTU 1280 + 并行 1，连接最少、最省电，速度让位于续航。',
    transport: TransportPolicy.automatic,
    dataPlane: DataPlaneMode.connectIp,
    congestionControl: CongestionControlAlgorithm.bbr3,
    mtu: 1280,
    masqueConnections: 1,
    disableQuic: false,
  ),
];

L4TransportPreset l4TransportPresetById(L4TransportPresetId id) =>
    l4TransportPresets.firstWhere((preset) => preset.id == id);

/// 默认推荐档：日本 50ms 极速。
L4TransportPreset get l4RecommendedPreset =>
    l4TransportPresets.firstWhere((preset) => preset.recommended);

/// 当前草稿（高级设置里尚未保存的传输字段快照）。
class L4TransportDraft {
  const L4TransportDraft({
    required this.transport,
    required this.dataPlane,
    required this.congestionControl,
    required this.mtu,
    required this.masqueConnections,
    required this.disableQuic,
    this.udpChain = false,
  });

  final TransportPolicy transport;
  final DataPlaneMode dataPlane;
  final CongestionControlAlgorithm congestionControl;
  final int mtu;
  final int masqueConnections;
  final bool disableQuic;

  /// 当前链式出口是否需要 UDP（WireGuard / OpenVPN UDP / VPN Gate UDP）。
  final bool udpChain;

  bool get isL4 => dataPlane == DataPlaneMode.l4Proxy;
  bool get isHttp2 => !isL4 && transport == TransportPolicy.http2;
  bool get isHttp3 => !isL4 && transport == TransportPolicy.http3;
  bool get isAutomatic => !isL4 && transport == TransportPolicy.automatic;

  /// 自动竞速 + 禁用 QUIC 实际只剩 H2/TCP，不再竞速。
  bool get effectiveHttp2 =>
      isHttp2 || (isAutomatic && disableQuic);

  /// 拥塞控制只在 QUIC（H3 / 自动竞速落 H3 / L4 的 QUIC 底座）上生效；
  /// H2 走 TCP 系统栈，此项不生效。
  bool get congestionEffective => !effectiveHttp2;

  /// 应用预设得到新草稿；并行数按引擎上限夹取（[maxMasqueConnections]
  /// 为 null 表示引擎不支持调节，保留当前值）。
  L4TransportDraft applyPreset(
    L4TransportPreset preset, {
    int? maxMasqueConnections,
  }) {
    return L4TransportDraft(
      transport: preset.transport,
      dataPlane: preset.dataPlane,
      congestionControl: preset.congestionControl,
      mtu: preset.mtu,
      masqueConnections: maxMasqueConnections == null
          ? masqueConnections
          // clamp(1, 0) throws: an engine reporting a 0 cap must not
          // crash preset application.
          : preset.masqueConnections
              .clamp(1, maxMasqueConnections < 1 ? 1 : maxMasqueConnections)
              .toInt(),
      // H3 与禁用 QUIC 冲突：预设若选 H3，禁用 QUIC 一律自动关。
      disableQuic:
          preset.dataPlane == DataPlaneMode.connectIp &&
              preset.transport == TransportPolicy.http3
          ? false
          : preset.disableQuic,
      udpChain: udpChain,
    );
  }

  bool matchesPreset(
    L4TransportPreset preset, {
    int? maxMasqueConnections,
  }) {
    final applied = applyPreset(
      preset,
      maxMasqueConnections: maxMasqueConnections,
    );
    return transport == applied.transport &&
        dataPlane == applied.dataPlane &&
        congestionControl == applied.congestionControl &&
        mtu == applied.mtu &&
        masqueConnections == applied.masqueConnections &&
        disableQuic == applied.disableQuic;
  }

  /// 把草稿写回 profile（字段与 saveNetwork 的 changedFields 一一对应）。
  UsqueProfile applyToProfile(UsqueProfile profile) => profile.copyWith(
    transport: transport,
    dataPlane: dataPlane,
    congestionControl: congestionControl,
    mtu: mtu,
    masqueConnections: masqueConnections,
    disableQuic: disableQuic,
  );
}

/// 与当前草稿完全一致的预设（手动改过任一项即为 null，表示自定义）。
L4TransportPreset? l4MatchingPreset(
  L4TransportDraft draft, {
  int? maxMasqueConnections,
}) {
  for (final preset in l4TransportPresets) {
    if (draft.matchesPreset(preset, maxMasqueConnections: maxMasqueConnections)) {
      return preset;
    }
  }
  return null;
}

enum L4TransportConflictCode {
  congestionIneffectiveOnH2,
  disableQuicConflictsH3,
  disableQuicForcesH2,
  l4BlocksUdpChain,
  mtuFragmentation,
  parallelBattery,
}

class L4TransportConflict {
  const L4TransportConflict(this.code, this.message);
  final L4TransportConflictCode code;
  final String message;
}

/// 实时冲突/代价提示（纯函数，UI 随草稿变化即时刷新）。
List<L4TransportConflict> l4TransportConflicts(L4TransportDraft draft) {
  final conflicts = <L4TransportConflict>[];
  if (draft.isHttp2) {
    conflicts.add(
      const L4TransportConflict(
        L4TransportConflictCode.congestionIneffectiveOnH2,
        '当前 HTTP/2（TCP）：拥塞控制不生效，由 TCP 系统栈决定；切回 H3/自动才用得上 BBR。',
      ),
    );
  }
  if (draft.isAutomatic && draft.disableQuic) {
    conflicts.add(
      const L4TransportConflict(
        L4TransportConflictCode.disableQuicForcesH2,
        '自动竞速 + 禁用 QUIC：实际只剩 HTTP/2（TCP 443），不再竞速，拥塞控制也不生效。',
      ),
    );
  }
  if (draft.isHttp3 && draft.disableQuic) {
    conflicts.add(
      const L4TransportConflict(
        L4TransportConflictCode.disableQuicConflictsH3,
        '禁用 QUIC 与 HTTP/3 冲突：切到 H3 或应用极速预设时会自动关闭禁用 QUIC。',
      ),
    );
  }
  if (draft.isL4 && draft.udpChain) {
    conflicts.add(
      const L4TransportConflict(
        L4TransportConflictCode.l4BlocksUdpChain,
        'L4 直通与 UDP 链式冲突：UDP 链式出口（含 VPN Gate UDP 节点）会被阻断，'
        '请把链式改成 TCP，或切回自动/H3/H2。',
      ),
    );
  }
  if (draft.mtu > 1400) {
    conflicts.add(
      L4TransportConflict(
        L4TransportConflictCode.mtuFragmentation,
        'MTU ${draft.mtu} > 1400：容易分片甚至黑洞丢包，链式/OpenVPN 场景建议 ≤1400。',
      ),
    );
  }
  if (draft.masqueConnections >= 8) {
    conflicts.add(
      const L4TransportConflict(
        L4TransportConflictCode.parallelBattery,
        '并行 8 条连接：吞吐拉满但更耗电、更发热；省电档为并行 1。',
      ),
    );
  }
  return conflicts;
}

/// 当前模式一句话说明（TCP/H2、UDP/QUIC H3、L4、自动竞速）。
String l4TransportModeExplanation(L4TransportDraft draft) {
  if (draft.isL4) {
    return 'L4 直通：四层代理数据面，不走 connect-ip 隧道；UDP 链式出口'
        '（含 VPN Gate UDP 节点）会被阻断，链式请用 TCP。';
  }
  return switch (draft.transport) {
    TransportPolicy.automatic =>
      '自动竞速：HTTP/3（UDP/QUIC）与 HTTP/2（TCP 443）同时试，谁先通谁上，日常最稳。',
    TransportPolicy.http3 =>
      'HTTP/3：走 UDP/QUIC，握手快、抗丢包，日本低延迟节点冲 ~50ms 靠它；UDP 被封时连不上。',
    TransportPolicy.http2 =>
      'HTTP/2：走 TCP 443，像普通 HTTPS，抗封锁最强；代价是延迟与吞吐上限不如 H3。',
  };
}

/// 生效摘要一行：保存后引擎实际按什么跑。
String l4TransportEffectiveSummary(L4TransportDraft draft) {
  final mode = draft.isL4
      ? 'L4直通'
      : switch (draft.transport) {
          TransportPolicy.automatic => '自动竞速(H3/H2)',
          TransportPolicy.http3 => 'HTTP/3(UDP/QUIC)',
          TransportPolicy.http2 => 'HTTP/2(TCP 443)',
        };
  final congestion = draft.congestionEffective
      ? draft.congestionControl.label
      : '拥塞控制不生效';
  return '生效：$mode · $congestion · MTU ${draft.mtu} · '
      '并行 ${draft.masqueConnections} · 禁用QUIC ${draft.disableQuic ? '开' : '关'}';
}
