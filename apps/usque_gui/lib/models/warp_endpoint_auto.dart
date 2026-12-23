/// WARP 端点自动分配（为 OpenVPN 服务器选最优 WARP 节点）。
/// 引擎事实：MASQUE 端点是 162.159.198/199.x:443（Free 198+199，
/// Plus 199），不是 WireGuard 的 192/193 段与 2408 等端口——那些端口
/// 本引擎不支持，不猜。自动模式引擎内部竞速候选；自定义模式可指定
/// IPv4/IPv6/端口。本模块探测候选 TCP 延迟/丢包/抖动，结合 OpenVPN
/// remote 探测延迟估算全路径，评分选最优并写入自定义端点。
class WarpEndpointCandidate {
  const WarpEndpointCandidate(this.ipv4, this.ipv6, this.port, this.label);
  final String ipv4;
  final String ipv6;
  final int port;
  final String label;
}

const List<WarpEndpointCandidate> warpEndpointCandidates =
    <WarpEndpointCandidate>[
  WarpEndpointCandidate('162.159.198.2', '2606:4700:103::2', 443, 'Free/Plus · 198.2'),
  WarpEndpointCandidate('162.159.199.2', '2606:4700:104::2', 443, 'Plus · 199.2'),
  WarpEndpointCandidate('162.159.198.1', '2606:4700:103::1', 443, 'Free · 198.1 (H3)'),
  WarpEndpointCandidate('162.159.199.1', '2606:4700:104::1', 443, 'Plus · 199.1 (H3)'),
  WarpEndpointCandidate('162.159.198.2', '2606:4700:103::2', 8443, '198.2 · 8443 备用端口'),
  WarpEndpointCandidate('162.159.199.2', '2606:4700:104::2', 8443, '199.2 · 8443 备用端口'),
  WarpEndpointCandidate('162.159.198.2', '2606:4700:103::2', 4443, '198.2 · 4443 备用端口'),
  WarpEndpointCandidate('162.159.199.2', '2606:4700:104::2', 4443, '199.2 · 4443 备用端口'),
];

class WarpEndpointProbe {
  const WarpEndpointProbe({
    required this.candidate,
    required this.samplesMs,
    required this.attempts,
  });
  final WarpEndpointCandidate candidate;
  final List<int> samplesMs;
  final int attempts;

  int get lossPercent =>
      attempts == 0 ? 100 : ((attempts - samplesMs.length) * 100 ~/ attempts);
  int? get avgMs => samplesMs.isEmpty
      ? null
      : samplesMs.reduce((a, b) => a + b) ~/ samplesMs.length;
  int get jitterMs {
    if (samplesMs.length < 2) return 0;
    var sum = 0;
    for (var i = 1; i < samplesMs.length; i++) {
      sum += (samplesMs[i] - samplesMs[i - 1]).abs();
    }
    return sum ~/ (samplesMs.length - 1);
  }

  /// 评分越低越好：端点延迟 + 抖动×2 + 丢包惩罚 + 全路径估算权重。
  /// [ovpnMs] 为 OpenVPN remote 直连探测延迟（路径后段估算，全候选共享，
  /// 主要用于展示全路径与判断 WARP 是否值得走）。
  double score(int? ovpnMs) {
    final avg = avgMs;
    if (avg == null) return double.infinity;
    return avg + jitterMs * 2 + lossPercent * 8 + (ovpnMs ?? 0) * 0.3;
  }

  String get label =>
      '${candidate.label} · ${candidate.ipv4}:${candidate.port}';
  String detail(int? ovpnMs) => avgMs == null
      ? '不可达（丢包 $lossPercent%）'
      : '延迟 ${avgMs}ms · 抖动 ${jitterMs}ms · 丢包 $lossPercent%'
          '${ovpnMs != null ? ' · 全路径估算 ${(avgMs! + ovpnMs)}ms' : ''}';
}

List<WarpEndpointProbe> rankWarpEndpoints(
        List<WarpEndpointProbe> probes, int? ovpnMs) =>
    List<WarpEndpointProbe>.of(probes)
      ..sort((a, b) => a.score(ovpnMs).compareTo(b.score(ovpnMs)));

/// 劣化判断：当前端点评分比最优差 40% 且差值 >30，或当前不可达 → 建议切换。
bool warpEndpointDegraded(WarpEndpointProbe current, WarpEndpointProbe best,
    int? ovpnMs) {
  if (current.avgMs == null) return best.avgMs != null;
  final c = current.score(ovpnMs);
  final b = best.score(ovpnMs);
  return c > b * 1.4 && c - b > 30;
}
