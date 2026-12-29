import 'dart:math' as math;

/// Local reputation learning + exit-verification / watchdog decisions for
/// the chain exit (VPN Gate) layer.
///
/// Pure and honest about scope: the engine runs ONE chain session, so
/// there is no parallel dual-session dialing to hedge with. What this
/// layer can do safely is (a) rank candidates by what actually worked
/// on this device, (b) gate an applied node on the engine reporting
/// that exact node connected, failing over to the next candidate when
/// it does not, and (c) decide when a runtime watchdog may switch.
/// Reputation is keyed by ip+protocol (stable across config-hash/id
/// churn when the pool republishes the same host), decays toward
/// neutral, and cools a repeatedly failing node down instead of
/// deleting it forever.

String chainExitReputationKey(String ip, String? protocol) =>
    '$ip|${protocol ?? '?'}';

class ChainExitReputation {
  const ChainExitReputation({
    this.score = 0.5,
    this.successes = 0,
    this.failures = 0,
    this.consecutiveFailures = 0,
    this.lastAtMs,
    this.cooldownUntilMs,
  });

  /// EWMA success estimate 0..1; 0.5 = no local evidence.
  final double score;
  final int successes, failures, consecutiveFailures;
  final int? lastAtMs, cooldownUntilMs;

  static const _halfLifeMs = 3 * 24 * 3600 * 1000;

  /// Score decayed toward neutral by age, so last month's dead node is
  /// not punished forever and last month's hero must re-prove itself.
  double decayedScore(int nowMs) {
    final last = lastAtMs;
    if (last == null || nowMs <= last) return score;
    final age = nowMs - last;
    final keep = math.pow(0.5, age / _halfLifeMs).toDouble();
    return 0.5 + (score - 0.5) * keep;
  }

  bool inCooldown(int nowMs) =>
      cooldownUntilMs != null && nowMs < cooldownUntilMs!;

  /// Ranking adjustment in ms (negative = better): proven nodes win
  /// near-ties worth up to 40 ms, repeat failures sink fast. A constant
  /// per node, so the composite comparator stays transitive.
  double adjustmentMs(int nowMs) =>
      -(decayedScore(nowMs) - 0.5) * 80 + consecutiveFailures * 15;

  /// [weight] < 1 for soft evidence (verify timeout: the front hop may
  /// be the slow part), 1 for a hard engine failure / verified exit.
  ChainExitReputation record({
    required bool success,
    required int nowMs,
    double weight = 1,
  }) {
    final safeWeight =
        weight.isFinite ? weight.clamp(0.0, 3.0) : 1.0;
    final alpha = (0.35 * safeWeight).clamp(0.0, 1.0);
    final next =
        decayedScore(nowMs) + alpha * ((success ? 1.0 : 0.0) - decayedScore(nowMs));
    final cf = success ? 0 : consecutiveFailures + 1;
    int? cooldown;
    if (!success && cf >= 2) {
      // 10 min, doubling per extra consecutive failure, capped at 2 h.
      final minutes = math.min(120, 10 << math.min(cf - 2, 4));
      cooldown = nowMs + minutes * 60 * 1000;
    }
    return ChainExitReputation(
      score: next.clamp(0.0, 1.0),
      successes: successes + (success ? 1 : 0),
      failures: failures + (success ? 0 : 1),
      consecutiveFailures: cf,
      lastAtMs: nowMs,
      cooldownUntilMs: success ? null : (cooldown ?? cooldownUntilMs),
    );
  }

  Map<String, Object?> toJson() => {
    's': score,
    'ok': successes,
    'bad': failures,
    'cf': consecutiveFailures,
    'at': lastAtMs,
    'cd': cooldownUntilMs,
  };

  static ChainExitReputation? fromJson(Object? value) {
    if (value is! Map) return null;
    int count(Object? v) => v is num ? v.toInt().clamp(0, 100000) : 0;
    int? stamp(Object? v) => v is num && v > 0 ? v.toInt() : null;
    final raw = value['s'];
    return ChainExitReputation(
      score: raw is num ? raw.toDouble().clamp(0.0, 1.0) : 0.5,
      successes: count(value['ok']),
      failures: count(value['bad']),
      consecutiveFailures: count(value['cf']),
      lastAtMs: stamp(value['at']),
      cooldownUntilMs: stamp(value['cd']),
    );
  }
}

/// The whole local book: bounded, pruned, tolerant of corrupt storage.
class ChainExitReputationBook {
  ChainExitReputationBook([Map<String, ChainExitReputation>? entries])
    : entries = entries ?? {};

  final Map<String, ChainExitReputation> entries;
  static const maxEntries = 256;
  static const _maxAgeMs = 30 * 24 * 3600 * 1000;

  ChainExitReputation? of(String ip, String? protocol) =>
      entries[chainExitReputationKey(ip, protocol)];

  void record(
    String ip,
    String? protocol, {
    required bool success,
    required int nowMs,
    double weight = 1,
  }) {
    final key = chainExitReputationKey(ip, protocol);
    entries[key] = (entries[key] ?? const ChainExitReputation()).record(
      success: success,
      nowMs: nowMs,
      weight: weight,
    );
    prune(nowMs);
  }

  void prune(int nowMs) {
    entries.removeWhere(
      (_, r) => r.lastAtMs == null || nowMs - r.lastAtMs! > _maxAgeMs,
    );
    if (entries.length <= maxEntries) return;
    final sorted = entries.entries.toList()
      ..sort((a, b) => (b.value.lastAtMs ?? 0).compareTo(a.value.lastAtMs ?? 0));
    entries
      ..clear()
      ..addEntries(sorted.take(maxEntries));
  }

  Map<String, Object?> toJson() => {
    for (final e in entries.entries) e.key: e.value.toJson(),
  };

  static ChainExitReputationBook fromJson(Object? value) {
    final book = ChainExitReputationBook();
    if (value is Map) {
      for (final e in value.entries) {
        final rep = ChainExitReputation.fromJson(e.value);
        if (e.key is String && rep != null) book.entries[e.key as String] = rep;
      }
    }
    return book;
  }
}

/// Exit verification gate verdict for one applied node.
enum ChainExitVerify {
  /// Still connecting; keep waiting.
  pending,

  /// Engine reports this exact node connected through the chain.
  verified,

  /// Engine reported an error for this attempt.
  failed,

  /// Not connecting at all (user disconnected): nothing to verify, and
  /// the node must not be penalised for it.
  skipped,

  /// Waited the full budget without the exit coming up. Soft evidence:
  /// the WARP front hop may be the slow part, not this exit.
  timedOut,
}

/// Pure gate decision. [gateServerMatches] is whether the engine's
/// current VPN Gate server is the node just applied; a stale error
/// from the previous node during the grace window is not this node's
/// failure.
ChainExitVerify chainExitVerifyDecide({
  required bool enabled,

  /// Whether a connection was up or coming up when the node was
  /// applied. Applying while disconnected only stores the selection.
  required bool expectConnecting,
  required bool phaseConnected,
  required bool phaseError,
  required bool phaseTransitional,
  required String chainStage,
  required String gateStage,
  required bool gateServerMatches,
  required bool graceElapsed,
  required bool budgetElapsed,
}) {
  if (!enabled || !expectConnecting) return ChainExitVerify.skipped;
  if (phaseConnected &&
      gateStage == 'connected' &&
      gateServerMatches &&
      chainStage == 'connected') {
    return ChainExitVerify.verified;
  }
  final hardError =
      phaseError || chainStage == 'error' || gateStage == 'error';
  if (hardError && (gateServerMatches || graceElapsed)) {
    return ChainExitVerify.failed;
  }
  if (!phaseConnected && !phaseTransitional && !phaseError) {
    // Went idle after apply (user disconnected / engine stopped):
    // not this node's fault, never penalise it.
    return graceElapsed ? ChainExitVerify.skipped : ChainExitVerify.pending;
  }
  if (budgetElapsed) return ChainExitVerify.timedOut;
  return ChainExitVerify.pending;
}

enum ChainExitWatchdog { none, switchNode }

/// Runtime watchdog decision: switch only on sustained bad health,
/// never while the user is editing/saving, with an hourly switch cap
/// and cooldown so a flapping front hop cannot churn exits.
ChainExitWatchdog chainExitWatchdogDecide({
  required bool enabled,
  required bool expectConnected,
  required bool healthy,
  required int consecutiveBad,
  required bool inCooldown,
  required int switchesLastHour,
  required bool hasCandidate,
  required bool busyOrDirty,
  int badThreshold = 2,
  int maxSwitchesPerHour = 3,
}) {
  if (!enabled ||
      !expectConnected ||
      healthy ||
      busyOrDirty ||
      inCooldown ||
      !hasCandidate ||
      switchesLastHour >= maxSwitchesPerHour ||
      consecutiveBad < badThreshold) {
    return ChainExitWatchdog.none;
  }
  return ChainExitWatchdog.switchNode;
}

/// v2.5 链式会话健康（纯判定）：把引擎阶段+看门狗计数翻译成人话。
/// 只描述状态与下一步，不触发切换（动作仍由
/// [chainExitWatchdogDecide] 与出口验证门决定）。
class ChainSessionHealth {
  const ChainSessionHealth(this.level, this.labelZh, this.detailZh);
  final String level; // healthy/degraded/transitional/down/idle
  final String labelZh;
  final String detailZh;
}

ChainSessionHealth chainSessionHealth({
  required bool enabled,
  required bool phaseConnected,
  required bool phaseError,
  required bool phaseTransitional,
  required String chainStage,
  required String gateStage,
  int consecutiveBad = 0,
  int switchesLastHour = 0,
  bool inCooldown = false,
}) {
  if (!enabled) {
    return const ChainSessionHealth(
        'idle', '链式出口未启用', '启用并选择节点后，看门狗在本页前台盯健康。');
  }
  if (phaseConnected && chainStage == 'connected' && gateStage == 'connected') {
    return ChainSessionHealth(
        'healthy',
        '链式会话健康',
        switchesLastHour > 0
            ? '出口已连接（近 1 小时自动切换 $switchesLastHour 次，留意节点稳定性）。'
            : 'WARP 前置与链式出口均已连接。');
  }
  if (phaseTransitional) {
    return const ChainSessionHealth(
        'transitional', '连接变化中', '引擎正在重连，看门狗不插手，避免与引擎打架。');
  }
  final hardBad =
      phaseError || chainStage == 'error' || gateStage == 'error';
  if (hardBad) {
    return ChainSessionHealth(
        'down',
        '链式会话异常',
        inCooldown
            ? '看门狗冷却中（防来回跳），冷却后仍异常将自动切备选并验证出口。'
            : '连续异常 $consecutiveBad 轮，达阈值后自动切下一个备选并验证出口'
                '（顺序切换，单会话不并行拨号）。');
  }
  if (!phaseConnected) {
    return const ChainSessionHealth(
        'idle', '未连接', '连接后验证出口并开始健康盯防；未连接时不惩罚节点信誉。');
  }
  return ChainSessionHealth('degraded', '出口未完全确认',
      '隧道已连接但链式出口阶段为 $chainStage / $gateStage，持续异常将触发看门狗。');
}
