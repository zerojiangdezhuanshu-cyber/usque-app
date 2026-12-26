import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/warp_endpoint_auto.dart';
import 'package:usque/models/openvpn_buff.dart';

void main() {
  test('expanded candidates hunt low latency', () {
    final all = warpEndpointCandidatesExpanded();
    expect(all.length, greaterThan(1000));
    expect(all.any((c) => c.ipv6Only), isTrue);
    expect(all.where((c) => c.h3).length, greaterThan(2));
    expect(warpEndpointCandidatesExpanded(lowLatencyHunt: false).length,
        warpEndpointCandidates.length);
  });
  test('H2 H3 groups and country groups', () {
    WarpEndpointProbe p(String ip, bool h3, int ms) => WarpEndpointProbe(
        candidate: WarpEndpointCandidate(ip, '::1', 443, ip, h3: h3),
        samplesMs: [ms], attempts: 1, udpResponded: h3);
    final ranked = [p('1.1.1.2', true, 45), p('1.1.1.3', false, 60)];
    final g = warpH2H3Groups(ranked);
    expect(g.h3.length, 1);
    expect(g.h2.length, 1);
    final cg = warpCountryGroups(ranked, {'1.1.1.2:443': '日本'});
    expect(cg['日本']!.length, 1);
    expect(cg['未知地区']!.length, 1);
  });
  test('warp buff json roundtrip and conflicts', () {
    const w = WarpBuffSettings(sameCountry: '日本', preferH3: true);
    final back = WarpBuffSettings.fromJson(w.toJson());
    expect(back.sameCountry, '日本');
    expect(warpBuffConflicts(w).join(), contains('同时叠加'));
  });
  test('standalone throughput settings roundtrip and turbo preset', () {
    const w = WarpBuffSettings(
        useMode: 'standalone', masqueConnections: 6, mtu: 1400,
        congestion: 'bbr3', speedStreams: 8);
    final back = WarpBuffSettings.fromJson(w.toJson());
    expect(back.standalone, isTrue);
    expect(back.masqueConnections, 6);
    expect(back.mtu, 1400);
    expect(back.congestion, 'bbr3');
    final turbo = warpBuffPreset('turbo', const WarpBuffSettings());
    expect(turbo.masqueConnections, 8);
    expect(turbo.watchdog, isTrue);
    expect(turbo.autoFailover, isTrue);
  });
  test('japan rank by latency plus measured throughput, failover next', () {
    WarpEndpointProbe p(String ip, int ms) => WarpEndpointProbe(
        candidate: WarpEndpointCandidate(ip, '::1', 443, ip),
        samplesMs: [ms, ms], attempts: 2);
    final probes = [p('162.159.199.3', 60), p('162.159.199.4', 70),
        p('162.159.199.5', 40)];
    final colo = {
      '162.159.199.3:443': 'NRT',
      '162.159.199.4:443': 'KIX',
      '162.159.199.5:443': 'LAX',
    };
    final speed = {
      '162.159.199.4:443': const WarpSpeedResult(
          endpointKey: '162.159.199.4:443',
          downMbps: 300, upMbps: 100, atMs: 1),
    };
    final jp = rankWarpJapan(probes, colo, speed);
    expect(jp.length, 2); // 非日本不进榜，哪怕延迟最低
    expect(jp.first.candidate.ipv4, '162.159.199.4'); // 实测吞吐反超
    expect(warpNextJapanFailover(jp, jp.first.candidate.key)!
        .candidate.ipv4, '162.159.199.3');
  });
  test('watchdog reconnect failover sticky', () {
    const w = WarpBuffSettings(targetMs: 80);
    expect(
        warpWatchdogDecide(
            expectConnected: true, isConnected: false, isError: true,
            settings: w),
        WarpWatchdogAction.reconnect);
    expect(
        warpWatchdogDecide(
            expectConnected: true, isConnected: true, isError: false,
            settings: w, currentAvgMs: 300, consecutiveBad: 2),
        WarpWatchdogAction.failover);
    // 只是略差不切（粘性）
    expect(
        warpWatchdogDecide(
            expectConnected: true, isConnected: true, isError: false,
            settings: w, currentAvgMs: 90, jitterMs: 5, consecutiveBad: 0),
        WarpWatchdogAction.none);
    expect(
        warpWatchdogDecide(
            expectConnected: false, isConnected: false, isError: true,
            settings: w),
        WarpWatchdogAction.none);
  });
  test('tcp udp buff directives generated, allround default kept', () {
    const daily = OvpnBuffSettings();
    expect(daily.preset, 'allround');
    final b = daily.copyWith(
        tcpQueueLimit: 256, tcpFastFailover: true, tlsVersionMin: '1.2');
    final out = buildOptimizedOvpn(
        'client\nremote example.com 443 tcp\n', b);
    expect(out, contains('tcp-queue-limit 256'));
    expect(out, contains('tls-version-min 1.2'));
    final udp = buildOptimizedOvpn('client\nremote example.com 1194 udp\n',
        daily.copyWith(udpFastReconnect: true, muteReplayWarnings: true));
    expect(udp, contains('server-poll-timeout 3'));
    expect(udp, contains('mute-replay-warnings'));
  });
  test('50ms hard target autoswitch and mtu autotune', () {
    WarpEndpointProbe p(String ip, int ms) => WarpEndpointProbe(
        candidate: WarpEndpointCandidate(ip, '::1', 443, ip),
        samplesMs: [ms], attempts: 1);
    expect(warpShouldAutoSwitchTarget(
        current: p('162.159.199.3', 200),
        bestJapan: p('162.159.199.4', 48), targetMs: 50), isTrue);
    expect(warpShouldAutoSwitchTarget(
        current: p('162.159.199.3', 45),
        bestJapan: p('162.159.199.4', 48), targetMs: 50), isFalse);
    expect(warpShouldAutoSwitchTarget(
        current: p('162.159.199.3', 200),
        bestJapan: p('162.159.199.4', 60), targetMs: 50), isFalse);
    expect(warpAutoMtu(lossPercent: 0, jitterMs: 3), 1420);
    expect(warpAutoMtu(lossPercent: 30, jitterMs: 3), 1280);
    expect(warpAutoTuneConnections(current: 4, totalMbps: 80), 6);
    expect(const WarpBuffSettings().targetMs, 50);
    expect(const WarpBuffSettings().masqueConnections, 8);
  });

  test('v2 four countries grouped latency ranked qualified split', () {
    WarpEndpointProbe p(String ip, int ms) => WarpEndpointProbe(
        candidate: WarpEndpointCandidate(ip, '::1', 443, ip),
        samplesMs: [ms], attempts: 1);
    final probes = [p('1.0.0.1', 80), p('1.0.0.2', 40), p('1.0.0.3', 30),
        p('1.0.0.4', 45), p('1.0.0.5', 20)];
    final colo = {'1.0.0.1:443': 'NRT', '1.0.0.2:443': 'KIX',
      '1.0.0.3:443': 'ICN', '1.0.0.4:443': 'HKG', '1.0.0.5:443': 'LAX'};
    final groups = warpTargetCountryGroups(probes, colo);
    expect(groups.keys.toList(), ['日本', '韩国', '香港']);
    expect(groups['日本']!.first.minMs, 40); // 组内延迟升序
    final q = warpQualified(probes, colo);
    expect(q.map((e) => e.minMs).toList(), [30, 40, 45]); // LAX 20 不达标
    expect(const WarpBuffSettings().parallel, 24);
    expect(const WarpBuffSettings().sameCountry, '');
    expect(warpEndpointCandidatesExpanded().length, greaterThan(4000));
  });

  test('five universal presets only, real params both sides', () {
    expect(warpBuffPresets.map((e) => e.$2).toList(),
        ['速度', '延迟', '抗封锁', '稳定', '综合']);
    expect(ovpnBuffPresets.map((e) => e.$2).toList(),
        ['速度', '延迟', '抗封锁', '稳定', '综合']);
    expect(warpBuffPreset('speed', const WarpBuffSettings()).masqueConnections, 8);
    expect(warpBuffPreset('antiblock', const WarpBuffSettings()).preferH2, isTrue);
    expect(warpBuffPreset('latency', const WarpBuffSettings()).parallel, 16);
    expect(ovpnBuffPreset('speed', const OvpnBuffSettings()).bufKb, 4096);
    expect(ovpnBuffPreset('antiblock', const OvpnBuffSettings()).preferProto, 'tcp');
    expect(ovpnBuffPreset('china', const OvpnBuffSettings()).preset, 'antiblock');
  });

  test('v2.0.9 fast probe core order early exit', () {
    final all = warpEndpointCandidatesExpanded();
    final core = all.where((c) => warpIsCoreCandidate(c, const {})).toList();
    expect(core.length, lessThan(800)); // 核心集先测，不全扫 4600
    expect(core.length, greaterThan(500));
    final cached = {all.last.key};
    expect(warpProbeOrder(all, cached).first.key, all.last.key); // 缓存优先
    expect(warpProbeOrder(all, const {}).first.port, 443);
    expect(warpProbeEarlyExit(qualifiedCount: 8, bestQualifiedMs: 49, targetMs: 50), isTrue);
    expect(warpProbeEarlyExit(qualifiedCount: 3, bestQualifiedMs: 45, targetMs: 50), isTrue);
    expect(warpProbeEarlyExit(qualifiedCount: 2, bestQualifiedMs: 45, targetMs: 50), isFalse);
    expect(warpProbeEarlyExit(qualifiedCount: 0, bestQualifiedMs: null, targetMs: 50), isFalse);
  });
}
