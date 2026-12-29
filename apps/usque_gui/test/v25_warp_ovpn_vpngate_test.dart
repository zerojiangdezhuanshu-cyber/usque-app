import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/models/chain_exit_reputation.dart';
import 'package:usque/models/openvpn_buff.dart';
import 'package:usque/models/warp_endpoint_auto.dart';

WarpEndpointProbe warpProbe({
  List<int> samples = const [38, 42, 45, 48, 50],
  int attempts = 5,
  bool? udp = true,
  bool viaTunnel = false,
  int port = 443,
}) =>
    WarpEndpointProbe(
      candidate: WarpEndpointCandidate(
          '162.159.199.2', '2606:4700:104::2', port, '199.2',
          h3: true),
      samplesMs: samples,
      attempts: attempts,
      udpResponded: udp,
      probedViaTunnel: viaTunnel,
    );

VpnGateServer gateNode({
  VpnGateProbeStatus status = VpnGateProbeStatus.verified,
  String? protocol = 'tcp',
  int? sessions,
  DateTime? checkedAt,
}) =>
    VpnGateServer(
      id: 'n1',
      ip: '203.0.113.9',
      hostname: 'public-vpn-9.example.jp',
      configSha256: 'hash-n1',
      countryCode: 'JP',
      protocol: protocol,
      pingMs: 80,
      sessions: sessions,
      pool: VpnGatePoolMetadata(vpnStatus: status, checkedAt: checkedAt),
    );

void main() {
  group('v2.5 WARP hunt progress + explanation + health', () {
    test('progress fraction and staged summary use real counts', () {
      const progress = WarpHuntProgress(
        stage: WarpHuntStage.expand,
        scanned: 1024,
        total: 4098,
        verified: 40,
        qualified: 3,
        elapsedMs: 4200,
      );
      expect(progress.fraction, closeTo(0.25, 0.01));
      final text = progress.summaryZh(scope: '四国', targetMs: 50);
      expect(text, contains('扩扫剩余候选'));
      expect(text, contains('1024/4098'));
      expect(text, contains('已精测 40'));
      expect(text, contains('达标 3'));
      const empty = WarpHuntProgress(
        stage: WarpHuntStage.core,
        scanned: 0,
        total: 0,
        verified: 0,
        qualified: 0,
        elapsedMs: 0,
      );
      expect(empty.fraction, 0);
    });

    test('explanation shows measured min/median/jitter/loss colo H3', () {
      final text = warpRankExplanation(
        warpProbe(),
        colo: 'NRT',
        settings: const WarpBuffSettings(),
      );
      expect(text, contains('日本·东京成田'));
      expect(text, contains('最低 38ms'));
      expect(text, contains('中位 45ms'));
      expect(text, contains('丢包 0%'));
      expect(text, contains('QUIC 实测有响应（H3）'));
      expect(text, contains('达标'));
      expect(text, contains('MASQUE未验证'));
    });

    test('explanation never fake-labels non-target or tunnel probes', () {
      final sin = warpRankExplanation(
        warpProbe(samples: const [30, 32, 33]),
        colo: 'SIN',
        settings: const WarpBuffSettings(),
      );
      expect(sin, contains('非日韩台港'));
      expect(sin, isNot(contains('⚡达标')));
      final tunnel = warpRankExplanation(
        warpProbe(viaTunnel: true),
        colo: 'NRT',
        settings: const WarpBuffSettings(),
      );
      expect(tunnel, contains('隧道内探测不算达标'));
      final slow = warpRankExplanation(
        warpProbe(samples: const [90, 120, 200], attempts: 5),
        colo: 'ICN',
        settings: const WarpBuffSettings(),
      );
      expect(slow, contains('未达标'));
      expect(slow, contains('最低 90ms>50ms'));
      expect(slow, contains('丢包 40%>20%'));
    });

    test('session health levels', () {
      const settings = WarpBuffSettings();
      expect(
        warpSessionHealth(
          expectConnected: false,
          isConnected: false,
          isError: false,
          settings: settings,
        ).level,
        'idle',
      );
      expect(
        warpSessionHealth(
          expectConnected: true,
          isConnected: true,
          isError: false,
          settings: settings,
          currentAvgMs: 45,
          jitterMs: 5,
        ).level,
        'healthy',
      );
      expect(
        warpSessionHealth(
          expectConnected: true,
          isConnected: true,
          isError: false,
          settings: settings,
          currentAvgMs: 400,
          consecutiveBad: 1,
        ).level,
        'degraded',
      );
      expect(
        warpSessionHealth(
          expectConnected: true,
          isConnected: true,
          isError: false,
          settings: settings,
          currentAvgMs: 45,
          cooldownSecondsRemaining: 30,
        ).level,
        'cooldown',
      );
      expect(
        warpSessionHealth(
          expectConnected: true,
          isConnected: false,
          isError: true,
          settings: settings,
        ).level,
        'down',
      );
      // Connected but no sample yet is not degradation.
      expect(
        warpSessionHealth(
          expectConnected: true,
          isConnected: true,
          isError: false,
          settings: settings,
        ).level,
        'healthy',
      );
      // All probes failed (loss carries the evidence) is degradation.
      expect(
        warpSessionHealth(
          expectConnected: true,
          isConnected: true,
          isError: false,
          settings: settings,
          lossPercent: 100,
        ).level,
        'degraded',
      );
    });

    test('preset never rewrites the failover policy switches', () {
      const policy = WarpBuffSettings(
        failover: false,
        watchdog: false,
        autoFailover: false,
        autoReconnect: false,
        sticky: true,
      );
      for (final id in ['speed', 'latency', 'antiblock', 'stable', 'allround']) {
        final next = warpBuffPreset(id, policy);
        expect(next.failover, isFalse, reason: id);
        expect(next.watchdog, isFalse, reason: id);
        expect(next.autoFailover, isFalse, reason: id);
        expect(next.autoReconnect, isFalse, reason: id);
        expect(next.sticky, isTrue, reason: id);
      }
    });
  });

  group('v2.5 OpenVPN remote explanation', () {
    test('reachable UDP under antiblock explains penalty, published only', () {
      const probe = RemoteProbe(
        remote: OvpnRemote('vpn.example.jp', 1194, 'udp'),
        proto: 'udp',
        reachable: true,
        latencyMs: 60,
        dnsMs: 12,
        detail: 'UDP hard-reset 有响应',
      );
      final text = remoteProbeExplanation(probe, china: true);
      expect(text, contains('UDP 为配置已公开协议'));
      expect(text, contains('直连可达 60ms'));
      expect(text, contains('+120ms'));
      expect(text, contains('DNS 12ms'));
    });

    test('unknown proto is never guessed; chain unreachable not dead', () {
      const unknown = RemoteProbe(
        remote: OvpnRemote('vpn.example.jp', 1194, ''),
        proto: '',
        reachable: null,
        detail: '协议未写明',
      );
      expect(remoteProbeExplanation(unknown), contains('不猜 TCP/UDP'));
      const dead = RemoteProbe(
        remote: OvpnRemote('vpn.example.jp', 443, 'tcp'),
        proto: 'tcp',
        reachable: false,
        detail: 'TCP 超时',
      );
      expect(
        remoteProbeExplanation(dead, chainViaWarp: true),
        contains('不判死'),
      );
    });
  });

  group('v2.5 VPN Gate volunteer risk + explanation + backoff', () {
    test('risk note and flags are honest', () {
      expect(vpnGateVolunteerRiskNote, contains('志愿者共享出口'));
      expect(vpnGateVolunteerRiskNote, contains('敏感账号'));
      final now = DateTime(2026, 12, 29, 12);
      final flags = vpnGateVolunteerRiskFlags(
        gateNode(
          status: VpnGateProbeStatus.unknown,
          protocol: null,
          sessions: 45,
          checkedAt: now.subtract(const Duration(days: 2)),
        ),
        now: now,
      );
      expect(flags, contains('池探测未验证'));
      expect(flags, contains('协议未报告（不猜 TCP/UDP）'));
      expect(flags.any((f) => f.contains('拥挤')), isTrue);
      expect(flags.any((f) => f.contains('超 24 小时')), isTrue);
      expect(flags, contains('住宅未验证'));
    });

    test('rank explanation distinguishes measured RTT from reported ping', () {
      final measured = vpnGateRankExplanation(
        gateNode(),
        measuredRttMs: const {'n1': 55},
      );
      expect(measured, contains('本机实测主机 RTT 55ms'));
      expect(measured, contains('池探测已验证'));
      final reported = vpnGateRankExplanation(gateNode());
      expect(reported, contains('数据源 ping 80ms（非本机视角'));
      final timedOut = vpnGateRankExplanation(
        gateNode(),
        measuredRttMs: const {'n1': null},
      );
      expect(timedOut, contains('不判死'));
    });

    test('stability tolerates corrupt negative pool counts', () {
      final node = VpnGateServer(
        id: 'n2',
        ip: '203.0.113.10',
        hostname: 'public-vpn-10.example.jp',
        configSha256: 'hash-n2',
        pool: const VpnGatePoolMetadata(
          scheduled: VpnGateProbeResult(attempts: -5, successes: -1),
        ),
      );
      expect(vpnGateStability(node), 0.5);
    });

    test('refresh backoff doubles, caps, manual note, success resets', () {
      final backoff = VpnGateRefreshBackoff();
      expect(backoff.allowsAuto(0), isTrue);
      backoff.recordFailure(0);
      expect(backoff.allowsAuto(60 * 1000), isFalse);
      expect(backoff.allowsAuto(2 * 60 * 1000), isTrue);
      expect(backoff.noteZh(0), contains('手动刷新仍可'));
      for (var i = 0; i < 6; i++) {
        backoff.recordFailure(0);
      }
      expect(VpnGateRefreshBackoff.delayMinutesFor(99), 30);
      expect(backoff.remainingSeconds(0), 30 * 60);
      backoff.recordSuccess();
      expect(backoff.failures, 0);
      expect(backoff.allowsAuto(0), isTrue);
      expect(backoff.noteZh(0), isNull);
    });
  });

  group('v2.5 chain session health', () {
    test('levels follow engine stages without inventing state', () {
      expect(
        chainSessionHealth(
          enabled: false,
          phaseConnected: false,
          phaseError: false,
          phaseTransitional: false,
          chainStage: 'disabled',
          gateStage: 'disabled',
        ).level,
        'idle',
      );
      expect(
        chainSessionHealth(
          enabled: true,
          phaseConnected: true,
          phaseError: false,
          phaseTransitional: false,
          chainStage: 'connected',
          gateStage: 'connected',
        ).level,
        'healthy',
      );
      expect(
        chainSessionHealth(
          enabled: true,
          phaseConnected: false,
          phaseError: false,
          phaseTransitional: true,
          chainStage: 'connecting',
          gateStage: 'connecting',
        ).level,
        'transitional',
      );
      final down = chainSessionHealth(
        enabled: true,
        phaseConnected: false,
        phaseError: true,
        phaseTransitional: false,
        chainStage: 'error',
        gateStage: 'error',
        consecutiveBad: 2,
      );
      expect(down.level, 'down');
      expect(down.detailZh, contains('顺序切换'));
    });
  });
}
