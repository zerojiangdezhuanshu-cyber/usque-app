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

  /// .1/::1 只服务普通 HTTPS 证书 + QUIC，引擎 H2 候选明确排除 .1：
  /// QUIC 未实测通时选它等于选一个 H2 连不上的端点。只认真实 WARP
  /// 网段（198/199、103/104），不误伤其他地址的 .1。
  bool get isDotOne => ipv6Only
      ? ipv6 == '2606:4700:103::1' || ipv6 == '2606:4700:104::1'
      : ipv4 == '162.159.198.1' || ipv4 == '162.159.199.1';
}

/// 已保存 profile 的端点身份：IPv6 候选保存时 ipv4 填同段 .2 回退、
/// ipv6 填 ::host（host≠2），与普通 .2 候选（ipv6=::2）靠此区分。
/// 测速/看门狗/当前节点判定共用，避免多个 IPv6 节点共用同一
/// ipv4:port key 互相冒充。普通候选 ipv6 主机号与 ipv4 相同。
bool _profileIsIpv6Only(String ipv4, String ipv6) {
  final v4Host = int.tryParse(ipv4.split('.').last);
  final v6Host =
      ipv6.contains('::') ? int.tryParse(ipv6.split('::').last) : null;
  return (ipv6.startsWith('2606:4700:103::') ||
          ipv6.startsWith('2606:4700:104::')) &&
      v4Host == 2 &&
      v6Host != null &&
      v6Host != 2;
}

String warpEndpointKeyForProfile(
        {required String ipv4, required String ipv6, required int port}) =>
    _profileIsIpv6Only(ipv4, ipv6) ? '[$ipv6]:$port' : '$ipv4:$port';

String warpProbeHostForProfile(
        {required String ipv4, required String ipv6}) =>
    _profileIsIpv6Only(ipv4, ipv6) ? ipv6 : ipv4;

/// 探测路径护栏（纯函数）：Dart socket 没有物理网络绑定 API（引擎的
/// protector 只管引擎 socket），隧道连接/连接中时探测流量可能走隧道。
/// 手动探测：放行但必须警告且结果打「隧道内探测」标；后台静默探测
/// （持续猎取/看门狗复测）：同样打标，且不许据此宣称达标或自动切换
/// （见 warpIsQualified / warpShouldAutoSwitchTarget）。
enum WarpProbeGuard { clear, warnTunnel }

WarpProbeGuard warpProbeGuard(
        {required bool tunnelConnected, required bool tunnelTransitional}) =>
    (tunnelConnected || tunnelTransitional)
        ? WarpProbeGuard.warnTunnel
        : WarpProbeGuard.clear;

const String warpProbeTunnelWarning =
    '⚠️ 当前隧道已连接/连接中，Dart 探测无物理网络绑定，流量可能走隧道：'
    '延迟含隧道开销、trace 机房可能是隧道出口，结果只作参考、'
    '不算达标、不会自动切换；断开隧道后重测才是直连实测。'
    '且本探测为 TCP+trace 筛选，未做 MASQUE 握手验证。';

const String warpProbeUnverifiedNote =
    '节点为 TCP+trace 筛选结果，未做 MASQUE 握手验证（连接时引擎握手为准）。';

/// Cloudflare trace 响应严格解析：证书为探测而放行，内容必须自证——
/// 状态行 HTTP 200、body 内整行 `h=www.cloudflare.com`、整行锚定
/// `colo=XXX`（且以换行结尾，防截断/头部注入/子串冒充）。任一不符
/// 返回 null，绝不拿可疑 colo 标四国。
String? parseWarpTraceColo(String response) {
  final lines = response.split(RegExp(r'\r?\n'));
  if (lines.isEmpty ||
      !RegExp(r'^HTTP/1\.[01] 200(?: |$)').hasMatch(lines.first)) {
    return null;
  }
  final bodyStart = lines.indexWhere((line) => line.isEmpty);
  if (bodyStart < 0) return null;
  final body = lines.sublist(bodyStart + 1);
  // h/colo 行必须已被完整接收（后面还有换行），截断的尾行不算。
  final terminated = body.length > 1 ? body.sublist(0, body.length - 1) : body;
  if (!terminated.contains('h=www.cloudflare.com')) return null;
  final colos = <String>{
    for (final line in terminated)
      if (RegExp(r'^colo=[A-Z]{3}$').hasMatch(line)) line.substring(5),
  };
  return colos.length == 1 ? colos.single : null;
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
    this.masqueVerified = false,
    this.probedViaTunnel = false,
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

  /// 真 MASQUE 握手（QUIC/TLS+SPKI pin）验证是否通过。Dart 层探测
  /// 只有 TCP 连接+trace colo+QUIC Initial 响应，拿不到引擎身份与
  /// 物理网络绑定的 socket，永远不许把自己标成已验证；此字段只为
  /// 将来原生握手探针回填预留，默认 false 即「未验证」徽标。
  final bool masqueVerified;

  /// 探测时隧道已连接/连接中：Dart socket 无物理网络绑定，流量可能
  /// 走隧道，延迟含隧道开销、trace colo 可能是隧道出口机房。此类
  /// 结果只作参考，不算达标、不触发自动切换（手动选仍可）。
  final bool probedViaTunnel;

  /// 诚实徽标：未做 MASQUE 握手验证就明说，隧道内探测再加一层。
  String get verificationBadge => masqueVerified
      ? 'MASQUE握手已验证'
      : probedViaTunnel
          ? '隧道内探测·MASQUE未验证'
          : 'MASQUE未验证';

  int get lossPercent => attempts <= 0
      ? 100
      : ((attempts - samplesMs.length).clamp(0, attempts) * 100 ~/ attempts);
  int? get avgMs => samplesMs.isEmpty
      ? null
      : samplesMs.reduce((a, b) => a + b) ~/ samplesMs.length;
  int? get minMs =>
      samplesMs.isEmpty ? null : samplesMs.reduce((a, b) => a < b ? a : b);

  /// 中位数：偶发一个低样本拉不动它，不稳定节点不能靠 min 冒充低延迟。
  int? get medianMs {
    if (samplesMs.isEmpty) return null;
    final sorted = List<int>.of(samplesMs)..sort();
    final mid = sorted.length ~/ 2;
    return sorted.length.isOdd
        ? sorted[mid]
        : (sorted[mid - 1] + sorted[mid]) ~/ 2;
  }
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

  /// 真 H3：候选支持 QUIC 且实测有响应（来源已校验）。光 .1/.2 标志
  /// 不算，QUIC 被封时它实际只能走 H2。
  bool get quicOk => candidate.h3 && udpResponded == true;

  /// 可被自动/手动选中：.1 只有 QUIC 实测通才可选（走 H3），
  /// 否则 H2 连不上，绝不进选择名单冒充可用节点。
  bool get endpointSelectable => !candidate.isDotOne || quicOk;

  String get label => '${candidate.label} · ${candidate.key}';
  String detail(int? ovpnMs, {bool china = false}) {
    final avg = avgMs;
    if (avg == null) return '不可达（丢包 $lossPercent%）';
    return '延迟 ${avg}ms（p95 ${p95Ms}）· 抖动 ${jitterMs}ms · 丢包 $lossPercent%'
        '${candidate.h3 ? ' · QUIC${quicOk ? '通' : '未响应'}' : ' · 仅H2'}'
        '${ipv6Ms != null ? ' · IPv6 ${ipv6Ms}ms' : ''}'
        ' · 分 ${score(ovpnMs, china: china).round()}'
        '${ovpnMs != null ? ' · 全路径估 ${(avg + ovpnMs)}ms' : ''}'
        ' · $verificationBadge';
  }
}

/// Scores are computed once per probe, not once per comparison: score()
/// re-derives avg/p95/jitter from the samples on every call.
/// 稳定 tie-break：同分依次比最低/平均/丢包/抖动/443 优先/端点 key，
/// 输入顺序不同结果也一致（Dart sort 不稳定，同分乱序会让自动选择跳）。
int compareWarpProbes(
    WarpEndpointProbe a, WarpEndpointProbe b, double scoreA, double scoreB) {
  var c = scoreA.compareTo(scoreB);
  if (c != 0) return c;
  c = (a.medianMs ?? 1 << 30).compareTo(b.medianMs ?? 1 << 30);
  if (c != 0) return c;
  c = (a.minMs ?? 1 << 30).compareTo(b.minMs ?? 1 << 30);
  if (c != 0) return c;
  c = (a.avgMs ?? 1 << 30).compareTo(b.avgMs ?? 1 << 30);
  if (c != 0) return c;
  c = a.lossPercent.compareTo(b.lossPercent);
  if (c != 0) return c;
  c = a.jitterMs.compareTo(b.jitterMs);
  if (c != 0) return c;
  c = (a.candidate.port == 443 ? 0 : 1)
      .compareTo(b.candidate.port == 443 ? 0 : 1);
  if (c != 0) return c;
  return a.candidate.key.compareTo(b.candidate.key);
}

List<WarpEndpointProbe> _rankByScore(
  Iterable<WarpEndpointProbe> probes,
  double Function(WarpEndpointProbe probe) scoreOf,
) {
  final scored = <(WarpEndpointProbe, double)>[
    for (final probe in probes) (probe, scoreOf(probe)),
  ]..sort((a, b) => compareWarpProbes(a.$1, b.$1, a.$2, b.$2));
  return [for (final entry in scored) entry.$1];
}

List<WarpEndpointProbe> rankWarpEndpoints(
        List<WarpEndpointProbe> probes, int? ovpnMs,
        {bool china = false}) =>
    _rankByScore(probes, (p) => p.score(ovpnMs, china: china));

/// 故障转移名单：排名前 [n] 个可达端点，当前死了按序顶上。
List<WarpEndpointProbe> warpFailoverList(List<WarpEndpointProbe> ranked,
        {int n = 5}) =>
    ranked
        .where((p) => p.avgMs != null && p.endpointSelectable)
        .take(n)
        .toList();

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

/// 传输建议只看选中的那个节点（不是榜里任意节点 QUIC 通就自动竞速：
/// 选中 H2 节点却开自动，引擎会对它白等 QUIC 超时）。
/// 选中节点 QUIC 实测通→自动竞速，偏好 H3→http3，偏好 H2 或 QUIC
/// 未响应→http2。返回 'automatic' / 'http2' / 'http3'。
String warpTransportAdvice(WarpEndpointProbe selected,
    {bool china = false, WarpBuffSettings? settings}) {
  // .1 只有 H3 一条活路：自动竞速的 H2 腿必然失败、强制 H2 更连不上，
  // 选中它（QUIC 已实测通）就只能 http3，偏好也压不过可用性。
  if (selected.candidate.isDotOne) {
    return selected.quicOk ? 'http3' : 'http2';
  }
  // 抗封锁预设（china）真强制 H2，不被选中节点的 QUIC 通/自动竞速覆盖。
  if (china || (settings?.preferH2 ?? false)) return 'http2';
  if (!selected.quicOk) return 'http2';
  if (settings?.preferH3 ?? false) return 'http3';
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
  // 真穷举（v2.0）：引擎允许的全部组合——198/199 全段 × 全部 7 个
  // 端口（443+6 备用，不同端口 anycast 落点不同）；IPv6 103/104
  // ::2-::254 × 443 + ::2/::10/::100 × 备用端口。.0（网段地址）与
  // .255（广播）不是可用端点，排除不浪费探测。旧版只铺 443 全段、
  // 备用端口步进 8，日本低延迟组合可能根本没测到。
  const ports = <int>[443, 8443, 4443, 2053, 2083, 2087, 2096];
  for (final port in ports) {
    for (final (seg, v6seg) in <(int, int)>[(199, 104), (198, 103)]) {
      for (var host = 1; host <= 254; host++) {
        out.add(WarpEndpointCandidate('162.159.$seg.$host',
            '2606:4700:$v6seg::$host', port,
            port == 443 ? '$seg.$host' : '$seg.$host · $port',
            h3: host >= 1 && host <= 2));
      }
    }
  }
  for (final (seg, v6seg) in <(int, int)>[(199, 104), (198, 103)]) {
    for (var host = 2; host <= 254; host++) {
      out.add(WarpEndpointCandidate('162.159.$seg.2',
          '2606:4700:$v6seg::$host', 443, 'IPv6 $v6seg::$host',
          h3: host == 2, ipv6Only: true));
    }
    for (final port in ports.skip(1)) {
      for (final host in <int>[2, 10, 100]) {
        out.add(WarpEndpointCandidate('162.159.$seg.2',
            '2606:4700:$v6seg::$host', port, 'IPv6 $v6seg::$host · $port',
            h3: host == 2, ipv6Only: true));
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

/// 严格低延迟排名：中位数为主（偶发低样本拉不动），平均高出中位数的
/// 部分再罚，抖动/丢包重罚——[30,70,70,70,70] 不能压过稳定 ≤50。
double warpLatencyScore(WarpEndpointProbe p) {
  final median = p.medianMs;
  if (median == null) return double.infinity;
  final spread = p.avgMs! - median;
  return median +
      (spread > 0 ? spread * 0.5 : 0) +
      p.jitterMs * 2 +
      p.lossPercent * 10;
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
      // Unknown preset/country from a corrupt or newer save must not
      // silently filter every node out (sameCountry) or mislabel the UI.
      preset: const <String>{
                'speed', 'latency', 'antiblock', 'stable', 'allround',
                'custom',
              }.contains(raw['preset'])
          ? raw['preset'] as String
          : d.preset,
      lowLatencyHunt: b('lowLatencyHunt', d.lowLatencyHunt),
      targetMs: i('targetMs', d.targetMs).clamp(1, 10000),
      preferH3: b('preferH3', d.preferH3), preferH2: b('preferH2', d.preferH2),
      prefer443: b('prefer443', d.prefer443),
      ipv6Prefer: b('ipv6Prefer', d.ipv6Prefer),
      sameCountry: const <String>{'', '日本', '韩国', '台湾', '香港'}
              .contains(raw['sameCountry'])
          ? raw['sameCountry'] as String
          : d.sameCountry,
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
  final base = const WarpBuffSettings().copyWith(
      useMode: cur.useMode, sameCountry: cur.sameCountry, preset: mapped,
      failover: cur.failover, watchdog: cur.watchdog,
      autoFailover: cur.autoFailover, autoReconnect: cur.autoReconnect,
      sticky: cur.sticky);
  return switch (mapped) {
    'speed' => base.copyWith(preferH3: true, masqueConnections: 8,
        mtu: 1400, congestion: 'bbr3', speedStreams: 8),
    'latency' => base.copyWith(parallel: 16, masqueConnections: 4,
        mtu: 1360, congestion: 'bbr3'),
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

/// Buff 偏好调整量（自动选择与 Buff 评分共用）：只认实测——偏好 H2
/// 只罚真 QUIC 通的节点（QUIC 已被封的 .1/.2 实际走 H2，不罚）；
/// IPv6 优先认 IPv6 节点本身或 IPv6 可达实测。
double warpBuffAdjust(WarpEndpointProbe p, WarpBuffSettings w) {
  var s = 0.0;
  if (w.preferH2 && p.quicOk) s += 25;
  if (w.preferH3 && !w.preferH2 && p.quicOk) s -= 25;
  if (w.prefer443 && p.candidate.port != 443) s += 20;
  if (w.ipv6Prefer && (p.ipv6Ms != null || p.candidate.ipv6Only)) s -= 15;
  if (w.jitterGuard) s += p.jitterMs * 1.5;
  if (w.lossGuard) s += p.lossPercent * 8;
  return s;
}

/// Buff 加权评分（越低越好），在基础分上叠加偏好。
double warpBuffScore(WarpEndpointProbe p, int? ovpnMs, WarpBuffSettings w,
    {bool china = false, String country = ''}) {
  final s = p.score(ovpnMs, china: china);
  if (s.isInfinite) return s;
  // v2.0 去掉国家/达标假加分：排名只看实测延迟/抖动/丢包+用户偏好。
  return s + warpBuffAdjust(p, w);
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

/// H2 / H3 分组（手动选择列表）：H3 只认 QUIC 实测有响应的节点；
/// .2 但 QUIC 未响应实际只能走 H2，归 H2 组不冒充；.1 QUIC 未通
/// H2 也连不上，直接排除不进手动名单。组内保序。
({List<WarpEndpointProbe> h3, List<WarpEndpointProbe> h2}) warpH2H3Groups(
    List<WarpEndpointProbe> ranked) {
  final h3 = <WarpEndpointProbe>[];
  final h2 = <WarpEndpointProbe>[];
  for (final probe in ranked) {
    if (!probe.endpointSelectable) continue;
    (probe.quicOk ? h3 : h2).add(probe);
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


/// 达标判定：最低、中位数、平均、丢包都过才算（最低偶发 30 但
/// 中位数/平均 70 的节点不是 ≤50ms 节点，不许混进达标区压过稳定
/// ≤50）。中位数与平均上限 target+20%（至少 +5ms），丢包 ≤20%。
/// 隧道内探测不算达标（延迟/机房都可能是隧道的，不是直连实测）；
/// [ignoreTunnel] 只供扫描早停计数保速度，不产生达标宣称/自动切换。
bool warpIsQualified(WarpEndpointProbe p, int targetMs,
    {bool ignoreTunnel = false}) {
  final min = p.minMs;
  final median = p.medianMs;
  final avg = p.avgMs;
  if (min == null || median == null || avg == null) return false;
  if (!p.endpointSelectable) return false;
  if (p.probedViaTunnel && !ignoreTunnel) return false;
  final cap = targetMs + (targetMs ~/ 5 > 5 ? targetMs ~/ 5 : 5);
  return min <= targetMs &&
      median <= cap &&
      avg <= cap &&
      p.lossPercent <= 20;
}

/// 四国目标分：严格延迟 + Buff 偏好调整（自动选择用；纯展示排名不传
/// settings，保持纯延迟序）。
double warpTargetScore(WarpEndpointProbe p, WarpBuffSettings w) {
  final base = warpLatencyScore(p);
  return base.isInfinite ? base : base + warpBuffAdjust(p, w);
}

/// 四国节点排名：只留日韩台港 colo，严格延迟升序（最低延迟为主）；
/// 传 [settings] 时叠加 Buff 偏好（偏好 H2/H3/443/IPv6/抖动/丢包守护）。
List<WarpEndpointProbe> rankWarpTarget(
    List<WarpEndpointProbe> probes, Map<String, String> coloByKey,
    {WarpBuffSettings? settings}) {
  return _rankByScore(
    probes.where((p) =>
        p.endpointSelectable &&
        warpIsTargetColo(coloByKey[p.candidate.key])),
    settings == null
        ? warpLatencyScore
        : (p) => warpTargetScore(p, settings),
  );
}

/// 自动选择排名（分配最优/持续猎取/单独节点/看门狗备用共用）：四国
/// colo + sameCountry 筛选，达标节点整档优先（硬目标压过偏好），
/// 档内按延迟+Buff 偏好排，同分稳定 tie-break。
List<WarpEndpointProbe> warpAutoRanked(List<WarpEndpointProbe> probes,
    Map<String, String> coloByKey, WarpBuffSettings w) {
  // Scores/qualification computed once per probe, not per comparison:
  // warpTargetScore re-derives min/avg/jitter from the samples each call.
  final scored = <(WarpEndpointProbe, int, double)>[];
  for (final p in probes) {
    // .1 非 QUIC 通不进自动名单；偏好 H2 时 .1 即使 QUIC 通也不选
    // （它只能走 H3，与抗封锁强制 H2 冲突）。
    if (!p.endpointSelectable) continue;
    if (w.preferH2 && p.candidate.isDotOne) continue;
    final country = warpCountryOfColo(coloByKey[p.candidate.key]);
    if (country == null) continue;
    if (w.sameCountry.isNotEmpty && country != w.sameCountry) continue;
    scored.add(
        (p, warpIsQualified(p, w.targetMs) ? 0 : 1, warpTargetScore(p, w)));
  }
  scored.sort((a, b) {
    final tier = a.$2.compareTo(b.$2);
    return tier != 0 ? tier : compareWarpProbes(a.$1, b.$1, a.$3, b.$3);
  });
  return [for (final entry in scored) entry.$1];
}

/// 展示序：四国 colo 在前，组内严格延迟升序，同分稳定 tie-break。
List<WarpEndpointProbe> warpDisplayOrder(
    List<WarpEndpointProbe> probes, Map<String, String> coloByKey) {
  final scored = <(WarpEndpointProbe, int, double)>[
    for (final p in probes)
      (
        p,
        warpIsTargetColo(coloByKey[p.candidate.key]) ? 0 : 1,
        warpLatencyScore(p),
      ),
  ]..sort((a, b) {
      final tier = a.$2.compareTo(b.$2);
      return tier != 0
          ? tier
          : compareWarpProbes(a.$1, b.$1, a.$3, b.$3);
    });
  return [for (final entry in scored) entry.$1];
}

/// 看门狗备用名单：排名中当前之后的可达节点在前、之前的可达节点
/// 绕回在后（逐个复测，复测不过换下一个）；当前不在榜则全榜可达。
List<WarpEndpointProbe> warpFailoverBackups(
    List<WarpEndpointProbe> ranked, String currentKey) {
  final reachable = ranked
      .where((p) => p.avgMs != null && p.endpointSelectable)
      .toList(growable: false);
  final idx = reachable.indexWhere((p) => p.candidate.key == currentKey);
  if (idx < 0) return reachable;
  return <WarpEndpointProbe>[
    ...reachable.sublist(idx + 1),
    ...reachable.sublist(0, idx),
  ];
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

/// 达标节点：四国 colo 且最低/平均/丢包三项达标（默认 ≤50ms）。
/// 其余不算达标，界面单独诚实显示，不混进达标区。
List<WarpEndpointProbe> warpQualified(
    List<WarpEndpointProbe> probes, Map<String, String> coloByKey,
    {int targetMs = 50}) {
  return rankWarpTarget(probes, coloByKey)
      .where((p) => warpIsQualified(p, targetMs))
      .toList();
}

/// 探测完成后的展示排列（v2.6）：纯展示层派生排序，只重排调用方
/// 已分好的单个区（达标区 / 某国组 / 其他机房）内部顺序，不改探测
/// 列表本身，不喂给自动选择与故障转移名单。
enum WarpDisplaySort {
  latency,
  median,
  jitter,
  loss,
  throughput,
  countryColo,
  h3First,
  h2First,
  qualifiedFirst,
}

const List<(WarpDisplaySort, String)> warpDisplaySortOptions =
    <(WarpDisplaySort, String)>[
      (WarpDisplaySort.latency, '延迟最低'),
      (WarpDisplaySort.median, '中位延迟'),
      (WarpDisplaySort.jitter, '抖动最低'),
      (WarpDisplaySort.loss, '丢包最低'),
      (WarpDisplaySort.throughput, '吞吐最高'),
      (WarpDisplaySort.countryColo, '国家机房'),
      (WarpDisplaySort.h3First, 'H3优先'),
      (WarpDisplaySort.h2First, 'H2优先'),
      (WarpDisplaySort.qualifiedFirst, '达标优先'),
    ];

String warpDisplaySortLabel(WarpDisplaySort sort) =>
    warpDisplaySortOptions.firstWhere((e) => e.$1 == sort).$2;

/// 未知/损坏的持久化存值回退默认延迟序。
WarpDisplaySort warpDisplaySortFromName(String? name) =>
    WarpDisplaySort.values.firstWhere(
      (e) => e.name == name,
      orElse: () => WarpDisplaySort.latency,
    );

/// 对单个展示区按 [sort] 排列，返回新列表不改输入。所有排序尾部
/// 统一走延迟综合分 + [compareWarpProbes] 确定性 tie-break，输入序
/// 无关。未测/过期吞吐排在已测之后且不估算；单样本抖动 0 是假象，
/// 抖动序里垫底；达标档必须四国 colo + 真达标，其他机房快节点
/// 不冒充。分区结构（达标置顶/四国分组/其他折叠）由调用方保持。
List<WarpEndpointProbe> sortWarpDisplay(
  Iterable<WarpEndpointProbe> probes, {
  required WarpDisplaySort sort,
  required Map<String, String> coloByKey,
  Map<String, WarpSpeedResult> speedByKey = const {},
  int targetMs = 50,
  required int nowMs,
}) {
  int countryRank(WarpEndpointProbe p) {
    final country = warpCountryOfColo(coloByKey[p.candidate.key]);
    final index = country == null ? -1 : warpTargetCountries.indexOf(country);
    return index < 0 ? warpTargetCountries.length : index;
  }

  // Decorate once: median/jitter/score re-derive from samples per call.
  final decorated = <(WarpEndpointProbe, double, List<Object>)>[
    for (final p in probes)
      (
        p,
        warpLatencyScore(p),
        switch (sort) {
          WarpDisplaySort.latency => <Object>[
            p.minMs?.toDouble() ?? double.infinity,
          ],
          WarpDisplaySort.median => <Object>[
            p.medianMs?.toDouble() ?? double.infinity,
          ],
          WarpDisplaySort.jitter => <Object>[
            p.samplesMs.length >= 2 ? 0 : 1,
            p.jitterMs,
          ],
          WarpDisplaySort.loss => <Object>[p.lossPercent],
          WarpDisplaySort.throughput => () {
            final speed = speedByKey[p.candidate.key];
            final fresh = speed != null && warpSpeedFresh(speed, nowMs);
            return <Object>[
              fresh ? 0 : 1,
              fresh ? -speed.totalMbps : 0.0,
              fresh ? -speed.downMbps : 0.0,
            ];
          }(),
          WarpDisplaySort.countryColo => <Object>[
            countryRank(p),
            (coloByKey[p.candidate.key] ?? '').toUpperCase().isEmpty
                ? '\u{10FFFF}'
                : (coloByKey[p.candidate.key] ?? '').toUpperCase(),
          ],
          WarpDisplaySort.h3First => <Object>[p.quicOk ? 0 : 1],
          WarpDisplaySort.h2First => <Object>[p.quicOk ? 1 : 0],
          WarpDisplaySort.qualifiedFirst => <Object>[
            warpIsTargetColo(coloByKey[p.candidate.key]) &&
                    warpIsQualified(p, targetMs)
                ? 0
                : 1,
          ],
        },
      ),
  ];
  decorated.sort((a, b) {
    for (var i = 0; i < a.$3.length; i++) {
      final x = a.$3[i];
      final y = b.$3[i];
      final cmp = x is num && y is num
          ? x.compareTo(y)
          : x.toString().compareTo(y.toString());
      if (cmp != 0) return cmp;
    }
    return compareWarpProbes(a.$1, b.$1, a.$2, b.$2);
  });
  return [for (final entry in decorated) entry.$1];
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

/// Speed results share the probe-cache TTL: a weeks-old throughput
/// number must not keep ranking (or labelling) a node as measured.
bool warpSpeedFresh(WarpSpeedResult speed, int nowMs) =>
    warpCacheFresh(speed.atMs, nowMs);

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
    probes.where((p) =>
        p.endpointSelectable && warpIsJapanColo(coloByKey[p.candidate.key])),
    (p) => warpCombinedScore(p, speedByKey[p.candidate.key]),
  );
}

/// 故障转移下一个日本节点：排名中当前之后的第一个可达；当前不在榜取榜首。
WarpEndpointProbe? warpNextJapanFailover(
    List<WarpEndpointProbe> rankedJapan, String currentKey) {
  final reachable = rankedJapan
      .where((p) => p.avgMs != null && p.endpointSelectable)
      .toList(growable: false);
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
/// 看门狗动作后冷却秒数：连续动作指数退避 30→60→120→240→300 封顶，
/// 防节点间来回跳/重连风暴；健康一轮后计数清零（调用方负责）。
int warpWatchdogCooldownSeconds(int consecutiveActions) {
  if (consecutiveActions <= 0) return 0;
  var seconds = 30;
  for (var i = 1; i < consecutiveActions && seconds < 300; i++) {
    seconds *= 2;
  }
  return seconds > 300 ? 300 : seconds;
}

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
  bool inCooldown = false,
}) {
  if (!settings.watchdog || !expectConnected || inCooldown) {
    return WarpWatchdogAction.none;
  }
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
  // 猎物必须真达标（最低/平均/丢包），最低偶发 40 但平均爆的不能切。
  if (!warpIsQualified(bestJapan, targetMs)) return false;
  final bestMs = bestJapan.minMs!;
  if (current == null || current.minMs == null) return true;
  if (current.candidate.key == bestJapan.candidate.key) return false;
  return !warpIsQualified(current, targetMs) ||
      current.minMs! - bestMs >= 15;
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
/// 猎到足够达标节点就早停，不再把 4098 个全测完才显示。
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

/// 探测顺序：缓存（上次好节点，按上次排名序）最先，其余按
/// 端口×网段×IPv4/IPv6 分桶加权交错——443 桶权重最高，备用端口与
/// IPv6 每轮都有份，早停/预算耗尽时覆盖面已铺开（旧版 IPv6 排最后，
/// 预算内根本测不到；同分排序还不稳定）。桶内主机号先 .1/.2（H3），
/// 其余按步长打散，早期样本就覆盖全段而不是只测小号主机。
List<WarpEndpointCandidate> warpProbeOrder(
    List<WarpEndpointCandidate> candidates, Set<String> cachedKeys) {
  final byKey = <String, WarpEndpointCandidate>{
    for (final c in candidates) c.key: c,
  };
  final out = <WarpEndpointCandidate>[];
  final seen = <String>{};
  for (final key in cachedKeys) {
    final c = byKey[key];
    if (c != null && seen.add(key)) out.add(c);
  }
  int hostOf(WarpEndpointCandidate c) =>
      int.tryParse((c.ipv6Only ? c.ipv6.split('::').last
          : c.ipv4.split('.').last)) ?? 999;
  String segmentOf(WarpEndpointCandidate c) => c.ipv6Only
      ? c.ipv6.split(':')[2]
      : c.ipv4.split('.')[2];
  int weightOf(WarpEndpointCandidate c) =>
      c.port == 443 ? (c.ipv6Only ? 3 : 6) : 1;
  final buckets = <String, List<WarpEndpointCandidate>>{};
  for (final c in candidates) {
    if (seen.contains(c.key)) continue;
    // IPv6 备用端口每段只有 3 个主机，两段合桶避免 IPv6 占比过高；
    // 桶内同主机号两段相邻，覆盖不丢。
    final bucketKey = c.ipv6Only && c.port != 443
        ? 'v6alt/${c.port}'
        : '${c.ipv6Only}/${c.port}/${segmentOf(c)}';
    buckets.putIfAbsent(bucketKey, () => <WarpEndpointCandidate>[]).add(c);
  }
  final bucketList = buckets.values.toList();
  for (final bucket in bucketList) {
    bucket.sort((a, b) {
      final ha = hostOf(a);
      final hb = hostOf(b);
      final pa = ha <= 2 ? ha : 1000 + (ha * 73) % 256;
      final pb = hb <= 2 ? hb : 1000 + (hb * 73) % 256;
      final c = pa.compareTo(pb);
      return c != 0 ? c : a.key.compareTo(b.key);
    });
  }
  bucketList.sort((a, b) {
    final fa = a.first;
    final fb = b.first;
    var c = weightOf(fb).compareTo(weightOf(fa));
    if (c != 0) return c;
    c = (fa.ipv6Only ? 1 : 0).compareTo(fb.ipv6Only ? 1 : 0);
    if (c != 0) return c;
    c = fa.port.compareTo(fb.port);
    if (c != 0) return c;
    return segmentOf(fb).compareTo(segmentOf(fa));
  });
  final cursor = List<int>.filled(bucketList.length, 0);
  var remaining =
      bucketList.fold<int>(0, (sum, bucket) => sum + bucket.length);
  while (remaining > 0) {
    for (var i = 0; i < bucketList.length && remaining > 0; i++) {
      final bucket = bucketList[i];
      var take = weightOf(bucket.first);
      while (take > 0 && cursor[i] < bucket.length) {
        out.add(bucket[cursor[i]++]);
        take--;
        remaining--;
      }
    }
  }
  return out;
}

/// 早停判定（国家感知）：已精测确认的达标节点够手动选（≥8）立即停；
/// ≥3 个且最优达标也停（继续全扫收益低、耗时大）；其余继续扩扫。
/// 选了单国（sameCountry）时只数该国达标——8 个韩国达标不能让
/// 「只要日本」的扫描早停。
bool warpProbeEarlyExit({
  required int qualifiedCount,
  required int? bestQualifiedMs,
  required int targetMs,
  String sameCountry = '',
  Map<String, int> qualifiedByCountry = const <String, int>{},
  Map<String, int> bestMsByCountry = const <String, int>{},
}) {
  var count = qualifiedCount;
  var best = bestQualifiedMs;
  if (sameCountry.isNotEmpty && qualifiedByCountry.isNotEmpty) {
    count = qualifiedByCountry[sameCountry] ?? 0;
    best = bestMsByCountry[sameCountry];
  }
  if (count >= 8) return true;
  return count >= 3 && best != null && best <= targetMs;
}

/// 快筛重试判定：超时（可能瞬时丢包/限速）或贴着阈值（刚过目标线、
/// 刚过入围线）时重试一次取最低；明显快/明显慢不重试浪费时间。
bool warpQuickRetryWorth(int? ms,
    {required int targetMs, required int promisingMs}) {
  if (ms == null) return true;
  if (ms > targetMs && ms <= targetMs + 40) return true;
  return ms > promisingMs && ms <= promisingMs + 40;
}

/// 探测缓存有效期：anycast 落点随线路/时段变，缓存只作秒显与优先
/// 复测名单，过期（含旧格式无时间戳、未来时间戳）一律丢弃不冒充。
const int warpProbeCacheTtlMs = 6 * 60 * 60 * 1000;
bool warpCacheFresh(int? atMs, int nowMs,
        {int ttlMs = warpProbeCacheTtlMs}) =>
    atMs != null && atMs <= nowMs && nowMs - atMs <= ttlMs;

/// QUIC Initial 探测包（RFC 9000：Initial 必须填充到 ≥1200 字节，
/// 旧版 ~79 字节小包会被服务器直接丢弃，QUIC 永远「未响应」）。
/// 长包头 Initial + version 1 + DCID/SCID + token 0 + length +
/// packet number 0 + 零填充到 1200。无加密载荷，服务器可能回
/// Retry/Version Negotiation 或丢弃——有合法响应即证明 UDP/QUIC 通。
const int warpQuicInitialMinBytes = 1200;
List<int> warpQuicInitialPacket(List<int> dcid, List<int> scid) {
  List<int> id8(List<int> id) => List<int>.generate(
      8, (i) => i < id.length ? id[i] & 0xff : 0);
  final packet = List<int>.filled(warpQuicInitialMinBytes, 0);
  packet[0] = 0xc0; // 长包头 + fixed bit + Initial + PN 长度 1
  packet[4] = 1; // version 1（大端，前三字节已是 0）
  packet[5] = 8;
  packet.setRange(6, 14, id8(dcid));
  packet[14] = 8;
  packet.setRange(15, 23, id8(scid));
  packet[23] = 0; // token length
  final length = warpQuicInitialMinBytes - 26; // PN + 填充
  packet[24] = 0x40 | (length >> 8); // 2 字节 varint
  packet[25] = length & 0xff;
  packet[26] = 0; // packet number
  return packet;
}

/// QUIC 响应校验：来源地址+端口必须与目标一致（防其他流量/伪造
/// 误判通），且是 QUIC 长包头（Initial/Retry/Version Negotiation）。
bool warpQuicResponseValid({
  required List<int> data,
  required String sourceAddress,
  required int sourcePort,
  required String targetAddress,
  required int targetPort,
}) {
  if (data.length < 7 || (data[0] & 0x80) == 0) return false;
  if (sourcePort != targetPort) return false;
  String norm(String a) {
    var v = a.trim().toLowerCase();
    if (v.startsWith('[') && v.endsWith(']')) v = v.substring(1, v.length - 1);
    if (v.startsWith('::ffff:')) v = v.substring(7);
    return v;
  }
  return norm(sourceAddress) == norm(targetAddress);
}

/// v2.5 猎取阶段：流水线真实阶段名（核心集→扩扫→放宽补扫→收尾），
/// 界面进度与取消都以此为准，不再只有「已测 N/总数」一个数字。
enum WarpHuntStage {
  core('核心集快筛+精测'),
  expand('扩扫剩余候选'),
  relaxed('放宽超时补扫核心集'),
  finishing('收尾排名'),
  cancelled('已取消'),
  done('已完成');

  const WarpHuntStage(this.labelZh);
  final String labelZh;
}

/// 一轮猎取的可解释进度（纯值对象）：快筛已测/候选总数、已精测
/// （trace+多采样）个数、四国达标个数、用时。取消后保留已精测
/// 结果展示，但不写入缓存冒充完整一轮（界面层执行）。
class WarpHuntProgress {
  const WarpHuntProgress({
    required this.stage,
    required this.scanned,
    required this.total,
    required this.verified,
    required this.qualified,
    required this.elapsedMs,
  });
  final WarpHuntStage stage;
  final int scanned;
  final int total;
  final int verified;
  final int qualified;
  final int elapsedMs;

  double get fraction =>
      total <= 0 ? 0 : (scanned / total).clamp(0.0, 1.0).toDouble();

  String summaryZh({required String scope, required int targetMs}) =>
      '${stage.labelZh} · 已快筛 $scanned/$total'
      '（${(fraction * 100).round()}%）· 已精测 $verified 个 · '
      '$scope ≤${targetMs}ms 达标 $qualified 个 · '
      '${(elapsedMs / 1000).toStringAsFixed(1)}s';
}

/// 排名可解释：这个节点为什么排在这里/为什么没达标。只复述实测
/// 事实（trace colo、中位/平均/抖动/丢包、QUIC 实测、端口、Buff
/// 调整量），不引入新评分、不假标国家。
String warpRankExplanation(
  WarpEndpointProbe p, {
  required String? colo,
  required WarpBuffSettings settings,
}) {
  final parts = <String>[];
  final country = warpCountryOfColo(colo);
  parts.add(country == null
      ? '机房 ${warpColoLabel(colo)}（非日韩台港或未确认，不进四国排名）'
      : '机房 ${warpColoLabel(colo)}（trace 实测）');
  if (p.avgMs == null) {
    parts.add('精测不可达（丢包 ${p.lossPercent}%）');
  } else {
    parts.add('最低 ${p.minMs}ms · 中位 ${p.medianMs}ms · 平均 ${p.avgMs}ms'
        ' · 抖动 ${p.jitterMs}ms · 丢包 ${p.lossPercent}%');
  }
  parts.add(p.quicOk
      ? 'QUIC 实测有响应（H3）'
      : p.candidate.h3
          ? 'QUIC 未响应（实际走 H2）'
          : '仅 H2');
  parts.add(p.candidate.port == 443
      ? '443 主端口'
      : '${p.candidate.port} 备用端口（保命用，排名让位 443）');
  if (warpIsQualified(p, settings.targetMs) && country != null) {
    parts.add('⚡达标 ≤${settings.targetMs}ms（最低/中位/平均/丢包全过）');
  } else {
    final reasons = <String>[];
    if (p.probedViaTunnel) reasons.add('隧道内探测不算达标');
    if (!p.endpointSelectable) reasons.add('.1 且 QUIC 未通不可选');
    final cap = settings.targetMs +
        (settings.targetMs ~/ 5 > 5 ? settings.targetMs ~/ 5 : 5);
    if (p.minMs != null && p.minMs! > settings.targetMs) {
      reasons.add('最低 ${p.minMs}ms>${settings.targetMs}ms');
    }
    if (p.medianMs != null && p.medianMs! > cap) {
      reasons.add('中位 ${p.medianMs}ms>$cap ms');
    }
    if (p.avgMs != null && p.avgMs! > cap) {
      reasons.add('平均 ${p.avgMs}ms>$cap ms');
    }
    if (p.lossPercent > 20) reasons.add('丢包 ${p.lossPercent}%>20%');
    if (reasons.isNotEmpty) parts.add('未达标：${reasons.join('、')}');
  }
  final adjust = warpBuffAdjust(p, settings);
  if (adjust != 0) {
    parts.add('Buff 偏好调整 ${adjust > 0 ? '+' : ''}${adjust.round()} 分'
        '（越低越靠前）');
  }
  parts.add(p.verificationBadge);
  return parts.join(' · ');
}

/// WARP 会话健康（纯判定）：把看门狗内部计数翻译成人话——健康/
/// 劣化观察/冷却中/断开待重连/未连接。只描述，不触发动作
/// （动作仍由 warpWatchdogDecide 决定）。
class WarpSessionHealth {
  const WarpSessionHealth(this.level, this.labelZh, this.detailZh);
  final String level; // healthy/degraded/cooldown/down/idle
  final String labelZh;
  final String detailZh;
}

WarpSessionHealth warpSessionHealth({
  required bool expectConnected,
  required bool isConnected,
  required bool isError,
  required WarpBuffSettings settings,
  int? currentAvgMs,
  int jitterMs = 0,
  int lossPercent = 0,
  int consecutiveBad = 0,
  int cooldownSecondsRemaining = 0,
}) {
  if (!expectConnected && !isConnected) {
    return const WarpSessionHealth(
        'idle', '未连接', '连接后看门狗开始健康检查（本页开启期间）。');
  }
  if (isError || !isConnected) {
    return WarpSessionHealth(
        'down',
        '连接中断',
        settings.watchdog && settings.autoReconnect
            ? '看门狗将自动重连；反复中断先换节点或换网络。'
            : '自动重连未开，手动重连或换节点。');
  }
  if (cooldownSecondsRemaining > 0) {
    return WarpSessionHealth('cooldown', '动作冷却中',
        '刚重连/切换过，冷却 ${cooldownSecondsRemaining}s 内不再动作防来回跳。');
  }
  final degraded = (currentAvgMs != null &&
          warpCurrentDegraded(currentAvgMs, jitterMs, lossPercent, settings)) ||
      lossPercent >= 40 ||
      jitterMs > 80;
  if (degraded) {
    return WarpSessionHealth(
        'degraded',
        '当前节点劣化',
        '平均 ${currentAvgMs ?? '不可达'}ms · 抖动 ${jitterMs}ms · '
            '丢包 $lossPercent%（连续劣化 $consecutiveBad 轮，'
            '达阈值后备用先复测再切）。');
  }
  return WarpSessionHealth(
      'healthy',
      '健康',
      currentAvgMs == null
          ? '隧道已连接，暂无本轮采样。'
          : '当前平均 ${currentAvgMs}ms · 抖动 ${jitterMs}ms · 丢包 $lossPercent%。');
}
