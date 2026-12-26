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
      {this.h3 = false, this.ipv6Only = false});
  final String ipv4;
  final String ipv6;
  final int port;
  final String label;

  /// .1/.2 支持 HTTP/3；其余仅 HTTP/2。
  final bool h3;
  /// IPv6 H2 候选：引擎允许 2606:4700:103/104::/64 任意主机（::1 除外），
  /// 探测/落点走 IPv6，保存时 ipv4 填同段 .2 作双栈回退。
  final bool ipv6Only;
  String get probeHost => ipv6Only ? ipv6 : ipv4;
  String get key => ipv6Only ? '[$ipv6]:$port' : '$ipv4:$port';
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

  int get lossPercent => attempts <= 0
      ? 100
      : ((attempts - samplesMs.length).clamp(0, attempts) * 100 ~/ attempts);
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
  String detail(int? ovpnMs, {bool china = false}) {
    final avg = avgMs;
    if (avg == null) return '不可达（丢包 $lossPercent%）';
    return '延迟 ${avg}ms（p95 ${p95Ms}）· 抖动 ${jitterMs}ms · 丢包 $lossPercent%'
        '${candidate.h3 ? ' · QUIC${udpResponded == true ? '通' : '未响应'}' : ' · 仅H2'}'
        '${ipv6Ms != null ? ' · IPv6 ${ipv6Ms}ms' : ''}'
        ' · 分 ${score(ovpnMs, china: china).round()}'
        '${ovpnMs != null ? ' · 全路径估 ${(avg + ovpnMs)}ms' : ''}';
  }
}

/// Scores are computed once per probe, not once per comparison: score()
/// re-derives avg/p95/jitter from the samples on every call.
List<WarpEndpointProbe> _rankByScore(
  Iterable<WarpEndpointProbe> probes,
  double Function(WarpEndpointProbe probe) scoreOf,
) {
  final scored = <(WarpEndpointProbe, double)>[
    for (final probe in probes) (probe, scoreOf(probe)),
  ]..sort((a, b) => a.$2.compareTo(b.$2));
  return [for (final entry in scored) entry.$1];
}

List<WarpEndpointProbe> rankWarpEndpoints(
        List<WarpEndpointProbe> probes, int? ovpnMs,
        {bool china = false}) =>
    _rankByScore(probes, (p) => p.score(ovpnMs, china: china));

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
  // H3/H2 自动竞速选更快者（引擎竞速），大陆也不强制 H2 拖速度；
  // 只有用户明确偏好 H2 时才由 Buff 层强制。
  return 'automatic';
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
List<WarpEndpointCandidate>? _expandedCandidatesCache;

List<WarpEndpointCandidate> warpEndpointCandidatesExpanded(
    {bool lowLatencyHunt = true}) {
  if (!lowLatencyHunt) return warpEndpointCandidates;
  // 4000+ candidates with interpolated labels; rebuilding them for every
  // scan (and every key lookup map) is wasted allocation. Callers only
  // iterate, so one unmodifiable list is shared.
  final cached = _expandedCandidatesCache;
  if (cached != null) return cached;
  final out = <WarpEndpointCandidate>[];
  // 真穷举（v2.0）：引擎允许的全部组合——198/199 全段 .0-.255 ×
  // 全部 7 个端口（443+6 备用，不同端口 anycast 落点不同）= 3584；
  // IPv6 103/104 ::2-::255 × 443 + ::2/::10/::100 × 备用端口。
  // 旧版只铺 443 全段、备用端口步进 8，日本低延迟组合可能根本没测到。
  const ports = <int>[443, 8443, 4443, 2053, 2083, 2087, 2096];
  for (final port in ports) {
    for (final (seg, v6seg) in <(int, int)>[(199, 104), (198, 103)]) {
      for (var host = 0; host <= 255; host++) {
        out.add(WarpEndpointCandidate('162.159.$seg.$host',
            '2606:4700:$v6seg::$host', port,
            port == 443 ? '$seg.$host' : '$seg.$host · $port',
            h3: host >= 1 && host <= 2));
      }
    }
  }
  for (final (seg, v6seg) in <(int, int)>[(199, 104), (198, 103)]) {
    for (var host = 2; host <= 255; host++) {
      out.add(WarpEndpointCandidate('162.159.$seg.2',
          '2606:4700:$v6seg::$host', 443, 'IPv6 $v6seg::$host',
          ipv6Only: true));
    }
    for (final port in ports.skip(1)) {
      for (final host in <int>[2, 10, 100]) {
        out.add(WarpEndpointCandidate('162.159.$seg.2',
            '2606:4700:$v6seg::$host', port, 'IPv6 $v6seg::$host · $port',
            ipv6Only: true));
      }
    }
  }
  return _expandedCandidatesCache =
      List<WarpEndpointCandidate>.unmodifiable(out);
}

/// Cloudflare 日本机房 colo（trace 实测判定，绝不用 ipinfo 注册地冒充）。
const Set<String> warpJapanColos = <String>{'NRT', 'KIX', 'NGO', 'FUK', 'OKA', 'HND'};
const Map<String, String> warpColoZh = <String, String>{
  'NRT': '日本·东京成田', 'KIX': '日本·大阪关西', 'NGO': '日本·名古屋',
  'FUK': '日本·福冈', 'OKA': '日本·冲绳', 'HND': '日本·东京羽田',
  'ICN': '韩国·首尔仁川', 'GMP': '韩国·首尔金浦', 'PUS': '韩国·釜山',
  'CJU': '韩国·济州', 'TPE': '台湾·台北', 'TSA': '台湾·台北松山',
  'KHH': '台湾·高雄', 'RMQ': '台湾·台中', 'HKG': '香港', 'SIN': '新加坡',
};
/// v2.0 只认四国机房：日本/韩国/台湾/香港，trace colo 实测判定。
const Map<String, String> warpColoCountry = <String, String>{
  'NRT': '日本', 'KIX': '日本', 'NGO': '日本', 'FUK': '日本',
  'OKA': '日本', 'HND': '日本',
  'ICN': '韩国', 'GMP': '韩国', 'PUS': '韩国', 'CJU': '韩国',
  'TPE': '台湾', 'TSA': '台湾', 'KHH': '台湾', 'RMQ': '台湾',
  'HKG': '香港',
};
const List<String> warpTargetCountries = <String>['日本', '韩国', '台湾', '香港'];
const Map<String, String> warpCountryFlag = <String, String>{
  '日本': '🇯🇵', '韩国': '🇰🇷', '台湾': '🇹🇼', '香港': '🇭🇰',
};
String? warpCountryOfColo(String? colo) =>
    colo == null ? null : warpColoCountry[colo.toUpperCase()];
bool warpIsTargetColo(String? colo) => warpCountryOfColo(colo) != null;
bool warpIsJapanColo(String? colo) =>
    colo != null && warpJapanColos.contains(colo.toUpperCase());
String warpColoLabel(String? colo) => colo == null || colo.isEmpty
    ? '机房未确认'
    : '${warpColoZh[colo.toUpperCase()] ?? colo.toUpperCase()} ($colo)';

/// 严格低延迟排名：最低延迟为主，抖动/丢包重罚，其余偏好只作微调。
double warpLatencyScore(WarpEndpointProbe p) {
  final min = p.minMs; if (min == null) return double.infinity;
  return min + (p.avgMs! - min) * 0.5 + p.jitterMs * 2 + p.lossPercent * 10;
}

/// WARP Buff（v1.8）：与 OpenVPN TCP/UDP Buff 独立叠加，可同时开。
class WarpBuffSettings {
  const WarpBuffSettings({
    this.preset = 'allround',
    this.lowLatencyHunt = true, // 扩候选两段式找 ~50ms
    this.targetMs = 50, // 目标延迟，达标高亮
    this.preferH3 = false, // 偏好 H3/QUIC（与偏好 H2 互斥）
    this.preferH2 = false, // 偏好 H2/TCP（大陆抗封锁）
    this.prefer443 = true, // 443 端口优先
    this.ipv6Prefer = false, // IPv6 可达加分更多
    this.sameCountry = '', // 空=日韩台港四国；填国家名=只看该国
    this.jitterGuard = true, // 抖动重罚，稳优先
    this.lossGuard = true, // 丢包重罚
    this.sticky = true, // 粘性防抖不乱跳
    this.failover = true, // 当前死了自动故障转移
    this.cacheResults = true, // 缓存探测结果，打开秒显
    this.retestMinutes = 2, // 自动复测间隔
    this.parallel = 24, // 并行探测并发（96 并发自造排队延迟，实测虚高）
    this.useMode = 'front', // front=前置链式 / standalone=单独节点直连出口
    this.masqueConnections = 8, // MASQUE 并行连接数（引擎上限 8，吞吐关键）
    this.mtu = 1400, // 隧道 MTU（越大开销越小，过大可能分片）
    this.congestion = 'bbr3', // QUIC 拥塞控制 cubic/reno/bbr/bbr3
    this.speedStreams = 8, // 测速并行流数
    this.watchdog = true, // 看门狗：健康检查+自动重连/故障转移
    this.autoFailover = true, // 当前日本节点劣化自动切下一个日本节点
    this.autoReconnect = true, // 意外断开自动重连
    this.continuousHunt = true, // 后台持续猎日本 ≤50ms（本页开启期间）
    this.autoSwitchTarget = true, // 猎到 ≤50ms 日本自动切换
    this.mtuAuto = true, // 按实测丢包/抖动自动选 MTU
    this.throughputAutoTune = true, // 测速后自动调并行/流数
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
  final String useMode;
  final int masqueConnections;
  final int mtu;
  final String congestion;
  final int speedStreams;
  final bool watchdog;
  final bool autoFailover;
  final bool autoReconnect;
  final bool continuousHunt;
  final bool autoSwitchTarget;
  final bool mtuAuto;
  final bool throughputAutoTune;

  bool get standalone => useMode == 'standalone';

  WarpBuffSettings copyWith({
    String? preset, bool? lowLatencyHunt, int? targetMs, bool? preferH3,
    bool? preferH2, bool? prefer443, bool? ipv6Prefer, String? sameCountry,
    bool? jitterGuard, bool? lossGuard, bool? sticky, bool? failover,
    bool? cacheResults, int? retestMinutes, int? parallel,
    String? useMode, int? masqueConnections, int? mtu, String? congestion,
    int? speedStreams, bool? watchdog, bool? autoFailover,
    bool? autoReconnect, bool? continuousHunt, bool? autoSwitchTarget,
    bool? mtuAuto, bool? throughputAutoTune,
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
        useMode: useMode ?? this.useMode,
        masqueConnections: masqueConnections ?? this.masqueConnections,
        mtu: mtu ?? this.mtu,
        congestion: congestion ?? this.congestion,
        speedStreams: speedStreams ?? this.speedStreams,
        watchdog: watchdog ?? this.watchdog,
        autoFailover: autoFailover ?? this.autoFailover,
        autoReconnect: autoReconnect ?? this.autoReconnect,
        continuousHunt: continuousHunt ?? this.continuousHunt,
        autoSwitchTarget: autoSwitchTarget ?? this.autoSwitchTarget,
        mtuAuto: mtuAuto ?? this.mtuAuto,
        throughputAutoTune: throughputAutoTune ?? this.throughputAutoTune,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'preset': preset, 'lowLatencyHunt': lowLatencyHunt,
        'targetMs': targetMs, 'preferH3': preferH3, 'preferH2': preferH2,
        'prefer443': prefer443, 'ipv6Prefer': ipv6Prefer,
        'sameCountry': sameCountry, 'jitterGuard': jitterGuard,
        'lossGuard': lossGuard, 'sticky': sticky, 'failover': failover,
        'cacheResults': cacheResults, 'retestMinutes': retestMinutes,
        'parallel': parallel, 'useMode': useMode,
        'masqueConnections': masqueConnections, 'mtu': mtu,
        'congestion': congestion, 'speedStreams': speedStreams,
        'watchdog': watchdog, 'autoFailover': autoFailover,
        'autoReconnect': autoReconnect, 'continuousHunt': continuousHunt,
        'autoSwitchTarget': autoSwitchTarget, 'mtuAuto': mtuAuto,
        'throughputAutoTune': throughputAutoTune,
      };

  static WarpBuffSettings fromJson(Object? raw) {
    if (raw is! Map) return const WarpBuffSettings();
    const d = WarpBuffSettings();
    bool b(String k, bool v) => raw[k] is bool ? raw[k] as bool : v;
    int i(String k, int v) => raw[k] is num && (raw[k] as num).isFinite
        ? (raw[k] as num).toInt()
        : v;
    return WarpBuffSettings(
      preset: raw['preset'] is String ? raw['preset'] as String : d.preset,
      lowLatencyHunt: b('lowLatencyHunt', d.lowLatencyHunt),
      targetMs: i('targetMs', d.targetMs).clamp(1, 10000),
      preferH3: b('preferH3', d.preferH3), preferH2: b('preferH2', d.preferH2),
      prefer443: b('prefer443', d.prefer443),
      ipv6Prefer: b('ipv6Prefer', d.ipv6Prefer),
      sameCountry: raw['sameCountry'] is String
          ? raw['sameCountry'] as String : d.sameCountry,
      jitterGuard: b('jitterGuard', d.jitterGuard),
      lossGuard: b('lossGuard', d.lossGuard), sticky: b('sticky', d.sticky),
      failover: b('failover', d.failover),
      cacheResults: b('cacheResults', d.cacheResults),
      retestMinutes: i('retestMinutes', d.retestMinutes).clamp(1, 1440),
      parallel: i('parallel', d.parallel).clamp(1, 128),
      useMode: raw['useMode'] == 'standalone' ? 'standalone' : 'front',
      masqueConnections: i('masqueConnections', d.masqueConnections).clamp(1, 8),
      mtu: i('mtu', d.mtu).clamp(1280, 9000),
      congestion: const <String>{'cubic', 'reno', 'bbr', 'bbr3'}
              .contains(raw['congestion'])
          ? raw['congestion'] as String
          : d.congestion,
      speedStreams: i('speedStreams', d.speedStreams).clamp(1, 8),
      watchdog: b('watchdog', d.watchdog),
      autoFailover: b('autoFailover', d.autoFailover),
      autoReconnect: b('autoReconnect', d.autoReconnect),
      continuousHunt: b('continuousHunt', d.continuousHunt),
      autoSwitchTarget: b('autoSwitchTarget', d.autoSwitchTarget),
      mtuAuto: b('mtuAuto', d.mtuAuto),
      throughputAutoTune: b('throughputAutoTune', d.throughputAutoTune),
    );
  }
}

/// 五档通用预设（大陆/普通同一套）：每档真改引擎/探测参数，
/// 套用时界面立即写引擎（并行/MTU/拥塞/传输），不是标签。
WarpBuffSettings warpBuffPreset(String id, WarpBuffSettings cur) {
  final mapped = switch (id) {
    'daily' => 'stable',
    'lowlat' => 'latency',
    'turbo' || 'extreme' => 'speed',
    'china' => 'antiblock',
    _ => id,
  };
  final base = const WarpBuffSettings()
      .copyWith(useMode: cur.useMode, sameCountry: cur.sameCountry, preset: mapped);
  return switch (mapped) {
    'speed' => base.copyWith(preferH3: true, masqueConnections: 8,
        mtu: 1400, congestion: 'bbr3', speedStreams: 8),
    'latency' => base.copyWith(parallel: 16, masqueConnections: 4,
        mtu: 1360, congestion: 'bbr3', sticky: false),
    'antiblock' => base.copyWith(preferH2: true, prefer443: true,
        masqueConnections: 4, mtu: 1360, congestion: 'bbr3'),
    'stable' => base.copyWith(masqueConnections: 4, mtu: 1360,
        congestion: 'bbr3', retestMinutes: 5),
    _ => base.copyWith(preset: 'allround', masqueConnections: 6),
  };
}

const List<(String, String, String)> warpBuffPresets =
    <(String, String, String)>[
  ('speed', '速度', 'H3+并行8+MTU1400+BBRv3，上下行拉满'),
  ('latency', '延迟', '低并发准测+≤50ms持续猎取自动切，延迟最低'),
  ('antiblock', '抗封锁', 'H2/TCP443+备用端口，大陆/普通通用'),
  ('stable', '稳定', '粘性+看门狗+故障转移，不断线优先'),
  ('allround', '综合', '默认：四项均衡，优化全开'),
];

List<String> warpBuffConflicts(WarpBuffSettings w) {
  final out = <String>[];
  if (w.preferH3 && w.preferH2) {
    out.add('偏好 H3 与偏好 H2 互斥：评分时 H2 优先（连接率），关掉一个更明确。');
  }
  if (w.sameCountry.isNotEmpty) {
    out.add('只显示「${w.sameCountry}」：以直连端点查 Cloudflare trace 的'
        '实测机房 colo 为准（NRT/KIX/NGO/FUK 等），不用 ipinfo 注册地冒充；'
        '非日本/未确认单独折叠，0 个如实显示并自动扩扫。');
  }
  if (w.masqueConnections > 4) {
    out.add('MASQUE 并行 ${w.masqueConnections}：吞吐更高但更耗电/发热，'
        '弱网可能互相抢带宽；日常 4 已够，极速再开 6-8。');
  }
  if (w.mtu > 1400) {
    out.add('MTU ${w.mtu} 偏大：部分线路会分片甚至黑洞丢包，'
        '连不上/卡顿先降回 1400 或 1360。');
  }
  if (w.preferH2) {
    out.add('偏好 H2 时拥塞控制（BBR 等）只作用于 QUIC/H3，'
        'H2 走 TCP 栈自身拥塞控制，吞吐通常低于 H3。');
  }
  if (!w.watchdog) out.add('关看门狗：节点劣化/断开不会自动切日本备用或重连。');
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
  // v2.0 去掉国家/达标假加分：排名只看实测延迟/抖动/丢包。
  return s;
}

List<WarpEndpointProbe> rankWarpBuff(List<WarpEndpointProbe> probes,
    int? ovpnMs, WarpBuffSettings w,
    {bool china = false, Map<String, String> countryByKey = const {}}) {
  return _rankByScore(
    probes,
    (p) => warpBuffScore(p, ovpnMs, w,
        china: china, country: countryByKey[p.candidate.key] ?? ''),
  );
}

/// H2 / H3 分组（手动选择列表）：H3=.1/.2 且 QUIC 有响应或可测；
/// 其余归 H2。组内已按 Buff 分排序。
({List<WarpEndpointProbe> h3, List<WarpEndpointProbe> h2}) warpH2H3Groups(
    List<WarpEndpointProbe> ranked) {
  final h3 = <WarpEndpointProbe>[];
  final h2 = <WarpEndpointProbe>[];
  for (final probe in ranked) {
    (probe.candidate.h3 ? h3 : h2).add(probe);
  }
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


/// 四国节点排名：只留日韩台港 colo，严格延迟升序（最低延迟为主）。
List<WarpEndpointProbe> rankWarpTarget(
    List<WarpEndpointProbe> probes, Map<String, String> coloByKey) {
  return _rankByScore(
    probes.where((p) => warpIsTargetColo(coloByKey[p.candidate.key])),
    warpLatencyScore,
  );
}

/// 按国家分组（日韩台港固定序），组内延迟升序；空组不出现。
Map<String, List<WarpEndpointProbe>> warpTargetCountryGroups(
    List<WarpEndpointProbe> probes, Map<String, String> coloByKey) {
  final ranked = rankWarpTarget(probes, coloByKey);
  final byCountry = <String, List<WarpEndpointProbe>>{};
  for (final probe in ranked) {
    final country = warpCountryOfColo(coloByKey[probe.candidate.key]);
    if (country != null) {
      byCountry.putIfAbsent(country, () => <WarpEndpointProbe>[]).add(probe);
    }
  }
  return <String, List<WarpEndpointProbe>>{
    for (final country in warpTargetCountries)
      if (byCountry[country] case final group? when group.isNotEmpty)
        country: group,
  };
}

/// 达标节点：四国 colo 且最低延迟 ≤ target（默认 50ms）。其余不算达标，
/// 界面单独诚实显示，不混进达标区。
List<WarpEndpointProbe> warpQualified(
    List<WarpEndpointProbe> probes, Map<String, String> coloByKey,
    {int targetMs = 50}) {
  return rankWarpTarget(probes, coloByKey)
      .where((p) => (p.minMs ?? 9999) <= targetMs)
      .toList();
}

/// 隧道内实测吞吐（speed.cloudflare.com 上下行，测速时走当前隧道出口）。
/// 没测过就没有数据，绝不估算冒充。
class WarpSpeedResult {
  const WarpSpeedResult({
    required this.endpointKey,
    required this.downMbps,
    required this.upMbps,
    required this.atMs,
  });
  final String endpointKey;
  final double downMbps;
  final double upMbps;
  final int atMs;
  double get totalMbps => downMbps + upMbps;
  String get label =>
      '↓${downMbps.toStringAsFixed(1)} ↑${upMbps.toStringAsFixed(1)} Mbps';
  Map<String, Object?> toJson() => <String, Object?>{
        'key': endpointKey, 'down': downMbps, 'up': upMbps, 'at': atMs,
      };
  static WarpSpeedResult? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final key = raw['key'];
    final down = raw['down'];
    final up = raw['up'];
    if (key is! String ||
        down is! num ||
        up is! num ||
        !down.isFinite ||
        !up.isFinite ||
        down < 0 ||
        up < 0) {
      return null;
    }
    return WarpSpeedResult(
      endpointKey: key,
      downMbps: down.toDouble(),
      upMbps: up.toDouble(),
      atMs: raw['at'] is num ? (raw['at'] as num).toInt() : 0,
    );
  }
}

/// 综合分（越低越好）：严格延迟为主，实测吞吐作大额奖励（封顶防单项碾压）。
/// 未测速节点只按延迟，不奖不罚。
double warpCombinedScore(WarpEndpointProbe p, WarpSpeedResult? speed) {
  final base = warpLatencyScore(p);
  if (base.isInfinite || speed == null) return base;
  final bonus = (speed.totalMbps * 0.15).clamp(0.0, 60.0);
  return base - bonus;
}

/// 日本节点综合排名：只留 trace 实测日本 colo，按延迟+实测吞吐排。
List<WarpEndpointProbe> rankWarpJapan(
  List<WarpEndpointProbe> probes,
  Map<String, String> coloByKey,
  Map<String, WarpSpeedResult> speedByKey,
) {
  return _rankByScore(
    probes.where((p) => warpIsJapanColo(coloByKey[p.candidate.key])),
    (p) => warpCombinedScore(p, speedByKey[p.candidate.key]),
  );
}

/// 故障转移下一个日本节点：排名中当前之后的第一个可达；当前不在榜取榜首。
WarpEndpointProbe? warpNextJapanFailover(
    List<WarpEndpointProbe> rankedJapan, String currentKey) {
  final reachable =
      rankedJapan.where((p) => p.avgMs != null).toList(growable: false);
  if (reachable.isEmpty) return null;
  final idx = reachable.indexWhere((p) => p.candidate.key == currentKey);
  if (idx < 0) return reachable.first;
  if (idx + 1 < reachable.length) return reachable[idx + 1];
  return reachable.length > 1 ? reachable.first : null;
}

enum WarpWatchdogAction { none, reconnect, failover }

/// 看门狗判定（纯函数）：意外断开/错误→重连；当前节点连续劣化
/// （不可达/丢包≥40%/抖动>80ms/延迟>目标3倍）达阈值→切下一个日本节点。
/// 粘性原则：只是有更好的节点不触发，只有当前真的变差才切。
WarpWatchdogAction warpWatchdogDecide({
  required bool expectConnected,
  required bool isConnected,
  required bool isError,
  required WarpBuffSettings settings,
  int? currentAvgMs,
  int jitterMs = 0,
  int lossPercent = 0,
  int consecutiveBad = 0,
  int badThreshold = 2,
}) {
  if (!settings.watchdog || !expectConnected) return WarpWatchdogAction.none;
  if (isError || !isConnected) {
    return settings.autoReconnect
        ? WarpWatchdogAction.reconnect
        : WarpWatchdogAction.none;
  }
  final bad = currentAvgMs == null ||
      lossPercent >= 40 ||
      jitterMs > 80 ||
      currentAvgMs > settings.targetMs * 3;
  if (bad && consecutiveBad >= badThreshold && settings.autoFailover) {
    return WarpWatchdogAction.failover;
  }
  return WarpWatchdogAction.none;
}

/// 当前节点本轮是否劣化（看门狗计数用）。
bool warpCurrentDegraded(int? avgMs, int jitterMs, int lossPercent,
        WarpBuffSettings settings) =>
    avgMs == null ||
    lossPercent >= 40 ||
    jitterMs > 80 ||
    avgMs > settings.targetMs * 3;

/// ≤50ms 硬目标判定与自动切换（纯函数）：猎到日本 ≤target 且当前不是
/// 同等达标节点（或新节点快 ≥15ms）才切，避免无谓重连。
bool warpShouldAutoSwitchTarget({
  required WarpEndpointProbe? current,
  required WarpEndpointProbe bestJapan,
  required int targetMs,
}) {
  final bestMs = bestJapan.minMs;
  if (bestMs == null || bestMs > targetMs) return false;
  if (current == null || current.minMs == null) return true;
  if (current.candidate.key == bestJapan.candidate.key) return false;
  return current.minMs! > targetMs || current.minMs! - bestMs >= 15;
}

/// MTU 自动选（诚实版：Dart 层无法发 DF 探包测 PMTU，不假装实测）：
/// 按当前节点实测丢包/抖动选——干净线路 1420 降开销，一般 1400，
/// 抖动/丢包明显降 1360 保稳定，严重 1280 保命。
int warpAutoMtu({required int lossPercent, required int jitterMs}) {
  if (lossPercent >= 20 || jitterMs > 80) return 1280;
  if (lossPercent > 0 || jitterMs > 25) return 1360;
  if (jitterMs <= 8) return 1420;
  return 1400;
}

/// 吞吐自动调：实测总吞吐低且并行未满→升并行；已满则保持。
/// 返回建议的 MASQUE 并行数（1-8）。
int warpAutoTuneConnections({
  required int current,
  required double totalMbps,
}) {
  if (totalMbps < 150 && current < 8) return (current + 2).clamp(1, 8);
  return current.clamp(1, 8);
}

/// v2.0.9 极速探测分工：快筛只负责找候选（高并发竞速、短超时），
/// 达标判定只认低并发精测（丢首样本、多采样）+ trace 机房，准确度不降。
/// 核心集先测：缓存命中 + 443 全段 + 备用端口代表主机，约 650 个，
/// 猎到足够 ≤50ms 就早停，不再把 4600 个全测完才显示。
bool warpIsCoreCandidate(WarpEndpointCandidate c, Set<String> cachedKeys) {
  if (cachedKeys.contains(c.key)) return true;
  if (c.ipv6Only) {
    final host = int.tryParse(c.ipv6.split('::').last) ?? 999;
    return c.port == 443 && const <int>{2, 10, 100}.contains(host);
  }
  if (c.port == 443) return true;
  final host = int.tryParse(c.ipv4.split('.').last) ?? 999;
  return const <int>{1, 2, 3, 5, 10, 20, 50, 100}.contains(host);
}

/// 探测顺序：缓存（上次好节点大概率还好）→ 443 H3 → 443 → 备用 H3
/// → 备用 → IPv6；同档按主机号交错两段，避免先测完一整段才轮到另一段。
List<WarpEndpointCandidate> warpProbeOrder(
    List<WarpEndpointCandidate> candidates, Set<String> cachedKeys) {
  int tier(WarpEndpointCandidate c) {
    if (cachedKeys.contains(c.key)) return 0;
    if (c.ipv6Only) return 5;
    if (c.port == 443) return c.h3 ? 1 : 2;
    return c.h3 ? 3 : 4;
  }
  int hostOf(WarpEndpointCandidate c) =>
      int.tryParse((c.ipv6Only ? c.ipv6.split('::').last
          : c.ipv4.split('.').last)) ?? 999;
  final out = List<WarpEndpointCandidate>.of(candidates);
  out.sort((a, b) {
    final t = tier(a).compareTo(tier(b));
    if (t != 0) return t;
    final h = hostOf(a).compareTo(hostOf(b));
    if (h != 0) return h;
    return a.port.compareTo(b.port);
  });
  return out;
}

/// 早停判定：已精测确认的四国达标节点够手动选（≥8）立即停；
/// ≥3 个且最优达标也停（继续全扫收益低、耗时大）；其余继续扩扫。
bool warpProbeEarlyExit({
  required int qualifiedCount,
  required int? bestQualifiedMs,
  required int targetMs,
}) {
  if (qualifiedCount >= 8) return true;
  return qualifiedCount >= 3 &&
      bestQualifiedMs != null &&
      bestQualifiedMs <= targetMs;
}
