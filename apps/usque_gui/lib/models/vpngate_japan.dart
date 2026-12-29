import 'chain_exit_reputation.dart';
import 'vpngate_models.dart';

/// Japan-first helpers for the VPN Gate editor: quick presets, probe
/// grouping, a residential *heuristic* and best-node ranking.
///
/// Everything here is pure and honest about what it knows: the residential
/// hint only reads the hostname, so it can say 疑似住宅 or 住宅未验证, never
/// that a node is proven residential. There is no local probe: the model
/// carries no OpenVPN port, so reachability comes only from the pool's
/// remote tunnel tests ([VpnGatePoolMetadata.checkedAt]).

/// Quick presets shown as chips above the directory.
enum VpnGateJapanPreset {
  /// 🇯🇵日本最优: Japan only, lowest tested latency first.
  japanBest(label: '🇯🇵日本最优', country: 'JP', sort: VpnGateSort.latency),

  /// 日本TCP已验证: Japan, pool-verified, TCP only (filtered on the page).
  japanTcpVerified(
    label: '日本TCP已验证',
    country: 'JP',
    sort: VpnGateSort.status,
    tcpVerifiedOnly: true,
  ),

  koreaBest(label: '🇰🇷韩国最优', country: 'KR', sort: VpnGateSort.latency),
  taiwanBest(label: '🇹🇼台湾最优', country: 'TW', sort: VpnGateSort.latency),
  hongKongBest(label: '🇭🇰香港最优', country: 'HK', sort: VpnGateSort.latency),

  /// 全部: every country, tested order.
  all(label: '全部', country: 'ALL', sort: VpnGateSort.status);

  const VpnGateJapanPreset({
    required this.label,
    required this.country,
    required this.sort,
    this.tcpVerifiedOnly = false,
  });

  final String label;

  /// Editor country filter value (`ALL` or an ISO code).
  final String country;
  final VpnGateSort sort;

  /// Keep only pool-verified TCP nodes from the loaded page. The Engine has
  /// no protocol/status filter, so this is a page filter and the UI says so.
  final bool tcpVerifiedOnly;

  bool matches({
    required bool favoritesOnly,
    required String country,
    required VpnGateSort sort,
    required bool tcpVerifiedOnly,
  }) =>
      !favoritesOnly &&
      country == this.country &&
      sort == this.sort &&
      tcpVerifiedOnly == this.tcpVerifiedOnly;
}

/// Whether [server] passes the 日本TCP已验证 page filter.
bool vpnGateIsVerifiedTcp(VpnGateServer server) =>
    server.protocol == 'tcp' &&
    server.pool?.vpnStatus == VpnGateProbeStatus.verified;

/// List groups by pool probe status, then transport. A verified node whose
/// protocol the Engine did not report is never folded into the TCP group.
enum VpnGateServerGroup {
  verifiedTcp('已验证TCP'),
  verifiedUdp('已验证UDP'),
  verifiedUnknownProtocol('已验证（协议未报告）'),
  unverified('未验证'),
  failed('失败');

  const VpnGateServerGroup(this.label);
  final String label;
}

VpnGateServerGroup vpnGateGroupOf(VpnGateServer server) =>
    switch (server.pool?.vpnStatus) {
      VpnGateProbeStatus.verified => switch (server.protocol) {
        'tcp' => VpnGateServerGroup.verifiedTcp,
        'udp' => VpnGateServerGroup.verifiedUdp,
        _ => VpnGateServerGroup.verifiedUnknownProtocol,
      },
      VpnGateProbeStatus.failed => VpnGateServerGroup.failed,
      _ => VpnGateServerGroup.unverified,
    };

/// One non-empty group of the visible page, in display order.
class VpnGateGroupedServers {
  const VpnGateGroupedServers(this.group, this.servers);
  final VpnGateServerGroup group;
  final List<VpnGateServer> servers;

  /// How many rows carry the 疑似住宅 hostname hint (not proof).
  int get residentialHints =>
      servers.where((server) => vpnGateResidentialHint(server) != null).length;
}

/// Groups [servers] for display, preserving the Engine order inside each
/// group. Grouping only reorders the loaded page; paging is unchanged.
List<VpnGateGroupedServers> groupVpnGateServers(List<VpnGateServer> servers) {
  final byGroup = <VpnGateServerGroup, List<VpnGateServer>>{};
  for (final server in servers) {
    byGroup.putIfAbsent(vpnGateGroupOf(server), () => []).add(server);
  }
  return [
    for (final group in VpnGateServerGroup.values)
      if (byGroup[group] case final rows? when rows.isNotEmpty)
        VpnGateGroupedServers(group, List.unmodifiable(rows)),
  ];
}

/// Japanese ISP hostname keywords. A match only suggests a residential
/// line; VPN Gate hostnames are volunteer-chosen and prove nothing.
const vpnGateJapanIspKeywords = <String>[
  'ntt',
  'kddi',
  'softbank',
  'nuro',
  'ocn',
  'biglobe',
  'plala',
  'so-net',
  'pikara',
  'eo',
  'commufa',
  'jcom',
  'au',
  'docomo',
];

/// Well-known ISP hostnames that contain a short keyword without a token
/// boundary (`auone-net`, `eonet`). Matched as whole tokens only, so words
/// like `auth` or `australia` never count as `au`.
const _ispTokenAliases = <String, String>{'auone': 'au', 'eonet': 'eo'};

/// The ISP keyword found in [server]'s hostname, or null. Short keywords
/// (`au`, `eo`, `ocn`, `ntt`) must be a hostname token (optionally followed
/// by digits, e.g. `ocn123`); longer ones may appear inside a token.
final RegExp _hostnameTokenSplit = RegExp(r'[^a-z0-9]+');

/// Bounded memo by hostname. The hint is consulted inside sort
/// comparators, so an uncached call recompiled regexes and re-split the
/// hostname O(n log n) times per ranking.
final Map<String, String?> _residentialHintCache = {};

String? vpnGateResidentialHint(VpnGateServer server) {
  final hostname = server.hostname.toLowerCase();
  if (hostname.isEmpty) return null;
  if (_residentialHintCache.containsKey(hostname)) {
    return _residentialHintCache[hostname];
  }
  final hint = _residentialHint(hostname);
  if (_residentialHintCache.length >= 4096) _residentialHintCache.clear();
  _residentialHintCache[hostname] = hint;
  return hint;
}

String? _residentialHint(String hostname) {
  final tokens = hostname
      .split(_hostnameTokenSplit)
      .where((token) => token.isNotEmpty)
      .toList(growable: false);
  for (final keyword in vpnGateJapanIspKeywords) {
    if (keyword.contains('-')) {
      if (hostname.contains(keyword)) return keyword;
      continue;
    }
    if (keyword.length <= 3) {
      // Token equal to the keyword, optionally followed by digits only
      // (the former `^keyword[0-9]*$` pattern, without recompiling it).
      for (final token in tokens) {
        if (_ispTokenAliases[token] == keyword) return keyword;
        if (!token.startsWith(keyword)) continue;
        var digitsOnly = true;
        for (var i = keyword.length; i < token.length; i++) {
          final unit = token.codeUnitAt(i);
          if (unit < 0x30 || unit > 0x39) {
            digitsOnly = false;
            break;
          }
        }
        if (digitsOnly) return keyword;
      }
      continue;
    }
    if (hostname.contains(keyword)) return keyword;
  }
  return null;
}

/// Honest row label: 疑似住宅（主机名含 ntt，未证实）or 住宅未验证.
String vpnGateResidentialLabel(VpnGateServer server) {
  final hint = vpnGateResidentialHint(server);
  return hint == null ? '住宅未验证' : '疑似住宅（主机名含 $hint，未证实）';
}

bool _isJapan(VpnGateServer server) =>
    server.countryCode?.toUpperCase() == 'JP';

/// Eligible for 一键日本链式: Japanese, selectable, not pool-failed, and
/// usable in the current data plane (no UDP under L4).
bool vpnGateJapanEligible(VpnGateServer server, {required bool l4}) =>
    _isJapan(server) &&
    server.id.isNotEmpty &&
    server.configSha256.isNotEmpty &&
    server.unsupportedReason == null &&
    server.pool?.vpnStatus != VpnGateProbeStatus.failed &&
    !(l4 && server.requiresUdp);

int _probeRank(VpnGateServer server) => switch (server.pool?.vpnStatus) {
  VpnGateProbeStatus.verified => 0,
  VpnGateProbeStatus.failed => 2,
  _ => 1,
};

/// Ping used for ranking: VPN Gate ping, else the pool HTTPS time. The
/// residential hint is a small bonus (10 ms), so a likely-residential node
/// wins near-ties but never beats a clearly faster node.
const vpnGateResidentialBonusMs = 10;

int? _effectivePingMs(VpnGateServer server) {
  final ping = server.pingMs ?? server.pool?.httpsMs;
  if (ping == null) return null;
  final bonus = vpnGateResidentialHint(server) == null
      ? 0
      : vpnGateResidentialBonusMs;
  final effective = ping - bonus;
  return effective < 0 ? 0 : effective;
}

/// Best-first order for Japanese nodes: pool-verified first, TCP first
/// under L4 (UDP cannot run there), then lowest ping (with the residential
/// bonus), then highest speed, then the residential hint, then rating.
/// The id breaks final ties so the order is deterministic.
int compareVpnGateJapan(
  VpnGateServer a,
  VpnGateServer b, {
  required bool l4,
}) {
  var result = _probeRank(a).compareTo(_probeRank(b));
  if (result != 0) return result;
  if (l4) {
    int transportRank(VpnGateServer server) => switch (server.protocol) {
      'tcp' => 0,
      'udp' => 2,
      _ => 1,
    };
    result = transportRank(a).compareTo(transportRank(b));
    if (result != 0) return result;
  }
  final pingA = _effectivePingMs(a), pingB = _effectivePingMs(b);
  result = switch ((pingA, pingB)) {
    (null, null) => 0,
    (null, _) => 1,
    (_, null) => -1,
    (final int x, final int y) => x.compareTo(y),
  };
  if (result != 0) return result;
  result = (b.speedBps ?? -1).compareTo(a.speedBps ?? -1);
  if (result != 0) return result;
  result = (vpnGateResidentialHint(a) == null ? 1 : 0).compareTo(
    vpnGateResidentialHint(b) == null ? 1 : 0,
  );
  if (result != 0) return result;
  result = (b.score ?? -1).compareTo(a.score ?? -1);
  if (result != 0) return result;
  return a.id.compareTo(b.id);
}

/// The best eligible Japanese node in [servers], or null when there is
/// none — the caller must say so honestly instead of substituting another
/// country or a failed node.
VpnGateServer? pickBestVpnGateJapan(
  Iterable<VpnGateServer> servers, {
  required bool l4,
}) {
  VpnGateServer? best;
  for (final server in servers) {
    if (!vpnGateJapanEligible(server, l4: l4)) continue;
    if (best == null || compareVpnGateJapan(server, best, l4: l4) < 0) {
      best = server;
    }
  }
  return best;
}

/// Four-country exit scope the user asked for, in preference order.
const vpnGateFourCountries = <String, String>{
  'JP': '🇯🇵 日本',
  'KR': '🇰🇷 韩国',
  'TW': '🇹🇼 台湾',
  'HK': '🇭🇰 香港',
};

const _fourCountryRank = <String, int>{'JP': 0, 'KR': 1, 'TW': 2, 'HK': 3};

bool vpnGateFourCountry(VpnGateServer s) =>
    vpnGateFourCountries.containsKey(s.countryCode?.toUpperCase());

/// Dedupe same ip+protocol (same host published twice), keeping the
/// better-ranked entry. Different protocol on same IP is kept: it is a
/// genuinely different way in. When measured RTTs are supplied the
/// keeper is decided by the composite (measured) rank, not reported
/// ping — otherwise dedupe could discard the measured winner before
/// the final ranking ever sees it.
List<VpnGateServer> dedupeVpnGate(Iterable<VpnGateServer> servers,
    {required bool l4,
    Map<String, int?> measuredRttMs = const {},
    ChainExitReputationBook? reputation,
    int? reputationNowMs}) {
  final byKey = <String, VpnGateServer>{};
  for (final s in servers) {
    final key = '${s.ip}|${s.protocol ?? '?'}';
    final old = byKey[key];
    if (old == null ||
        compareVpnGateComposite(s, old,
                l4: l4,
                measuredRttMs: measuredRttMs,
                reputation: reputation,
                reputationNowMs: reputationNowMs) <
            0) {
      byKey[key] = s;
    }
  }
  return byKey.values.toList();
}

/// Stability 0..1 from pool history: success ratio shrunk toward 0.5 when
/// few attempts, so 1/1 never beats 19/20. Unknown history = 0.5.
double vpnGateStability(VpnGateServer s) {
  var attempts = 0, successes = 0;
  for (final r in [s.pool?.scheduled, s.pool?.sweep]) {
    attempts += r?.attempts ?? 0;
    successes += r?.successes ?? 0;
  }
  if (attempts <= 0) {
    return switch (s.pool?.vpnStatus) {
      VpnGateProbeStatus.verified => 0.75,
      VpnGateProbeStatus.failed => 0.1,
      _ => 0.5,
    };
  }
  // Pool data is remote: corrupt counts must not yield stability > 1.
  final ok = successes < 0 ? 0 : successes.clamp(0, attempts);
  return ((ok + 2) / (attempts + 4)).clamp(0.0, 1.0);
}

/// Composite rank with a locally measured host RTT (ms, null = unmeasured
/// or timed out). Measured RTT dominates reported ping; stability is
/// worth up to 15 ms of latency; speed is the final tiebreak. Timed-out
/// hosts sink below every measured one but stay selectable (443 may be
/// filtered while OpenVPN still works — never declare dead from one
/// probe). The latency/stability trade is a single score, not a
/// "within 15 ms" branch: that branch is non-transitive (A<B<C<A cycles
/// exist), and Dart's sort on an inconsistent comparator orders
/// arbitrarily, so the ranking shuffled between rebuilds.
int compareVpnGateComposite(
  VpnGateServer a,
  VpnGateServer b, {
  required bool l4,
  Map<String, int?> measuredRttMs = const {},

  /// Local reputation learning: proven exits win near-ties, repeat
  /// failures sink, cooled-down nodes rank below every non-cooled one.
  /// All terms are per-node constants, keeping the order transitive.
  ChainExitReputationBook? reputation,
  int? reputationNowMs,
}) {
  final repNow =
      reputationNowMs ?? DateTime.now().millisecondsSinceEpoch;
  ChainExitReputation? repOf(VpnGateServer s) =>
      reputation?.of(s.ip, s.protocol);
  final coolA = repOf(a)?.inCooldown(repNow) ?? false;
  final coolB = repOf(b)?.inCooldown(repNow) ?? false;
  if (coolA != coolB) return coolA ? 1 : -1;
  // With a measured map, measured beats unmeasured outright: reported
  // ping is a different vantage and must not win dedupe or ranking
  // against a local measurement (or discard the measured duplicate).
  if (measuredRttMs.isNotEmpty) {
    final ma = measuredRttMs.containsKey(a.id);
    final mb = measuredRttMs.containsKey(b.id);
    if (ma != mb) return ma ? -1 : 1;
  }
  var r = _probeRank(a).compareTo(_probeRank(b));
  if (r != 0) return r;
  if (l4) {
    int tr(VpnGateServer s) =>
        switch (s.protocol) { 'tcp' => 0, 'udp' => 2, _ => 1 };
    r = tr(a).compareTo(tr(b));
    if (r != 0) return r;
  }
  int? lat(VpnGateServer s) =>
      measuredRttMs.containsKey(s.id) ? measuredRttMs[s.id] : _effectivePingMs(s);
  final la = lat(a), lb = lat(b);
  if ((la == null) != (lb == null)) return la == null ? 1 : -1;
  if (la != null && lb != null) {
    double score(VpnGateServer s, int ms) =>
        ms -
        vpnGateStability(s) * 15 +
        (repOf(s)?.adjustmentMs(repNow) ?? 0);
    r = score(a, la).compareTo(score(b, lb));
    if (r != 0) return r;
    r = la.compareTo(lb);
    if (r != 0) return r;
  } else {
    double repScore(VpnGateServer s) =>
        vpnGateStability(s) * 15 - (repOf(s)?.adjustmentMs(repNow) ?? 0);
    r = repScore(b).compareTo(repScore(a));
    if (r != 0) return r;
  }
  r = (b.speedBps ?? -1).compareTo(a.speedBps ?? -1);
  if (r != 0) return r;
  return a.id.compareTo(b.id);
}

/// Ranked failover chain: best first, excluding [excludeIds] (dead/current).
List<VpnGateServer> vpnGateFailoverChain(
  Iterable<VpnGateServer> servers, {
  required bool l4,
  Map<String, int?> measuredRttMs = const {},
  Set<String> excludeIds = const {},
  int limit = 5,
  ChainExitReputationBook? reputation,
  int? reputationNowMs,
}) {
  final repNow =
      reputationNowMs ?? DateTime.now().millisecondsSinceEpoch;
  // Final ranking with a measured map ranks ONLY measured nodes:
  // an unmeasured node's reported ping (different vantage, possibly
  // stale) must not outrank a locally measured RTT. Measured-but-
  // timed-out (null) stays in, sinking below measured successes.
  final eligible = dedupeVpnGate(servers,
          l4: l4,
          measuredRttMs: measuredRttMs,
          reputation: reputation,
          reputationNowMs: repNow)
      .where((s) =>
          (measuredRttMs.isEmpty || measuredRttMs.containsKey(s.id)) &&
          vpnGateFourCountry(s) &&
          s.id.isNotEmpty &&
          s.configSha256.isNotEmpty &&
          s.unsupportedReason == null &&
          s.pool?.vpnStatus != VpnGateProbeStatus.failed &&
          !(l4 && s.requiresUdp) &&
          !excludeIds.contains(s.id))
      .toList()
    ..sort((a, b) => compareVpnGateComposite(a, b,
        l4: l4,
        measuredRttMs: measuredRttMs,
        reputation: reputation,
        reputationNowMs: repNow));
  // Cooled-down nodes (repeat local failures) are skipped while any
  // alternative exists; if every candidate is cooling down they stay
  // available in rank order rather than reporting an honest-but-useless
  // empty chain.
  final fresh = eligible
      .where((s) =>
          !(reputation?.of(s.ip, s.protocol)?.inCooldown(repNow) ?? false))
      .toList();
  return (fresh.isEmpty ? eligible : fresh)
      .take(limit < 0 ? 0 : limit)
      .toList();
}

/// Country groups (JP/KR/TW/HK first, then others by count), each group
/// latency-ranked by composite score.
class VpnGateCountryGroup {
  const VpnGateCountryGroup(this.code, this.label, this.servers);
  final String code, label;
  final List<VpnGateServer> servers;
  int? get bestPingMs => servers
      .map((s) => s.pingMs)
      .whereType<int>()
      .fold<int?>(null, (m, v) => m == null || v < m ? v : m);
}

List<VpnGateCountryGroup> groupVpnGateByCountry(
    List<VpnGateServer> servers, {bool l4 = false}) {
  final byCode = <String, List<VpnGateServer>>{};
  for (final s in servers) {
    byCode.putIfAbsent(s.countryCode?.toUpperCase() ?? '??', () => []).add(s);
  }
  final codes = byCode.keys.toList()
    ..sort((a, b) {
      final r = (_fourCountryRank[a] ?? 99).compareTo(
        _fourCountryRank[b] ?? 99,
      );
      if (r != 0) return r;
      final byCount = byCode[b]!.length.compareTo(byCode[a]!.length);
      // Equal counts: code tiebreak, else unstable sort shuffles groups.
      return byCount != 0 ? byCount : a.compareTo(b);
    });
  return [
    for (final code in codes)
      VpnGateCountryGroup(
        code,
        vpnGateFourCountries[code] ??
            byCode[code]!.first.countryName ??
            code,
        List.unmodifiable([...byCode[code]!]
          ..sort((a, b) => compareVpnGateComposite(a, b, l4: l4))),
      ),
  ];
}

/// v2.5 志愿者风险提示：VPN Gate 是志愿者共享的出口，运营者能看到
/// 出口流量元数据（目标地址/时序），明文流量内容也可见；出口 IP 与
/// 他人共用，账号风控/封禁风险自担。HTTPS 内容仍加密，但不要在
/// 志愿者出口上登录敏感账号或传明文凭据。
const String vpnGateVolunteerRiskNote =
    '⚠️ VPN Gate 为志愿者共享出口：运营者可见出口流量元数据、明文流量，'
    '出口 IP 与他人共用（账号风控风险）；HTTPS 内容仍加密，'
    '敏感账号/明文凭据不要走志愿者出口，随时可能下线。';

/// 单节点风险旗标（只读已报告字段，不猜）：未验证/失败、协议未报告、
/// 会话拥挤、池检测过期、住宅未证实。空列表=无已知旗标（不等于安全）。
List<String> vpnGateVolunteerRiskFlags(VpnGateServer server,
    {DateTime? now}) {
  final flags = <String>[];
  switch (server.pool?.vpnStatus) {
    case VpnGateProbeStatus.failed:
      flags.add('池探测失败');
    case VpnGateProbeStatus.verified:
      break;
    default:
      flags.add('池探测未验证');
  }
  if (server.protocol == null) flags.add('协议未报告（不猜 TCP/UDP）');
  final sessions = server.sessions;
  if (sessions != null && sessions >= 30) {
    flags.add('会话 $sessions 个较拥挤（数据源报告值）');
  }
  final checkedAt = server.pool?.checkedAt;
  final at = now ?? DateTime.now();
  if (checkedAt == null) {
    flags.add('池检测时间未报告');
  } else if (checkedAt.isAfter(at)) {
    flags.add('池检测时间在未来（时钟/数据源异常，不作新鲜证据）');
  } else if (at.difference(checkedAt) > const Duration(hours: 24)) {
    flags.add('池检测已超 24 小时，可能已下线');
  }
  if (vpnGateResidentialHint(server) == null) {
    flags.add('住宅未验证');
  } else {
    flags.add('疑似住宅未证实（仅主机名）');
  }
  return flags;
}

/// 排名可解释：复述复合排名的真实依据——池验证档位、本地实测 RTT
/// 与数据源 ping 的区别、稳定性、本地信誉调整/冷却、协议与住宅
/// 启发式。只解释，不改排名。
String vpnGateRankExplanation(
  VpnGateServer server, {
  Map<String, int?> measuredRttMs = const {},
  ChainExitReputationBook? reputation,
  int? reputationNowMs,
  bool l4 = false,
}) {
  final parts = <String>[];
  parts.add(switch (server.pool?.vpnStatus) {
    VpnGateProbeStatus.verified => '池探测已验证（排在未验证前）',
    VpnGateProbeStatus.failed => '池探测失败（不进一键/故障转移）',
    _ => '池探测未验证',
  });
  if (measuredRttMs.containsKey(server.id)) {
    final rtt = measuredRttMs[server.id];
    parts.add(rtt == null
        ? '本机实测主机 RTT 超时（443 可能被过滤，不判死，排在实测成功后）'
        : '本机实测主机 RTT ${rtt}ms（排名以此为准）');
  } else if (server.pingMs != null) {
    parts.add('数据源 ping ${server.pingMs}ms（非本机视角，仅参考）');
  } else {
    parts.add('无 ping 报告');
  }
  parts.add('稳定性 ${(vpnGateStability(server) * 100).round()}%'
      '（池历史折算，最多值 15ms）');
  final nowMs = reputationNowMs ?? DateTime.now().millisecondsSinceEpoch;
  final rep = reputation?.of(server.ip, server.protocol);
  if (rep != null && (rep.successes > 0 || rep.failures > 0)) {
    parts.add(rep.inCooldown(nowMs)
        ? '本机信誉冷却中（连续失败 ${rep.consecutiveFailures} 次，有备选时跳过）'
        : '本机信誉调整 ${rep.adjustmentMs(nowMs).round()}ms'
            '（成功 ${rep.successes}/失败 ${rep.failures}，负=加分）');
  }
  parts.add(switch (server.protocol) {
    'tcp' => l4 ? 'TCP（L4 可用，排在 UDP 前）' : 'TCP（数据源公开）',
    'udp' => l4 ? 'UDP（L4 不可用）' : 'UDP（数据源公开）',
    _ => '协议未报告（不猜）',
  });
  parts.add(vpnGateResidentialLabel(server));
  return parts.join(' · ');
}

/// 数据源刷新退避（纯逻辑）：自动刷新连续失败时指数退避
/// 2→4→8→16→30 分钟封顶，避免前台每次打开/每小时都去打已挂的
/// 数据源；手动刷新不受限（用户明确动作），成功即清零。
class VpnGateRefreshBackoff {
  int _failures = 0;
  int? _nextAutoAtMs;

  int get failures => _failures;
  int? get nextAutoAtMs => _nextAutoAtMs;

  static int delayMinutesFor(int failures) {
    if (failures <= 0) return 0;
    var minutes = 2;
    for (var i = 1; i < failures && minutes < 30; i++) {
      minutes *= 2;
    }
    return minutes > 30 ? 30 : minutes;
  }

  void recordFailure(int nowMs) {
    _failures++;
    _nextAutoAtMs = nowMs + delayMinutesFor(_failures) * 60 * 1000;
  }

  void recordSuccess() {
    _failures = 0;
    _nextAutoAtMs = null;
  }

  bool allowsAuto(int nowMs) =>
      _nextAutoAtMs == null || nowMs >= _nextAutoAtMs!;

  int remainingSeconds(int nowMs) {
    final next = _nextAutoAtMs;
    if (next == null || nowMs >= next) return 0;
    return (next - nowMs + 999) ~/ 1000;
  }

  String? noteZh(int nowMs) {
    final remain = remainingSeconds(nowMs);
    if (remain <= 0) return null;
    final mins = (remain / 60).ceil();
    return '数据源刷新连续失败 $_failures 次，自动刷新退避中'
        '（约 $mins 分钟后恢复，手动刷新仍可，现有列表继续可用）。';
  }
}
