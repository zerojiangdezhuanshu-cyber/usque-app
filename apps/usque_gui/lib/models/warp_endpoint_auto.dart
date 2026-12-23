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
