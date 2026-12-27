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
  if (attempts == 0) {
    return switch (s.pool?.vpnStatus) {
      VpnGateProbeStatus.verified => 0.75,
      VpnGateProbeStatus.failed => 0.1,
      _ => 0.5,
    };
  }
  // Pool data is remote: corrupt counts must not yield stability > 1.
  final ok = successes.clamp(0, attempts);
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
  return (fresh.isEmpty ? eligible : fresh).take(limit).toList();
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
