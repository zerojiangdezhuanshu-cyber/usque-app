import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/models/chain_exit_reputation.dart';
import 'package:usque/models/professional_center.dart';
import 'package:usque/models/warp_endpoint_auto.dart';

EngineSnapshot connected({int? rtt, int? lossBp, int reconnects = 0}) =>
    EngineSnapshot(
      phase: ConnectionPhase.connected,
      reconnectCount: reconnects,
      networkQuality: NetworkQualitySnapshot(
        metrics: NetworkConnectionMetrics(
          smoothedRttMilliseconds: rtt,
          rttVarianceMilliseconds: 5,
          intervalLossBasisPoints: lossBp,
        ),
      ),
    );

UsqueProfile profile({
  List<RoutingRule> rules = const [],
  List<String> bypassDomains = const [],
  List<String> bypassCidrs = const [],
  DnsMode dnsMode = DnsMode.tunnel,
}) => UsqueProfile(
  id: 'test',
  name: 'Test',
  dnsMode: dnsMode,
  routing: RoutingSettings(rules: rules),
  bypassDomains: bypassDomains,
  bypassCidrs: bypassCidrs,
);

void main() {
  group('connection quality grade (real metrics only)', () {
    test('disconnected and unmeasured never get a score', () {
      expect(
        assessConnectionQuality(const EngineSnapshot()).grade,
        QualityGrade.disconnected,
      );
      final unmeasured = assessConnectionQuality(connected());
      expect(unmeasured.grade, QualityGrade.unknown);
      expect(unmeasured.score, isNull);
    });

    test('low RTT grades excellent, high RTT + loss grades poor', () {
      final good = assessConnectionQuality(connected(rtt: 40, lossBp: 0));
      expect(good.grade, QualityGrade.excellent);
      expect(good.score, greaterThanOrEqualTo(90));
      final poor = assessConnectionQuality(
        connected(rtt: 420, lossBp: 500, reconnects: 3),
      );
      expect(poor.grade, QualityGrade.poor);
      expect(poor.lossPercent, 5.0);
    });
  });

  group('failover policy', () {
    test('parse falls back to balanced, switches mirror Buff fields', () {
      expect(FailoverPolicy.parse('nope'), FailoverPolicy.balanced);
      expect(FailoverPolicy.off.warpBuffSwitches['failover'], isFalse);
      expect(FailoverPolicy.balanced.warpBuffSwitches['autoFailover'], isTrue);
      expect(FailoverPolicy.aggressive.warpBuffSwitches['sticky'], isFalse);
    });

    test('infers policy from a pre-existing Buff save', () {
      expect(
        FailoverPolicy.inferFromWarpBuff(
          const WarpBuffSettings(failover: false, watchdog: false),
        ),
        FailoverPolicy.off,
      );
      expect(
        FailoverPolicy.inferFromWarpBuff(
          const WarpBuffSettings(autoFailover: false),
        ),
        FailoverPolicy.conservative,
      );
      expect(
        FailoverPolicy.inferFromWarpBuff(const WarpBuffSettings()),
        FailoverPolicy.balanced,
      );
    });
  });

  group('routing tester', () {
    final p = profile(
      rules: [
        RoutingRule.create('example.com', RoutingAction.direct),
        RoutingRule.create('ads.example.com', RoutingAction.reject),
        RoutingRule.create('203.0.113.0/24', RoutingAction.reject),
        RoutingRule.create('203.0.113.128/25', RoutingAction.direct),
      ],
      bypassDomains: const ['bank.example.org'],
      bypassCidrs: const ['192.168.0.0/16'],
    );

    test('most specific domain rule wins, subdomains included', () {
      expect(evaluateRouting('www.example.com', p).actionLabel, '直连');
      expect(
        evaluateRouting('https://ads.example.com:443/x', p).actionLabel,
        '拒绝（拦截）',
      );
      expect(evaluateRouting('bank.example.org', p).actionLabel, '直连');
    });

    test('most specific CIDR wins; bypass and default handled', () {
      expect(evaluateRouting('203.0.113.9', p).actionLabel, '拒绝（拦截）');
      expect(evaluateRouting('203.0.113.200', p).actionLabel, '直连');
      expect(evaluateRouting('192.168.1.5', p).actionLabel, '直连');
      expect(evaluateRouting('other.example.net', p).actionLabel, '走隧道（代理）');
      expect(evaluateRouting('8.8.8.8', p).actionLabel, '走隧道（代理）');
    });

    test('invalid input is rejected honestly', () {
      expect(evaluateRouting('', p).valid, isFalse);
      expect(evaluateRouting('not a host', p).valid, isFalse);
      expect(evaluateRouting('localhost', p).valid, isFalse);
    });
  });

  group('probe / speed caches', () {
    test('fresh probe cache parses, stale and corrupt are dropped', () {
      const now = 1000000000000;
      final candidate = warpEndpointCandidatesExpanded().first;
      final raw = jsonEncode([
        {
          'key': candidate.key,
          'samples': [42, 48, 45],
          'attempts': 3,
          'udp': true,
          'colo': 'NRT',
          'at': now - 60000,
        },
        {
          'key': candidate.key,
          'samples': [10],
          'attempts': 1,
          'at': now - 999999999,
        },
      ]);
      final summary = parseWarpProbeCache(raw, now);
      expect(summary.probes, hasLength(1));
      expect(summary.best?.avgMs, 45);
      expect(summary.coloByKey[candidate.key], 'NRT');
      expect(parseWarpProbeCache('not json', now).probes, isEmpty);
      expect(parseWarpProbeCache(null, now).best, isNull);
    });

    test('speed history is fresh-only and newest first', () {
      const now = 1000000000000;
      final raw = jsonEncode([
        {'key': 'a:443', 'down': 50.0, 'up': 10.0, 'at': now - 120000},
        {'key': 'b:443', 'down': 80.0, 'up': 20.0, 'at': now - 60000},
        {'key': 'old:443', 'down': 999.0, 'up': 999.0, 'at': now - 999999999},
      ]);
      final history = parseSpeedHistory(raw, now);
      expect(history.map((e) => e.endpointKey), ['b:443', 'a:443']);
      expect(parseSpeedHistory('[]', now), isEmpty);
    });
  });

  group('reputation, DNS, diagnostics, formatting', () {
    test('reputation summary counts proven and cooling down', () {
      const now = 1000000000000;
      final book = ChainExitReputationBook();
      book.record('203.0.113.1', 'tcp', success: true, nowMs: now);
      book.record('203.0.113.2', 'udp', success: false, nowMs: now);
      book.record('203.0.113.2', 'udp', success: false, nowMs: now);
      final summary = summarizeReputation(book, now);
      expect(summary.total, 2);
      expect(summary.proven, 1);
      expect(summary.coolingDown, 1);
      expect(summary.top.first.$1, '203.0.113.1|tcp');
    });

    test('DNS posture follows real settings', () {
      expect(assessDnsProtection(profile()).status, HealthStatus.ok);
      expect(
        assessDnsProtection(profile(dnsMode: DnsMode.system)).status,
        HealthStatus.bad,
      );
      expect(
        assessDnsProtection(profile(dnsMode: DnsMode.localConfigured)).status,
        HealthStatus.warn,
      );
    });

    test('diagnostics export is whitelist-only and sanitized', () {
      final text = buildSanitizedDiagnostics(
        snapshot: connected(rtt: 40, lossBp: 0),
        profile: profile(),
        perApp: const PerAppProxySettings(),
        failoverPolicy: FailoverPolicy.balanced,
        now: DateTime(2026, 12, 29),
      );
      expect(text, contains('质量评级: 优秀'));
      expect(text.toLowerCase(), isNot(contains('private')));
      expect(
        sanitizeDiagnosticsText('ok line\nprivate-key: abc\ntoken=xyz'),
        'ok line',
      );
    });

    test('corrupt probe cache types are dropped, never throw', () {
      const now = 1000000000000;
      final candidate = warpEndpointCandidatesExpanded().first;
      final raw = jsonEncode([
        {'key': candidate.key, 'samples': 'oops', 'attempts': 'x', 'at': 'y'},
        {
          'key': candidate.key,
          'samples': [40, 'bad', 44],
          'attempts': -3,
          'v6': 'z',
          'at': now - 1000,
        },
      ]);
      final summary = parseWarpProbeCache(raw, now);
      expect(summary.probes, hasLength(1));
      expect(summary.best?.avgMs, 42);
      expect(summary.probes.single.attempts, 2);
    });

    test('empty ipv4 does not shadow a real ipv6 exit', () {
      final items = buildHealthItems(
        const EngineSnapshot(
          phase: ConnectionPhase.connected,
          exit: ExitInfo(ipv4: '', ipv6: '2001:db8::1'),
        ),
        profile(),
      );
      expect(items[1].detail, contains('2001:db8::1'));
    });

    test('formatters', () {
      expect(formatBytes(512), '512 B');
      expect(formatBytes(1536), '1.5 KB');
      expect(formatProfessionalRate(1048576), '1.0 MB/s');
      expect(formatAge(null, 0), '—');
    });
  });
}
