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
String? vpnGateResidentialHint(VpnGateServer server) {
  final hostname = server.hostname.toLowerCase();
  if (hostname.isEmpty) return null;
  final tokens = hostname
      .split(RegExp(r'[^a-z0-9]+'))
      .where((token) => token.isNotEmpty)
      .toList();
  for (final keyword in vpnGateJapanIspKeywords) {
    if (keyword.contains('-')) {
      if (hostname.contains(keyword)) return keyword;
      continue;
    }
    if (keyword.length <= 3) {
      final tokenPattern = RegExp('^$keyword[0-9]*\$');
      if (tokens.any(tokenPattern.hasMatch)) return keyword;
      if (tokens.any((token) => _ispTokenAliases[token] == keyword)) {
        return keyword;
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
