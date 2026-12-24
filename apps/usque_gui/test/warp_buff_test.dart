import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/warp_endpoint_auto.dart';
import 'package:usque/models/openvpn_buff.dart';

void main() {
  test('expanded candidates hunt low latency', () {
    final all = warpEndpointCandidatesExpanded();
    expect(all.length, greaterThan(90));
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
  test('tcp udp buff directives generated, daily default kept', () {
    const daily = OvpnBuffSettings();
    expect(daily.preset, 'daily');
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
}
