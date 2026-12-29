import 'dart:convert';
import 'dart:io';

import 'app_models.dart';
import 'chain_exit_reputation.dart';
import 'warp_endpoint_auto.dart';

/// Professional Center (v2.5.0) pure logic.
///
/// Honesty contract: every number surfaced here comes from a real
/// [EngineSnapshot] / network-quality sample, the persisted WARP probe
/// or speed-test caches written by the Buff page, or the local
/// chain-exit reputation book. When a metric was never measured the
/// assessment says so (null score / "未测") instead of inventing one.

const String kProfessionalFailoverPolicyKey =
    'zero_professional_failover_policy';
const String kWarpProbeCacheKey = 'zero_warp_probe_cache';
const String kWarpSpeedCacheKey = 'zero_warp_speed_cache';
const String kWarpBuffKey = 'zero_warp_buff';

/// Auto-failover aggressiveness. Persisted locally and mirrored into
/// the existing WARP Buff switches (`failover` / `watchdog` /
/// `autoFailover` / `autoReconnect` / `sticky`) so the Buff page's
/// watchdog — the code that actually switches — honours it.
enum FailoverPolicy {
  off('关闭', '不自动切换，断了等你手动处理'),
  conservative('保守', '只在确认断开时切换，尽量不打扰当前连接'),
  balanced('均衡', '断开或明显劣化时切换到已验证的备用节点（推荐）'),
  aggressive('积极', '劣化就切，并持续寻找更低延迟节点');

  const FailoverPolicy(this.label, this.description);
  final String label;
  final String description;

  static FailoverPolicy parse(Object? raw) => values.firstWhere(
    (value) => value.name == raw,
    orElse: () => FailoverPolicy.balanced,
  );

  /// The existing WARP Buff switch values this policy implies.
  Map<String, bool> get warpBuffSwitches => switch (this) {
    FailoverPolicy.off => const {
      'failover': false,
      'watchdog': false,
      'autoFailover': false,
      'autoReconnect': false,
      'sticky': true,
    },
    FailoverPolicy.conservative => const {
      'failover': true,
      'watchdog': true,
      'autoFailover': false,
      'autoReconnect': true,
      'sticky': true,
    },
    FailoverPolicy.balanced => const {
      'failover': true,
      'watchdog': true,
      'autoFailover': true,
      'autoReconnect': true,
      'sticky': true,
    },
    FailoverPolicy.aggressive => const {
      'failover': true,
      'watchdog': true,
      'autoFailover': true,
      'autoReconnect': true,
      'sticky': false,
    },
  };

  /// Best-effort inverse of [warpBuffSwitches] for a Buff save that
  /// predates this selector, so the UI shows what is really stored.
  static FailoverPolicy inferFromWarpBuff(WarpBuffSettings buff) {
    if (!buff.failover && !buff.watchdog) return FailoverPolicy.off;
    if (!buff.autoFailover) return FailoverPolicy.conservative;
    return buff.sticky ? FailoverPolicy.balanced : FailoverPolicy.aggressive;
  }
}

enum QualityGrade {
  unknown('未测'),
  disconnected('未连接'),
  excellent('优秀'),
  good('良好'),
  fair('一般'),
  poor('较差');

  const QualityGrade(this.label);
  final String label;
}

class QualityAssessment {
  const QualityAssessment({
    required this.grade,
    required this.reasons,
    this.score,
    this.rttMs,
    this.jitterMs,
    this.lossPercent,
  });

  final QualityGrade grade;

  /// 0–100, only when at least one real RTT/loss sample exists.
  final int? score;
  final int? rttMs;
  final int? jitterMs;
  final double? lossPercent;
  final List<String> reasons;
}

/// Grades the *current* connection from real snapshot metrics only.
/// No RTT and no loss sample ⇒ [QualityGrade.unknown], never a score.
QualityAssessment assessConnectionQuality(EngineSnapshot snapshot) {
  if (!snapshot.isConnected) {
    return QualityAssessment(
      grade: snapshot.phase == ConnectionPhase.error
          ? QualityGrade.poor
          : QualityGrade.disconnected,
      reasons: [
        switch (snapshot.phase) {
          ConnectionPhase.error => '连接处于错误状态',
          ConnectionPhase.disconnected => '尚未连接，连接后按实测延迟/丢包评级',
          _ => '正在建立连接，稳定后评级',
        },
      ],
    );
  }
  final metrics = snapshot.networkQuality?.metrics;
  final rtt = metrics?.smoothedRttMilliseconds ?? metrics?.latestRttMilliseconds;
  final jitter = metrics?.rttVarianceMilliseconds;
  final lossBp = metrics?.intervalLossBasisPoints;
  final loss = lossBp == null ? null : lossBp / 100.0;
  if (rtt == null && loss == null) {
    return const QualityAssessment(
      grade: QualityGrade.unknown,
      reasons: ['已连接，但引擎尚未上报延迟/丢包样本，不估算'],
    );
  }
  var score = 100.0;
  final reasons = <String>[];
  if (rtt != null) {
    score -= switch (rtt) {
      <= 50 => 0,
      <= 100 => 8,
      <= 180 => 20,
      <= 300 => 38,
      _ => 55,
    };
    reasons.add('实测 RTT $rtt ms');
  }
  if (jitter != null) {
    score -= jitter <= 10 ? 0 : jitter <= 30 ? 8 : jitter <= 60 ? 16 : 25;
    if (jitter > 30) reasons.add('抖动偏高（$jitter ms）');
  }
  if (loss != null) {
    score -= loss <= 0.1 ? 0 : loss <= 1 ? 10 : loss <= 3 ? 24 : 40;
    if (loss > 1) reasons.add('丢包 ${loss.toStringAsFixed(1)}%');
  }
  if (snapshot.reconnectCount > 0) {
    score -= (snapshot.reconnectCount * 4).clamp(0, 16);
    reasons.add('本会话已重连 ${snapshot.reconnectCount} 次');
  }
  if (snapshot.phase == ConnectionPhase.degraded) {
    score -= 15;
    reasons.add('引擎报告连接降级');
  }
  final clamped = score.clamp(0, 100).round();
  return QualityAssessment(
    grade: switch (clamped) {
      >= 90 => QualityGrade.excellent,
      >= 75 => QualityGrade.good,
      >= 55 => QualityGrade.fair,
      _ => QualityGrade.poor,
    },
    score: clamped,
    rttMs: rtt,
    jitterMs: jitter,
    lossPercent: loss,
    reasons: reasons,
  );
}

enum HealthStatus { ok, warn, bad, unknown }

class HealthItem {
  const HealthItem(this.title, this.status, this.detail);
  final String title;
  final HealthStatus status;
  final String detail;
}

/// Health dashboard rows, each backed by a real snapshot/profile field.
List<HealthItem> buildHealthItems(
  EngineSnapshot snapshot,
  UsqueProfile profile,
) {
  final connected = snapshot.isConnected;
  final exit = snapshot.exit;
  final hasExit =
      (exit.ipv4?.isNotEmpty ?? false) || (exit.ipv6?.isNotEmpty ?? false);
  final dns = assessDnsProtection(profile);
  return [
    HealthItem(
      '隧道状态',
      connected
          ? (snapshot.phase == ConnectionPhase.degraded
                ? HealthStatus.warn
                : HealthStatus.ok)
          : snapshot.phase == ConnectionPhase.error
          ? HealthStatus.bad
          : HealthStatus.unknown,
      switch (snapshot.phase) {
        ConnectionPhase.connected => '已连接${snapshot.transport == null ? '' : ' · ${snapshot.transport}'}',
        ConnectionPhase.degraded => '已连接但降级',
        ConnectionPhase.error => '错误${snapshot.errorCode == null ? '' : ' · ${snapshot.errorCode}'}',
        ConnectionPhase.disconnected => '未连接',
        _ => '连接中…',
      },
    ),
    HealthItem(
      '出口地址',
      hasExit ? HealthStatus.ok : HealthStatus.unknown,
      hasExit
          ? [
              if (exit.country?.isNotEmpty ?? false) exit.country!,
              if (exit.city?.isNotEmpty ?? false) exit.city!,
              (exit.ipv4?.isNotEmpty ?? false) ? exit.ipv4! : exit.ipv6!,
            ].join(' · ')
          : '连接后由引擎上报，未上报不猜测',
    ),
    HealthItem(
      'Kill Switch',
      profile.killSwitch ? HealthStatus.ok : HealthStatus.warn,
      profile.killSwitch
          ? '已开启${snapshot.killSwitchState == null ? '' : ' · ${snapshot.killSwitchState}'}'
          : '已关闭，断开瞬间流量可能直连',
    ),
    HealthItem('DNS 保护', dns.status, dns.detail),
    HealthItem(
      '链式出口（OpenVPN 等）',
      !profile.chainEnabled
          ? HealthStatus.unknown
          : snapshot.chainExit.stage == 'connected'
          ? HealthStatus.ok
          : HealthStatus.warn,
      !profile.chainEnabled
          ? '未启用，当前为 WARP 直出'
          : '阶段 ${snapshot.chainExit.stage}'
                '${snapshot.chainExit.tcpConnectVerified ? ' · TCP 已验证' : ''}'
                '${snapshot.chainExit.activeEndpoint == null ? '' : ' · ${snapshot.chainExit.activeEndpoint}'}',
    ),
    HealthItem(
      '会话稳定性',
      !connected
          ? HealthStatus.unknown
          : snapshot.reconnectCount == 0
          ? HealthStatus.ok
          : snapshot.reconnectCount <= 2
          ? HealthStatus.warn
          : HealthStatus.bad,
      connected ? '本会话重连 ${snapshot.reconnectCount} 次' : '连接后统计',
    ),
  ];
}

class DnsProtection {
  const DnsProtection(this.status, this.label, this.detail);
  final HealthStatus status;
  final String label;
  final String detail;
}

/// DNS posture from the real saved profile settings (mode names only;
/// custom server names are never echoed into summaries/exports).
DnsProtection assessDnsProtection(UsqueProfile profile) {
  final warpEncrypted =
      profile.warpDns.mode == WarpDnsMode.doh ||
      profile.warpDns.mode == WarpDnsMode.dot;
  final directEncrypted =
      profile.directDns.mode == DirectDnsMode.doh ||
      profile.directDns.mode == DirectDnsMode.dot;
  return switch (profile.dnsMode) {
    DnsMode.tunnel => DnsProtection(
      HealthStatus.ok,
      warpEncrypted ? '隧道内加密 DNS' : '隧道内 DNS',
      warpEncrypted
          ? 'DNS 走隧道且加密（${profile.warpDns.mode.name.toUpperCase()}），本地网络看不到查询'
          : 'DNS 走隧道解析，本地网络看不到查询内容',
    ),
    DnsMode.localConfigured => const DnsProtection(
      HealthStatus.warn,
      '本地指定 DNS',
      'DNS 不走隧道，查询会暴露给本地网络/运营商',
    ),
    DnsMode.system => DnsProtection(
      directEncrypted ? HealthStatus.warn : HealthStatus.bad,
      '系统 DNS',
      directEncrypted
          ? '直连 DNS 已加密，但不走隧道，出口地区可能不一致'
          : '使用系统 DNS，可能泄露查询且与出口地区不一致',
    ),
  };
}

// ---------------------------------------------------------------------------
// Routing-rule tester: evaluates one domain/IP against the real saved
// rules (profile.routing + bypass lists). Local matcher preview — the
// engine remains the authority at runtime, and the UI says so.
// ---------------------------------------------------------------------------

class RoutingVerdict {
  const RoutingVerdict({
    required this.valid,
    required this.actionLabel,
    required this.explanation,
    this.matchedTarget,
  });
  final bool valid;
  final String actionLabel;
  final String explanation;
  final String? matchedTarget;
}

String _normalizeHost(String input) {
  var value = input.trim().toLowerCase();
  value = value.replaceFirst(RegExp(r'^[a-z][a-z0-9+.-]*://'), '');
  value = value.split('/').first.split('?').first.split('#').first;
  if (value.startsWith('[') && value.contains(']')) {
    return value.substring(1, value.indexOf(']'));
  }
  final colon = value.lastIndexOf(':');
  if (colon > 0 && !value.contains('::')) value = value.substring(0, colon);
  if (value.endsWith('.')) value = value.substring(0, value.length - 1);
  return value;
}

bool _cidrContains(String cidr, List<int> address) {
  final parts = cidr.split('/');
  final network = InternetAddress.tryParse(parts.first)?.rawAddress;
  if (network == null || network.length != address.length) return false;
  final prefix = parts.length > 1
      ? int.tryParse(parts.last)
      : address.length * 8;
  if (prefix == null || prefix < 0 || prefix > address.length * 8) {
    return false;
  }
  for (var bit = 0; bit < prefix; bit++) {
    final byte = bit ~/ 8;
    final mask = 0x80 >> (bit % 8);
    if ((network[byte] & mask) != (address[byte] & mask)) return false;
  }
  return true;
}

int _prefixLength(String cidr, int addressBytes) {
  final parts = cidr.split('/');
  return parts.length > 1
      ? int.tryParse(parts.last) ?? -1
      : addressBytes * 8;
}

String _actionLabel(RoutingAction action) => switch (action) {
  RoutingAction.proxy => '走隧道（代理）',
  RoutingAction.direct => '直连',
  RoutingAction.reject => '拒绝（拦截）',
};

RoutingVerdict evaluateRouting(String input, UsqueProfile profile) {
  final host = _normalizeHost(input);
  if (host.isEmpty || host.contains(' ') || host.contains('_')) {
    return const RoutingVerdict(
      valid: false,
      actionLabel: '输入无效',
      explanation: '请输入域名（如 example.com）或 IP（如 203.0.113.8）',
    );
  }
  final address = InternetAddress.tryParse(host)?.rawAddress;
  if (address != null) {
    RoutingRule? best;
    var bestPrefix = -1;
    for (final rule in profile.routing.rules) {
      if (rule.kind != RoutingMatch.cidr) continue;
      if (!_cidrContains(rule.target, address)) continue;
      final prefix = _prefixLength(rule.target, address.length);
      if (prefix > bestPrefix) {
        best = rule;
        bestPrefix = prefix;
      }
    }
    if (best != null) {
      return RoutingVerdict(
        valid: true,
        actionLabel: _actionLabel(best.action),
        explanation: '命中最具体的 CIDR 规则 ${best.target}（/$bestPrefix）',
        matchedTarget: best.target,
      );
    }
    for (final cidr in profile.bypassCidrs) {
      if (_cidrContains(cidr, address)) {
        return RoutingVerdict(
          valid: true,
          actionLabel: '直连',
          explanation: '命中直连网段 $cidr',
          matchedTarget: cidr,
        );
      }
    }
    return const RoutingVerdict(
      valid: true,
      actionLabel: '走隧道（代理）',
      explanation: '无自定义规则命中，按默认走隧道',
    );
  }
  if (!RegExp(r'^[a-z0-9-]+(\.[a-z0-9-]+)+$').hasMatch(host)) {
    return const RoutingVerdict(
      valid: false,
      actionLabel: '输入无效',
      explanation: '域名格式不正确，请输入完整域名或 IP',
    );
  }
  RoutingRule? best;
  for (final rule in profile.routing.rules) {
    if (rule.kind != RoutingMatch.domain) continue;
    final target = rule.target.toLowerCase();
    if (host == target || host.endsWith('.$target')) {
      if (best == null || target.length > best.target.length) best = rule;
    }
  }
  if (best != null) {
    return RoutingVerdict(
      valid: true,
      actionLabel: _actionLabel(best.action),
      explanation: '命中最具体的域名规则 ${best.target}（含子域名）',
      matchedTarget: best.target,
    );
  }
  for (final domain in profile.bypassDomains) {
    final target = domain.toLowerCase();
    if (host == target || host.endsWith('.$target')) {
      return RoutingVerdict(
        valid: true,
        actionLabel: '直连',
        explanation: '命中直连域名 $target',
        matchedTarget: target,
      );
    }
  }
  return RoutingVerdict(
    valid: true,
    actionLabel: '走隧道（代理）',
    explanation: profile.routing.adsEnabled
        ? '无自定义规则命中，按默认走隧道（广告拦截规则另行匹配）'
        : '无自定义规则命中，按默认走隧道',
  );
}

// ---------------------------------------------------------------------------
// Persisted probe / speed-test caches (written by the Buff page).
// ---------------------------------------------------------------------------

class WarpProbeSummary {
  const WarpProbeSummary({
    required this.probes,
    required this.coloByKey,
    required this.freshestAtMs,
  });
  final List<WarpEndpointProbe> probes;
  final Map<String, String> coloByKey;
  final int? freshestAtMs;

  WarpEndpointProbe? get best {
    WarpEndpointProbe? result;
    for (final probe in probes) {
      if (probe.avgMs == null || probe.probedViaTunnel) continue;
      if (result == null || probe.avgMs! < result.avgMs!) result = probe;
    }
    return result;
  }

  int get reachable =>
      probes.where((probe) => probe.avgMs != null).length;
}

/// Parses the Buff page's probe cache with the same freshness and
/// sanity rules it uses; stale/corrupt entries are dropped, never
/// presented as current measurements.
WarpProbeSummary parseWarpProbeCache(String? raw, int nowMs) {
  const empty = WarpProbeSummary(probes: [], coloByKey: {}, freshestAtMs: null);
  if (raw == null || raw.isEmpty) return empty;
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on Object {
    return empty;
  }
  if (decoded is! List) return empty;
  final byKey = <String, WarpEndpointCandidate>{
    for (final candidate in warpEndpointCandidatesExpanded())
      candidate.key: candidate,
  };
  final probes = <WarpEndpointProbe>[];
  final colo = <String, String>{};
  final seen = <String>{};
  int? freshest;
  int? asInt(Object? value) =>
      value is num && value.isFinite ? value.toInt() : null;
  for (final entry in decoded.whereType<Map>()) {
    final at = asInt(entry['at']);
    if (!warpCacheFresh(at, nowMs)) continue;
    final candidate = byKey[entry['key']];
    if (candidate == null || !seen.add(candidate.key)) continue;
    final rawSamples = entry['samples'];
    final samples = (rawSamples is List ? rawSamples : const [])
        .whereType<num>()
        .where((value) => value.isFinite)
        .map((value) => value.toInt())
        .where((ms) => ms >= 0 && ms <= 10000)
        .take(20)
        .toList();
    final rawAttempts = asInt(entry['attempts']);
    final attempts = rawAttempts == null || rawAttempts < 0
        ? samples.length
        : rawAttempts > 10000
            ? 10000
            : rawAttempts;
    final v6 = asInt(entry['v6']);
    probes.add(
      WarpEndpointProbe(
        candidate: candidate,
        samplesMs: samples,
        attempts: attempts < samples.length ? samples.length : attempts,
        udpResponded: entry['udp'] is bool ? entry['udp'] as bool : null,
        ipv6Ms: v6 != null && v6 >= 0 && v6 <= 10000 ? v6 : null,
        probedViaTunnel: entry['tun'] == true,
      ),
    );
    final coloValue = entry['colo'];
    if (coloValue is String && RegExp(r'^[A-Z]{3}$').hasMatch(coloValue)) {
      colo[candidate.key] = coloValue;
    }
    if (at != null && (freshest == null || at > freshest)) freshest = at;
  }
  probes.sort((a, b) => (a.avgMs ?? 1 << 30).compareTo(b.avgMs ?? 1 << 30));
  return WarpProbeSummary(probes: probes, coloByKey: colo, freshestAtMs: freshest);
}

/// Speed-test history from the Buff page's cache, newest first,
/// fresh entries only (same TTL as the Buff page).
List<WarpSpeedResult> parseSpeedHistory(String? raw, int nowMs) {
  if (raw == null || raw.isEmpty) return const [];
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on Object {
    return const [];
  }
  if (decoded is! List) return const [];
  final results =
      decoded
          .map(WarpSpeedResult.fromJson)
          .whereType<WarpSpeedResult>()
          .where((result) => warpSpeedFresh(result, nowMs))
          .toList()
        ..sort((a, b) => b.atMs.compareTo(a.atMs));
  return results;
}

// ---------------------------------------------------------------------------
// Node reputation summary (local book only).
// ---------------------------------------------------------------------------

class ReputationSummary {
  const ReputationSummary({
    required this.total,
    required this.proven,
    required this.coolingDown,
    required this.top,
  });
  final int total;
  final int proven;
  final int coolingDown;

  /// Best entries by decayed score: (key, reputation).
  final List<(String, ChainExitReputation)> top;
}

ReputationSummary summarizeReputation(
  ChainExitReputationBook book,
  int nowMs,
) {
  final entries = book.entries.entries.toList()
    ..sort(
      (a, b) => b.value
          .decayedScore(nowMs)
          .compareTo(a.value.decayedScore(nowMs)),
    );
  return ReputationSummary(
    total: entries.length,
    proven: entries.where((e) => e.value.successes > 0).length,
    coolingDown: entries.where((e) => e.value.inCooldown(nowMs)).length,
    top: entries.take(5).map((e) => (e.key, e.value)).toList(),
  );
}

// ---------------------------------------------------------------------------
// Formatting + sanitized diagnostics export.
// ---------------------------------------------------------------------------

String formatBytes(int bytes) {
  if (bytes < 0) bytes = 0;
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return unit == 0
      ? '$bytes B'
      : '${value.toStringAsFixed(value >= 100 ? 0 : 1)} ${units[unit]}';
}

String formatProfessionalRate(int bytesPerSecond) => '${formatBytes(bytesPerSecond)}/s';

String formatSessionDuration(DateTime? connectedAt, DateTime now) {
  if (connectedAt == null) return '—';
  final elapsed = now.difference(connectedAt);
  if (elapsed.isNegative) return '—';
  final hours = elapsed.inHours;
  final minutes = elapsed.inMinutes % 60;
  final seconds = elapsed.inSeconds % 60;
  if (hours > 0) return '$hours 小时 $minutes 分';
  if (minutes > 0) return '$minutes 分 $seconds 秒';
  return '$seconds 秒';
}

String formatAge(int? atMs, int nowMs) {
  if (atMs == null) return '—';
  final ageMs = nowMs - atMs;
  if (ageMs < 0) return '刚刚';
  final minutes = ageMs ~/ 60000;
  if (minutes < 1) return '刚刚';
  if (minutes < 60) return '$minutes 分钟前';
  final hours = minutes ~/ 60;
  if (hours < 24) return '$hours 小时前';
  return '${hours ~/ 24} 天前';
}

final RegExp _secretLine = RegExp(
  r'(private|secret|token|password|passwd|credential|api[_-]?key|auth|cookie|-----begin|\.ovpn|key\s*[:=])',
  caseSensitive: false,
);

/// Defence in depth for anything copied out: drop secret-looking lines.
String sanitizeDiagnosticsText(String text) => text
    .split('\n')
    .where((line) => !_secretLine.hasMatch(line))
    .join('\n');

/// Whitelist-only diagnostics summary for the clipboard. Contains no
/// keys, no .ovpn text, no custom DNS server names, no free-text
/// warning (error *code* only) and no account identifiers.
String buildSanitizedDiagnostics({
  required EngineSnapshot snapshot,
  required UsqueProfile profile,
  required PerAppProxySettings perApp,
  required FailoverPolicy failoverPolicy,
  required DateTime now,
}) {
  final quality = assessConnectionQuality(snapshot);
  final metrics = snapshot.networkQuality?.metrics;
  final lines = <String>[
    'ZERO 专业中心诊断摘要 v2.5.0',
    '生成时间: ${now.toLocal().toIso8601String()}',
    '状态: ${snapshot.phase.name}'
        '${snapshot.transport == null ? '' : ' · 传输 ${snapshot.transport}'}'
        '${snapshot.addressFamily == null ? '' : ' · ${snapshot.addressFamily}'}',
    '质量评级: ${quality.grade.label}'
        '${quality.score == null ? '' : ' (${quality.score}/100)'}'
        '${quality.rttMs == null ? '' : ' · RTT ${quality.rttMs} ms'}'
        '${quality.lossPercent == null ? '' : ' · 丢包 ${quality.lossPercent!.toStringAsFixed(1)}%'}',
    if (snapshot.exit.country?.isNotEmpty ?? false)
      '出口地区: ${snapshot.exit.country}'
          '${snapshot.exit.city?.isNotEmpty ?? false ? ' · ${snapshot.exit.city}' : ''}',
    '会话流量: ↓${formatBytes(snapshot.downloadedBytes)} '
        '↑${formatBytes(snapshot.uploadedBytes)} · '
        '当前 ↓${formatProfessionalRate(snapshot.downloadBytesPerSecond)} '
        '↑${formatProfessionalRate(snapshot.uploadBytesPerSecond)}',
    '重连: ${snapshot.reconnectCount} 次 · '
        'Kill Switch: ${profile.killSwitch ? '开' : '关'} · '
        '自动连接: ${profile.autoConnect ? '开' : '关'}',
    'DNS: ${assessDnsProtection(profile).label}（模式 ${profile.dnsMode.name}）',
    '端点选择: ${profile.endpointSelection.name} · MTU ${profile.mtu} · '
        '并行连接 ${profile.masqueConnections}',
    '链式出口: ${profile.chainEnabled ? '启用 · 阶段 ${snapshot.chainExit.stage}' : '未启用'}',
    '路由规则: ${profile.routing.rules.length} 条 · '
        '直连域名 ${profile.bypassDomains.length} · '
        '直连网段 ${profile.bypassCidrs.length} · '
        '广告拦截 ${profile.routing.adsEnabled ? '开' : '关'}',
    '分应用代理: ${perApp.mode.name} · ${perApp.activePackages.length} 个应用',
    '自动故障转移策略: ${failoverPolicy.label}',
    if (metrics?.currentPmtuBytes != null)
      '实测 PMTU: ${metrics!.currentPmtuBytes} B',
    if (snapshot.l4 != null)
      'L4 会话: ${snapshot.l4!.sessions} · 活跃流 ${snapshot.l4!.activeFlows} · '
          '连接成功 ${snapshot.l4!.connectSuccesses}/失败 ${snapshot.l4!.connectFailures}',
    if (snapshot.errorCode != null) '错误码: ${snapshot.errorCode}',
    '（已脱敏：不含密钥、配置原文、账号标识）',
  ];
  return sanitizeDiagnosticsText(lines.join('\n'));
}
