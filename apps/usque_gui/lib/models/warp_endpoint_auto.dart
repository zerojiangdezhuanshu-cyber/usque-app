/// WARP 端点专项（链式 OpenVPN 的命脉：WARP 是前置，端点差则全链差）。
///
/// 引擎事实（crates/usque-core/src/endpoints.rs）：
/// - MASQUE 端点 162.159.198/199.x + 2606:4700:103/104::，端口取配置值；
/// - HTTP/2（TCP）候选为整个 /24（.1 除外，.1 只服务普通 HTTPS 证书）；
/// - HTTP/3（UDP/QUIC）候选仅 .1/.2；
/// - Free 池 198+199，Plus 池仅 199；
/// - WireGuard 的 192/193 段与 2408 等端口本引擎不支持，不猜。
/// 本模块：扩候选池、多采样延迟/抖动/丢包、TCP+UDP(QUIC)+IPv6 可达性、
/// 大陆加权评分（速度/稳定/抗封锁）、粘性防抖（hysteresis）、劣化切换、
/// 故障转移名单、按 OpenVPN remote 记忆最优端点、历史记录。
class WarpEndpointCandidate {
  const WarpEndpointCandidate(this.ipv4, this.ipv6, this.port, this.label,
      {this.h3 = false});
  final String ipv4;
  final String ipv6;
  final int port;
  final String label;

  /// .1/.2 支持 HTTP/3；其余仅 HTTP/2。
  final bool h3;
  String get key => '$ipv4:$port';
}

/// 候选池：443 主端口铺开 H2 网段采样 + H3 的 .1/.2 + 8443/4443 备用端口
/// （主端口被封时备用端口是抗封锁关键）。Plus 用户 198 段会被引擎拒绝，
/// 探测排名靠前也无妨——写入后引擎校验，界面已提示 Free/Plus 区别；
/// 为稳妥默认排序把 199 段放前面同分优先。
const List<WarpEndpointCandidate> warpEndpointCandidates =
    <WarpEndpointCandidate>[
  WarpEndpointCandidate('162.159.199.2', '2606:4700:104::2', 443, 'Plus · 199.2', h3: true),
  WarpEndpointCandidate('162.159.198.2', '2606:4700:103::2', 443, 'Free/Plus · 198.2', h3: true),
  WarpEndpointCandidate('162.159.199.1', '2606:4700:104::1', 443, 'Plus · 199.1 (H3)', h3: true),
  WarpEndpointCandidate('162.159.198.1', '2606:4700:103::1', 443, 'Free · 198.1 (H3)', h3: true),
  WarpEndpointCandidate('162.159.199.3', '2606:4700:104::3', 443, '199.3'),
  WarpEndpointCandidate('162.159.199.4', '2606:4700:104::4', 443, '199.4'),
  WarpEndpointCandidate('162.159.199.5', '2606:4700:104::5', 443, '199.5'),
  WarpEndpointCandidate('162.159.199.10', '2606:4700:104::10', 443, '199.10'),
  WarpEndpointCandidate('162.159.199.20', '2606:4700:104::20', 443, '199.20'),
  WarpEndpointCandidate('162.159.199.50', '2606:4700:104::50', 443, '199.50'),
  WarpEndpointCandidate('162.159.199.100', '2606:4700:104::100', 443, '199.100'),
  WarpEndpointCandidate('162.159.198.3', '2606:4700:103::3', 443, '198.3'),
  WarpEndpointCandidate('162.159.198.4', '2606:4700:103::4', 443, '198.4'),
  WarpEndpointCandidate('162.159.198.5', '2606:4700:103::5', 443, '198.5'),
  WarpEndpointCandidate('162.159.198.10', '2606:4700:103::10', 443, '198.10'),
  WarpEndpointCandidate('162.159.198.20', '2606:4700:103::20', 443, '198.20'),
  WarpEndpointCandidate('162.159.198.50', '2606:4700:103::50', 443, '198.50'),
  WarpEndpointCandidate('162.159.198.100', '2606:4700:103::100', 443, '198.100'),
  WarpEndpointCandidate('162.159.199.2', '2606:4700:104::2', 8443, '199.2 · 8443 备用', h3: true),
  WarpEndpointCandidate('162.159.198.2', '2606:4700:103::2', 8443, '198.2 · 8443 备用', h3: true),
  WarpEndpointCandidate('162.159.199.2', '2606:4700:104::2', 4443, '199.2 · 4443 备用', h3: true),
  WarpEndpointCandidate('162.159.198.2', '2606:4700:103::2', 4443, '198.2 · 4443 备用', h3: true),
];

class WarpEndpointProbe {
  const WarpEndpointProbe({
    required this.candidate,
    required this.samplesMs,
    required this.attempts,
    this.udpResponded,
    this.ipv6Ms,
  });
  final WarpEndpointCandidate candidate;

  /// TCP 连接采样（ms），失败不入列。
  final List<int> samplesMs;
  final int attempts;

  /// UDP/QUIC 探测：true=有响应（QUIC 可达），false=无响应（可能被封，
  /// 也可能服务器丢弃非 QUIC 包——不确定），null=未测/不支持 H3。
  final bool? udpResponded;

  /// IPv6 TCP 延迟（ms），null=不可达/未测。
  final int? ipv6Ms;

  int get lossPercent =>
      attempts == 0 ? 100 : ((attempts - samplesMs.length) * 100 ~/ attempts);
  int? get avgMs => samplesMs.isEmpty
      ? null
      : samplesMs.reduce((a, b) => a + b) ~/ samplesMs.length;
  int? get minMs =>
      samplesMs.isEmpty ? null : samplesMs.reduce((a, b) => a < b ? a : b);
  int? get p95Ms {
    if (samplesMs.isEmpty) return null;
    final sorted = List<int>.of(samplesMs)..sort();
    return sorted[((sorted.length - 1) * 0.95).round()];
  }

  int get jitterMs {
    if (samplesMs.length < 2) return 0;
    var sum = 0;
    for (var i = 1; i < samplesMs.length; i++) {
      sum += (samplesMs[i] - samplesMs[i - 1]).abs();
    }
    return sum ~/ (samplesMs.length - 1);
  }

  /// 评分越低越好。大陆加权：速度（avg+p95）/ 稳定（抖动×2.5+丢包×10）/
  /// 抗封锁（443 优先、备用端口 +15 但可达即保命、UDP 通 -20 说明 QUIC
  /// 未被封、IPv6 通 -10 多一条路）。[china] 时 UDP 不通额外 +30（倾向 H2）。
  double score(int? ovpnMs, {bool china = false}) {
    final avg = avgMs;
    if (avg == null) return double.infinity;
    var s = avg * 0.7 +
        (p95Ms ?? avg) * 0.3 +
        jitterMs * 2.5 +
        lossPercent * 10 +
        (ovpnMs ?? 0) * 0.3;
    if (candidate.port != 443) s += 15;
    if (udpResponded == true) {
      s -= 20;
    } else if (china && candidate.h3) {
      s += 30;
    }
    if (ipv6Ms != null) s -= 10;
    return s;
  }

  String get label => '${candidate.label} · ${candidate.key}';
  String detail(int? ovpnMs, {bool china = false}) => avgMs == null
      ? '不可达（丢包 $lossPercent%）'
      : '延迟 ${avgMs}ms（p95 ${p95Ms}）· 抖动 ${jitterMs}ms · 丢包 $lossPercent%'
          '${candidate.h3 ? ' · QUIC${udpResponded == true ? '通' : '未响应'}' : ' · 仅H2'}'
          '${ipv6Ms != null ? ' · IPv6 ${ipv6Ms}ms' : ''}'
          ' · 分 ${score(ovpnMs, china: china).round()}'
          '${ovpnMs != null ? ' · 全路径估 ${(avgMs! + ovpnMs)}ms' : ''}';
}

List<WarpEndpointProbe> rankWarpEndpoints(
        List<WarpEndpointProbe> probes, int? ovpnMs,
        {bool china = false}) =>
    List<WarpEndpointProbe>.of(probes)
      ..sort((a, b) =>
          a.score(ovpnMs, china: china).compareTo(b.score(ovpnMs, china: china)));

/// 故障转移名单：排名前 [n] 个可达端点，当前死了按序顶上。
List<WarpEndpointProbe> warpFailoverList(List<WarpEndpointProbe> ranked,
        {int n = 5}) =>
    ranked.where((p) => p.avgMs != null).take(n).toList();

/// 粘性防抖：当前端点不轻易换——最优须好 25% 且差 >25 分、且连续
/// [streak] 次复测都胜出才切换，避免端点来回跳导致链式 OpenVPN 反复重连。
/// 当前不可达则立即换（保命优先于防抖）。
bool warpShouldSwitch({
  required WarpEndpointProbe current,
  required WarpEndpointProbe best,
  required int? ovpnMs,
  bool china = false,
  int consecutiveWins = 1,
  int requiredStreak = 2,
}) {
  if (current.candidate.key == best.candidate.key) return false;
  if (current.avgMs == null) return best.avgMs != null;
  final c = current.score(ovpnMs, china: china);
  final b = best.score(ovpnMs, china: china);
  return b < c * 0.75 && c - b > 25 && consecutiveWins >= requiredStreak;
}

/// 旧劣化判断保留兼容：差 40%+ 且 >30。
bool warpEndpointDegraded(WarpEndpointProbe current, WarpEndpointProbe best,
        int? ovpnMs) =>
    warpShouldSwitch(
        current: current, best: best, ovpnMs: ovpnMs, consecutiveWins: 99);

/// 传输建议：QUIC 通→自动竞速（H3 优先引擎自选）；QUIC 全不通→HTTP/2
/// （大陆 UDP 封锁）；大陆模式默认 H2 保连接率，QUIC 明显通才自动。
/// 返回 'automatic' / 'http2' / 'http3'。
String warpTransportAdvice(List<WarpEndpointProbe> ranked,
    {bool china = false}) {
  final quicOk = ranked.any((p) => p.udpResponded == true && p.avgMs != null);
  if (!quicOk) return 'http2';
  return china ? 'http2' : 'automatic';
}

/// 按 OpenVPN remote 记忆：key=host:port/proto，value=端点 key。
/// 不同服务器走不同 WARP 端点最优（机房远近不同），切服务器自动套用。
String warpMemoryKey(String host, int port, String proto) =>
    '$host:$port/$proto';

/// 历史记录一条（持久化 JSON）。
class WarpEndpointHistoryEntry {
  const WarpEndpointHistoryEntry({
    required this.atMs,
    required this.endpointKey,
    required this.score,
    required this.reason,
  });
  final int atMs;
  final String endpointKey;
  final int score;
  final String reason;
  Map<String, Object?> toJson() => <String, Object?>{
        'at': atMs,
        'ep': endpointKey,
        'score': score,
        'reason': reason,
      };
  static WarpEndpointHistoryEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final at = raw['at'];
    final ep = raw['ep'];
    if (at is! int || ep is! String) return null;
    return WarpEndpointHistoryEntry(
      atMs: at,
      endpointKey: ep,
      score: raw['score'] is int ? raw['score'] as int : 0,
      reason: raw['reason'] is String ? raw['reason'] as String : '',
    );
  }
}

/// v1.8 扩候选找低延迟（目标 ~50ms）：198/199 两段 .2-.250 步进采样，
/// 两段式探测——第一段每候选 1 次快速采样并行筛，第二段前 24 名 5 次精测。
/// 443 主端口；8443/4443 备用只测 .2（抗封锁保命，不铺开拖慢）。
/// 找不到 50ms 就如实显示最优实际延迟，不造假。
List<WarpEndpointCandidate> warpEndpointCandidatesExpanded(
    {bool lowLatencyHunt = true}) {
  if (!lowLatencyHunt) return warpEndpointCandidates;
  final out = <WarpEndpointCandidate>[];
  for (final (seg, v6seg) in <(int, int)>[(199, 104), (198, 103)]) {
    for (var host = 1; host <= 250; host += host < 16 ? 1 : 6) {
      out.add(WarpEndpointCandidate(
        '162.159.$seg.$host',
        '2606:4700:$v6seg::$host',
        443,
        '$seg.$host',
        h3: host <= 2,
      ));
    }
  }
  out.addAll(const <WarpEndpointCandidate>[
    WarpEndpointCandidate('162.159.199.2', '2606:4700:104::2', 8443, '199.2 · 8443 备用', h3: true),
    WarpEndpointCandidate('162.159.198.2', '2606:4700:103::2', 8443, '198.2 · 8443 备用', h3: true),
    WarpEndpointCandidate('162.159.199.2', '2606:4700:104::2', 4443, '199.2 · 4443 备用', h3: true),
    WarpEndpointCandidate('162.159.198.2', '2606:4700:103::2', 4443, '198.2 · 4443 备用', h3: true),
  ]);
  return out;
}

/// WARP Buff（v1.8）：与 OpenVPN TCP/UDP Buff 独立叠加，可同时开。
class WarpBuffSettings {
  const WarpBuffSettings({
    this.preset = 'daily',
    this.lowLatencyHunt = true, // 扩候选两段式找 ~50ms
    this.targetMs = 50, // 目标延迟，达标高亮
    this.preferH3 = false, // 偏好 H3/QUIC（与偏好 H2 互斥）
    this.preferH2 = false, // 偏好 H2/TCP（大陆抗封锁）
    this.prefer443 = true, // 443 端口优先
    this.ipv6Prefer = false, // IPv6 可达加分更多
    this.sameCountry = '', // 同国家筛选（中文名，空=不限）；anycast 仅供参考
    this.jitterGuard = true, // 抖动重罚，稳优先
    this.lossGuard = true, // 丢包重罚
    this.sticky = true, // 粘性防抖不乱跳
    this.failover = true, // 当前死了自动故障转移
    this.cacheResults = true, // 缓存探测结果，打开秒显
    this.retestMinutes = 5, // 自动复测间隔
    this.parallel = 32, // 并行探测并发
  });
  final String preset;
  final bool lowLatencyHunt;
  final int targetMs;
  final bool preferH3;
  final bool preferH2;
  final bool prefer443;
  final bool ipv6Prefer;
  final String sameCountry;
  final bool jitterGuard;
  final bool lossGuard;
  final bool sticky;
  final bool failover;
  final bool cacheResults;
  final int retestMinutes;
  final int parallel;

  WarpBuffSettings copyWith({
    String? preset, bool? lowLatencyHunt, int? targetMs, bool? preferH3,
    bool? preferH2, bool? prefer443, bool? ipv6Prefer, String? sameCountry,
    bool? jitterGuard, bool? lossGuard, bool? sticky, bool? failover,
    bool? cacheResults, int? retestMinutes, int? parallel,
  }) => WarpBuffSettings(
        preset: preset ?? this.preset,
        lowLatencyHunt: lowLatencyHunt ?? this.lowLatencyHunt,
        targetMs: targetMs ?? this.targetMs,
        preferH3: preferH3 ?? this.preferH3,
        preferH2: preferH2 ?? this.preferH2,
        prefer443: prefer443 ?? this.prefer443,
        ipv6Prefer: ipv6Prefer ?? this.ipv6Prefer,
        sameCountry: sameCountry ?? this.sameCountry,
        jitterGuard: jitterGuard ?? this.jitterGuard,
        lossGuard: lossGuard ?? this.lossGuard,
        sticky: sticky ?? this.sticky,
        failover: failover ?? this.failover,
        cacheResults: cacheResults ?? this.cacheResults,
        retestMinutes: retestMinutes ?? this.retestMinutes,
        parallel: parallel ?? this.parallel,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'preset': preset, 'lowLatencyHunt': lowLatencyHunt,
        'targetMs': targetMs, 'preferH3': preferH3, 'preferH2': preferH2,
        'prefer443': prefer443, 'ipv6Prefer': ipv6Prefer,
        'sameCountry': sameCountry, 'jitterGuard': jitterGuard,
        'lossGuard': lossGuard, 'sticky': sticky, 'failover': failover,
        'cacheResults': cacheResults, 'retestMinutes': retestMinutes,
        'parallel': parallel,
      };

  static WarpBuffSettings fromJson(Object? raw) {
    if (raw is! Map) return const WarpBuffSettings();
    const d = WarpBuffSettings();
    bool b(String k, bool v) => raw[k] is bool ? raw[k] as bool : v;
    int i(String k, int v) => raw[k] is num ? (raw[k] as num).toInt() : v;
    return WarpBuffSettings(
      preset: raw['preset'] is String ? raw['preset'] as String : d.preset,
      lowLatencyHunt: b('lowLatencyHunt', d.lowLatencyHunt),
      targetMs: i('targetMs', d.targetMs),
      preferH3: b('preferH3', d.preferH3), preferH2: b('preferH2', d.preferH2),
      prefer443: b('prefer443', d.prefer443),
      ipv6Prefer: b('ipv6Prefer', d.ipv6Prefer),
      sameCountry: raw['sameCountry'] is String
          ? raw['sameCountry'] as String : d.sameCountry,
      jitterGuard: b('jitterGuard', d.jitterGuard),
      lossGuard: b('lossGuard', d.lossGuard), sticky: b('sticky', d.sticky),
      failover: b('failover', d.failover),
      cacheResults: b('cacheResults', d.cacheResults),
      retestMinutes: i('retestMinutes', d.retestMinutes),
      parallel: i('parallel', d.parallel),
    );
  }
}

WarpBuffSettings warpBuffPreset(String id, WarpBuffSettings cur) =>
    switch (id) {
      'daily' => const WarpBuffSettings(),
      'lowlat' => cur.copyWith(preset: id, lowLatencyHunt: true, targetMs: 50,
          parallel: 48, jitterGuard: true, lossGuard: true, sticky: true),
      'antiblock' => cur.copyWith(preset: id, preferH2: true, preferH3: false,
          prefer443: true, lowLatencyHunt: true),
      'speed' => cur.copyWith(preset: id, preferH3: true, preferH2: false,
          lowLatencyHunt: true, parallel: 48),
      _ => cur.copyWith(preset: id),
    };

const List<(String, String, String)> warpBuffPresets =
    <(String, String, String)>[
  ('daily', '日常稳定', '默认：扩候选找低延迟+粘性防抖+故障转移'),
  ('lowlat', '50ms 狩猎', '两段式大范围探测，目标 50ms，达不到如实显示最优'),
  ('antiblock', '抗封锁', '偏好 H2/443，QUIC 被封也能连'),
  ('speed', '速度优先', '偏好 H3/QUIC，低延迟优先'),
  ('custom', '自定义', '手动改任一项自动变自定义'),
];

List<String> warpBuffConflicts(WarpBuffSettings w) {
  final out = <String>[];
  if (w.preferH3 && w.preferH2) {
    out.add('偏好 H3 与偏好 H2 互斥：评分时 H2 优先（连接率），关掉一个更明确。');
  }
  if (w.sameCountry.isNotEmpty) {
    out.add('同国家筛选「${w.sameCountry}」：WARP 是 anycast，ipinfo 国家是注册地'
        '仅供参考，实际机房以连上后出口地区为准；筛完无节点会如实显示 0。');
  }
  if (!w.sticky) out.add('关粘性防抖：端点可能来回跳，链式 OpenVPN 会反复重连。');
  if (w.parallel > 48) out.add('并行探测过高可能被网络限速/误判丢包，建议 ≤48。');
  out.add('WARP Buff 与 OpenVPN TCP/UDP Buff 独立，可同时叠加，互不覆盖。');
  return out;
}

/// Buff 加权评分（越低越好），在基础分上叠加偏好。
double warpBuffScore(WarpEndpointProbe p, int? ovpnMs, WarpBuffSettings w,
    {bool china = false, String country = ''}) {
  var s = p.score(ovpnMs, china: china);
  if (s.isInfinite) return s;
  if (w.preferH2 && p.candidate.h3) s += 25;
  if (w.preferH3 && !w.preferH2 && p.candidate.h3 && p.udpResponded == true) {
    s -= 25;
  }
  if (w.prefer443 && p.candidate.port != 443) s += 20;
  if (w.ipv6Prefer && p.ipv6Ms != null) s -= 15;
  if (w.jitterGuard) s += p.jitterMs * 1.5;
  if (w.lossGuard) s += p.lossPercent * 8;
  if (w.sameCountry.isNotEmpty && country == w.sameCountry) s -= 40;
  if ((p.minMs ?? 9999) <= w.targetMs) s -= 30; // 达标 50ms 大加分
  return s;
}

List<WarpEndpointProbe> rankWarpBuff(List<WarpEndpointProbe> probes,
    int? ovpnMs, WarpBuffSettings w,
    {bool china = false, Map<String, String> countryByKey = const {}}) {
  final list = List<WarpEndpointProbe>.of(probes);
  list.sort((a, b) => warpBuffScore(a, ovpnMs, w,
          china: china, country: countryByKey[a.candidate.key] ?? '')
      .compareTo(warpBuffScore(b, ovpnMs, w,
          china: china, country: countryByKey[b.candidate.key] ?? '')));
  return list;
}

/// H2 / H3 分组（手动选择列表）：H3=.1/.2 且 QUIC 有响应或可测；
/// 其余归 H2。组内已按 Buff 分排序。
({List<WarpEndpointProbe> h3, List<WarpEndpointProbe> h2}) warpH2H3Groups(
    List<WarpEndpointProbe> ranked) {
  final h3 = ranked.where((p) => p.candidate.h3).toList();
  final h2 = ranked.where((p) => !p.candidate.h3).toList();
  return (h3: h3, h2: h2);
}

/// 按国家分组（ipinfo 注册地中文名；未知归「未知地区」），组内保序。
Map<String, List<WarpEndpointProbe>> warpCountryGroups(
    List<WarpEndpointProbe> ranked, Map<String, String> countryByKey) {
  final out = <String, List<WarpEndpointProbe>>{};
  for (final p in ranked) {
    final c = countryByKey[p.candidate.key] ?? '未知地区';
    out.putIfAbsent(c, () => <WarpEndpointProbe>[]).add(p);
  }
  return out;
}
