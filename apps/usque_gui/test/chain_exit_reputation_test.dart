import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/models/chain_exit_reputation.dart';

VpnGateServer node(String id, String ip, {int ping = 50}) => VpnGateServer(
  id: id,
  ip: ip,
  hostname: 'public-vpn-$id.example.jp',
  configSha256: 'hash-$id',
  countryCode: 'JP',
  protocol: 'tcp',
  pingMs: ping,
  speedBps: 10000000,
  pool: const VpnGatePoolMetadata(vpnStatus: VpnGateProbeStatus.verified),
);

void main() {
  group('local reputation learning', () {
    test('success raises, failure lowers, evidence decays to neutral', () {
      final book = ChainExitReputationBook();
      const t0 = 1000000000000;
      book.record('203.0.113.1', 'tcp', success: true, nowMs: t0);
      book.record('203.0.113.1', 'tcp', success: true, nowMs: t0);
      final good = book.of('203.0.113.1', 'tcp')!;
      expect(good.score, greaterThan(0.6));
      expect(good.adjustmentMs(t0), lessThan(0));
      // 30 days later the hero must re-prove itself.
      expect(good.decayedScore(t0 + 30 * 24 * 3600 * 1000),
          closeTo(0.5, 0.01));

      book.record('203.0.113.2', 'tcp', success: false, nowMs: t0);
      final bad = book.of('203.0.113.2', 'tcp')!;
      expect(bad.score, lessThan(0.5));
      expect(bad.inCooldown(t0), isFalse, reason: 'one failure is not proof');
    });

    test('repeat failures cool down, success clears, soft weight is gentler',
        () {
      final book = ChainExitReputationBook();
      const t0 = 1000000000000;
      book.record('203.0.113.3', 'udp', success: false, nowMs: t0);
      book.record('203.0.113.3', 'udp', success: false, nowMs: t0);
      final cooled = book.of('203.0.113.3', 'udp')!;
      expect(cooled.inCooldown(t0), isTrue);
      expect(cooled.inCooldown(t0 + 11 * 60 * 1000), isFalse);
      book.record('203.0.113.3', 'udp',
          success: true, nowMs: t0 + 12 * 60 * 1000);
      final cleared = book.of('203.0.113.3', 'udp')!;
      expect(cleared.consecutiveFailures, 0);
      expect(cleared.inCooldown(t0 + 12 * 60 * 1000), isFalse);

      final soft = ChainExitReputationBook()
        ..record('203.0.113.4', 'tcp',
            success: false, nowMs: t0, weight: 0.5);
      final hard = ChainExitReputationBook()
        ..record('203.0.113.4', 'tcp', success: false, nowMs: t0);
      expect(soft.of('203.0.113.4', 'tcp')!.score,
          greaterThan(hard.of('203.0.113.4', 'tcp')!.score));
    });

    test('json round-trips and corrupt storage is an empty book', () {
      final book = ChainExitReputationBook()
        ..record('203.0.113.5', 'tcp', success: true, nowMs: 123456789);
      final restored = ChainExitReputationBook.fromJson(book.toJson());
      expect(restored.of('203.0.113.5', 'tcp')!.successes, 1);
      expect(ChainExitReputationBook.fromJson('junk').entries, isEmpty);
      expect(ChainExitReputationBook.fromJson(null).entries, isEmpty);
      expect(
        ChainExitReputationBook.fromJson({
          'x|tcp': {'s': 99, 'ok': -3},
        }).of('x', 'tcp')!.score,
        1.0,
        reason: 'corrupt values are clamped, never trusted raw',
      );
    });

    test('ranking: proven node wins near-tie, cooled node is skipped', () {
      const t0 = 1000000000000;
      final fast = node('fast', '203.0.113.10', ping: 40);
      final proven = node('proven', '203.0.113.11', ping: 55);
      final book = ChainExitReputationBook();
      for (var i = 0; i < 4; i++) {
        book.record(proven.ip, 'tcp', success: true, nowMs: t0);
      }
      final chain = vpnGateFailoverChain(
        [fast, proven],
        l4: false,
        reputation: book,
        reputationNowMs: t0,
      );
      expect(chain.first.id, 'proven');

      book.record(fast.ip, 'tcp', success: false, nowMs: t0);
      book.record(fast.ip, 'tcp', success: false, nowMs: t0);
      final cooled = vpnGateFailoverChain(
        [fast, proven],
        l4: false,
        reputation: book,
        reputationNowMs: t0,
      );
      expect(cooled.map((s) => s.id), ['proven'],
          reason: 'cooled-down node skipped while an alternative exists');

      final onlyCooled = vpnGateFailoverChain(
        [fast],
        l4: false,
        reputation: book,
        reputationNowMs: t0,
      );
      expect(onlyCooled.map((s) => s.id), ['fast'],
          reason: 'all cooled down: still available, not an empty chain');
    });
  });

  group('exit verification gate', () {
    ChainExitVerify decide({
      bool expectConnecting = true,
      bool connected = false,
      bool error = false,
      bool transitional = true,
      String chain = 'connecting_server',
      String gate = 'connecting_server',
      bool matches = false,
      bool grace = false,
      bool budget = false,
    }) => chainExitVerifyDecide(
      enabled: true,
      expectConnecting: expectConnecting,
      phaseConnected: connected,
      phaseError: error,
      phaseTransitional: transitional,
      chainStage: chain,
      gateStage: gate,
      gateServerMatches: matches,
      graceElapsed: grace,
      budgetElapsed: budget,
    );

    test('verified only when this exact node is connected', () {
      expect(
        decide(
          connected: true,
          transitional: false,
          chain: 'connected',
          gate: 'connected',
          matches: true,
        ),
        ChainExitVerify.verified,
      );
      // Old node still up during the switch is not verification.
      expect(
        decide(
          connected: true,
          transitional: false,
          chain: 'connected',
          gate: 'connected',
          matches: false,
        ),
        ChainExitVerify.pending,
      );
    });

    test('disconnected apply skips; stale error in grace is pending', () {
      expect(decide(expectConnecting: false), ChainExitVerify.skipped);
      expect(
        decide(error: true, transitional: false, chain: 'error', gate: 'error'),
        ChainExitVerify.pending,
        reason: 'previous node error inside grace window',
      );
      expect(
        decide(
          error: true,
          transitional: false,
          chain: 'error',
          gate: 'error',
          grace: true,
        ),
        ChainExitVerify.failed,
      );
      expect(decide(budget: true), ChainExitVerify.timedOut);
    });
  });

  group('watchdog decision', () {
    ChainExitWatchdog decide({
      bool healthy = false,
      int bad = 2,
      bool cooldown = false,
      int switches = 0,
      bool candidate = true,
      bool busy = false,
    }) => chainExitWatchdogDecide(
      enabled: true,
      expectConnected: true,
      healthy: healthy,
      consecutiveBad: bad,
      inCooldown: cooldown,
      switchesLastHour: switches,
      hasCandidate: candidate,
      busyOrDirty: busy,
    );

    test('switches only on sustained bad health within caps', () {
      expect(decide(), ChainExitWatchdog.switchNode);
      expect(decide(bad: 1), ChainExitWatchdog.none);
      expect(decide(healthy: true), ChainExitWatchdog.none);
      expect(decide(cooldown: true), ChainExitWatchdog.none);
      expect(decide(switches: 3), ChainExitWatchdog.none);
      expect(decide(candidate: false), ChainExitWatchdog.none);
      expect(decide(busy: true), ChainExitWatchdog.none);
    });
  });
}
