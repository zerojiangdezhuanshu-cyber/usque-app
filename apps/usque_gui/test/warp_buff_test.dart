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

  test('chain ovpn only emits allowlisted directives, floors timers', () {
    const raw = 'client\ndev tun\nproto udp\n'
        'remote a.example.com 1194 udp\nremote b.example.com 443 tcp\n'
        'cipher AES-256-GCM\nauth SHA256\nsndbuf 2097152\nhand-window 120\n'
        'dhcp-option DNS 1.1.1.1\nsocks-proxy 127.0.0.1 1080\n'
        'comp-lzo\nverb 5\n<ca>\nMIIB\n</ca>\n<tls-crypt>\nKEY\n</tls-crypt>\n';
    final (config, dropped) = buildChainOvpn(
        raw, const OvpnBuffSettings().copyWith(preferProto: 'tcp'));
    // 双公开只选一族（已公开的 tcp），不猜、不混合
    expect(config, contains('remote b.example.com 443'));
    expect(config, isNot(contains('a.example.com')));
    expect(config, contains('proto tcp-client'));
    // 白名单外指令一律不出现，且如实报告
    for (final bad in [
      'sndbuf', 'hand-window', 'dhcp-option', 'socks-proxy', 'comp-lzo',
      'keepalive', 'float', 'replay-window', 'tcp-nodelay',
    ]) {
      expect(config, isNot(contains(bad)), reason: bad);
    }
    expect(dropped.join(), contains('双公开'));
    expect(config, contains('<tls-crypt>'));
    expect(config, contains('verb 3')); // 钳到白名单上限
    expect(config, contains('connect-timeout 15')); // 含 WARP 拨号下限
    expect(config, contains('server-poll-timeout 12'));
    expect(config, contains('tun-mtu 1400'));
    expect(config, contains('mssfix 1360'));
    expect(config, contains('data-ciphers-fallback AES-256-GCM'));
    // 无重复指令（remote 除外）
    final names = config
        .split('\n')
        .map((l) => l.trim())
        .where((l) =>
            l.isNotEmpty && !l.startsWith('#') && !l.startsWith('<') &&
            !l.startsWith('MIIB') && l != 'KEY')
        .map((l) => l.split(' ').first)
        .where((n) => n != 'remote')
        .toList();
    expect(names.toSet().length, names.length, reason: names.join(','));
  });

  test('chain ovpn udp ranked order and mtu clamp', () {
    const raw = 'client\ndev tun\nremote slow.example.com 1194 udp\n'
        'remote fast.example.com 1194 udp\n<ca>\nMIIB\n</ca>\n';
    final (config, _) = buildChainOvpn(
      raw,
      const OvpnBuffSettings().copyWith(mtu: 9000, connectTimeout: 30),
      rankedRemotes: const [
        OvpnRemote('fast.example.com', 1194, 'udp'),
        OvpnRemote('slow.example.com', 1194, 'udp'),
      ],
    );
    expect(config.indexOf('fast.example.com'),
        lessThan(config.indexOf('slow.example.com')));
    expect(config, contains('tun-mtu 1400')); // 双层封装封顶
    expect(config, contains('explicit-exit-notify 1'));
    expect(config, contains('connect-timeout 30'));
  });

  test('rankProbes warp chain does not demote direct-unreachable', () {
    RemoteProbe p(String host, bool? reachable, [int? ms]) => RemoteProbe(
        remote: OvpnRemote(host, 1194, 'udp'),
        proto: 'udp',
        reachable: reachable,
        latencyMs: ms,
        detail: '');
    final probes = [p('blocked.example.com', false), p('ok.example.com', true, 80),
      p('crypt.example.com', null)];
    final direct = rankProbes(probes);
    expect(direct.map((e) => e.remote.host).toList(),
        ['ok.example.com', 'crypt.example.com', 'blocked.example.com']);
    final warp = rankProbes(probes, chainViaWarp: true);
    // 直连被封的保持原序排在不确定之前，经 WARP 仍有机会
    expect(warp.map((e) => e.remote.host).toList(),
        ['ok.example.com', 'blocked.example.com', 'crypt.example.com']);
  });
  test('expanded excludes .0/.255 and ipv6 ::2 is h3', () {
    final all = warpEndpointCandidatesExpanded();
    expect(all.length, 4098);
    for (final c in all) {
      final host = int.parse(
          (c.ipv6Only ? c.ipv6.split('::').last : c.ipv4.split('.').last));
      expect(host, inInclusiveRange(1, 254), reason: c.key);
    }
    expect(
        all.where((c) => c.ipv6Only && c.ipv6.endsWith('::2')).every((c) => c.h3),
        isTrue);
    expect(
        all.where((c) => c.ipv6Only && !c.ipv6.endsWith('::2')).any((c) => c.h3),
        isFalse);
  });

  test('quic initial >=1200B and response source validation', () {
    final packet = warpQuicInitialPacket(
        [1, 2, 3, 4, 5, 6, 7, 8], [9, 10, 11, 12, 13, 14, 15, 16]);
    expect(packet.length, greaterThanOrEqualTo(1200));
    expect(packet[0] & 0x80, 0x80); // long header
    expect(packet.sublist(1, 5), [0, 0, 0, 1]); // version 1
    expect(packet[5], 8);
    expect(packet.sublist(6, 14), [1, 2, 3, 4, 5, 6, 7, 8]); // DCID
    expect(packet[14], 8);
    expect(packet.sublist(15, 23), [9, 10, 11, 12, 13, 14, 15, 16]); // SCID
    final length = ((packet[24] & 0x3f) << 8) | packet[25];
    expect(26 + length, packet.length);
    bool valid(List<int> data, String src, int port) => warpQuicResponseValid(
        data: data,
        sourceAddress: src,
        sourcePort: port,
        targetAddress: '162.159.199.2',
        targetPort: 443);
    final reply = [0xc0, 0, 0, 0, 1, 8, 1, 2, 3];
    expect(valid(reply, '162.159.199.2', 443), isTrue);
    expect(valid(reply, '::ffff:162.159.199.2', 443), isTrue);
    expect(valid(reply, '162.159.199.3', 443), isFalse); // wrong source
    expect(valid(reply, '162.159.199.2', 8443), isFalse); // wrong port
    expect(valid([0x40, 1, 2, 3, 4, 5, 6], '162.159.199.2', 443),
        isFalse); // short header junk
    expect(valid([0xc0], '162.159.199.2', 443), isFalse); // too short
  });

  test('quick retry only timeout or near threshold', () {
    bool worth(int? ms) =>
        warpQuickRetryWorth(ms, targetMs: 50, promisingMs: 120);
    expect(worth(null), isTrue); // timeout
    expect(worth(45), isFalse); // already fast
    expect(worth(51), isTrue); // just over target
    expect(worth(90), isTrue);
    expect(worth(100), isFalse); // promising, not near either line
    expect(worth(121), isTrue); // just over promising line
    expect(worth(160), isTrue);
    expect(worth(300), isFalse); // clearly slow
  });

  test('probe order cache first and interleaved coverage', () {
    final all = warpEndpointCandidatesExpanded();
    final cached = [all[3000].key, all[10].key];
    final ordered = warpProbeOrder(all, cached.toSet());
    expect(ordered.length, all.length);
    expect(ordered.map((c) => c.key).toSet().length, all.length);
    expect(ordered.take(2).map((c) => c.key).toList(), cached);
    final head = warpProbeOrder(all, const {}).take(96).toList();
    expect(head.map((c) => c.port).toSet(),
        {443, 8443, 4443, 2053, 2083, 2087, 2096}); // all ports early
    expect(head.any((c) => c.ipv6Only), isTrue); // IPv6 not last
    expect(head.any((c) => c.ipv4.startsWith('162.159.199.')), isTrue);
    expect(head.any((c) => c.ipv4.startsWith('162.159.198.')), isTrue);
    final hosts = head
        .map((c) => int.parse(
            (c.ipv6Only ? c.ipv6.split('::').last : c.ipv4.split('.').last)))
        .toList();
    expect(hosts.reduce((a, b) => a > b ? a : b), greaterThan(200));
    expect(hosts.reduce((a, b) => a < b ? a : b), lessThan(10));
    // rest (non-core) also interleaves IPv6 instead of trailing it
    final rest = warpProbeOrder(all, const {})
        .where((c) => !warpIsCoreCandidate(c, const {}))
        .take(96)
        .toList();
    expect(rest.any((c) => c.ipv6Only), isTrue);
    expect(rest.map((c) => c.port).toSet().length, greaterThan(3));
  });

  test('early exit is country aware', () {
    // 8 qualified but all Korean: must not stop a Japan-only hunt.
    expect(
        warpProbeEarlyExit(
            qualifiedCount: 8,
            bestQualifiedMs: 40,
            targetMs: 50,
            sameCountry: '日本',
            qualifiedByCountry: {'韩国': 8},
            bestMsByCountry: {'韩国': 40}),
        isFalse);
    expect(
        warpProbeEarlyExit(
            qualifiedCount: 11,
            bestQualifiedMs: 40,
            targetMs: 50,
            sameCountry: '日本',
            qualifiedByCountry: {'韩国': 8, '日本': 3},
            bestMsByCountry: {'韩国': 40, '日本': 48}),
        isTrue);
    expect(
        warpProbeEarlyExit(
            qualifiedCount: 8,
            bestQualifiedMs: 40,
            targetMs: 50,
            sameCountry: '日本',
            qualifiedByCountry: {'日本': 8},
            bestMsByCountry: {'日本': 40}),
        isTrue);
  });

  test('qualified requires min avg and loss', () {
    WarpEndpointProbe p(List<int> samples, int attempts) => WarpEndpointProbe(
        candidate: const WarpEndpointCandidate('1.0.0.2', '::2', 443, 'x'),
        samplesMs: samples,
        attempts: attempts);
    expect(warpIsQualified(p([40, 42, 45, 44, 41], 5), 50), isTrue);
    expect(warpIsQualified(p([40, 200, 200, 200, 200], 5), 50),
        isFalse); // min ok, avg blown
    expect(warpIsQualified(p([40, 41], 5), 50), isFalse); // loss 60%
    expect(warpIsQualified(p([60, 61, 62, 60, 61], 5), 50),
        isFalse); // min over
    expect(warpIsQualified(p([], 5), 50), isFalse);
    // auto-switch also refuses avg-blown prey
    expect(
        warpShouldAutoSwitchTarget(
            current: p([200, 200], 2),
            bestJapan: p([40, 200, 200], 3),
            targetMs: 50),
        isFalse);
  });

  test('h2 h3 groups by real quic response', () {
    WarpEndpointProbe p(String ip, bool h3, bool? udp) => WarpEndpointProbe(
        candidate: WarpEndpointCandidate(ip, '::1', 443, ip, h3: h3),
        samplesMs: [40],
        attempts: 1,
        udpResponded: udp);
    final g = warpH2H3Groups([
      p('1.0.0.1', true, true), // real H3
      p('1.0.0.2', true, false), // .2 but QUIC dead -> H2
      p('1.0.0.3', true, null), // untested -> H2
      p('1.0.0.4', false, true), // not H3-capable -> H2
    ]);
    expect(g.h3.map((e) => e.candidate.ipv4).toList(), ['1.0.0.1']);
    expect(g.h2.length, 3);
  });

  test('transport advice by selected node and buff prefs', () {
    WarpEndpointProbe p(bool h3, bool? udp) => WarpEndpointProbe(
        candidate: WarpEndpointCandidate('1.0.0.2', '::2', 443, 'x', h3: h3),
        samplesMs: [40],
        attempts: 1,
        udpResponded: udp);
    expect(warpTransportAdvice(p(false, null)), 'http2');
    expect(warpTransportAdvice(p(true, false)), 'http2'); // QUIC dead
    expect(warpTransportAdvice(p(true, true)), 'automatic');
    expect(
        warpTransportAdvice(p(true, true),
            settings: const WarpBuffSettings(preferH3: true)),
        'http3');
    expect(
        warpTransportAdvice(p(true, true),
            settings: const WarpBuffSettings(preferH2: true)),
        'http2');
  });

  test('stable tie break and buff prefs in auto selection', () {
    WarpEndpointProbe p(String ip, int ms,
            {int port = 443, bool h3 = false, bool? udp}) =>
        WarpEndpointProbe(
            candidate:
                WarpEndpointCandidate(ip, '::2', port, ip, h3: h3),
            samplesMs: [ms, ms, ms],
            attempts: 3,
            udpResponded: udp);
    final colo = {
      '1.0.0.9:443': 'NRT',
      '1.0.0.3:443': 'KIX',
      '1.0.0.4:443': 'ICN',
      '1.0.0.5:8443': 'NRT',
    };
    // equal latency: deterministic order regardless of input order
    final a = p('1.0.0.9', 40);
    final b = p('1.0.0.3', 40);
    expect(rankWarpTarget([a, b], colo).first.candidate.key, '1.0.0.3:443');
    expect(rankWarpTarget([b, a], colo).first.candidate.key, '1.0.0.3:443');
    // preferH2: qualified H2 48 beats qualified QUIC H3 40
    final h3 = p('1.0.0.9', 40, h3: true, udp: true);
    final h2 = p('1.0.0.3', 48);
    expect(
        warpAutoRanked([h3, h2], colo,
                const WarpBuffSettings(preferH2: true))
            .first
            .candidate
            .key,
        '1.0.0.3:443');
    expect(
        warpAutoRanked([h3, h2], colo, const WarpBuffSettings())
            .first
            .candidate
            .key,
        '1.0.0.9:443');
    // qualified tier beats prefs: non-qualified H2 55 cannot jump
    // qualified H3 40 even with preferH2
    final slowH2 = p('1.0.0.3', 55);
    expect(
        warpAutoRanked([slowH2, h3], colo,
                const WarpBuffSettings(preferH2: true))
            .first
            .candidate
            .key,
        '1.0.0.9:443');
    // prefer443: 443 48 beats alt-port 40 within qualified
    final alt = p('1.0.0.5', 40, port: 8443);
    expect(
        warpAutoRanked([alt, h2], colo, const WarpBuffSettings())
            .first
            .candidate
            .key,
        '1.0.0.3:443');
    // sameCountry filters auto selection
    final kr = p('1.0.0.4', 30);
    expect(
        warpAutoRanked([kr, h2], colo,
                const WarpBuffSettings(sameCountry: '日本'))
            .map((e) => e.candidate.key)
            .toList(),
        ['1.0.0.3:443']);
  });

  test('cache ttl freshness', () {
    const now = 1000000000000;
    expect(warpCacheFresh(now - 1000, now), isTrue);
    expect(warpCacheFresh(now - warpProbeCacheTtlMs, now), isTrue);
    expect(warpCacheFresh(now - warpProbeCacheTtlMs - 1, now), isFalse);
    expect(warpCacheFresh(null, now), isFalse); // old format, no timestamp
    expect(warpCacheFresh(now + 1000, now), isFalse); // future
  });

  test('watchdog cooldown backoff and backup order', () {
    expect(warpWatchdogCooldownSeconds(0), 0);
    expect(warpWatchdogCooldownSeconds(1), 30);
    expect(warpWatchdogCooldownSeconds(2), 60);
    expect(warpWatchdogCooldownSeconds(3), 120);
    expect(warpWatchdogCooldownSeconds(4), 240);
    expect(warpWatchdogCooldownSeconds(5), 300);
    expect(warpWatchdogCooldownSeconds(99), 300);
    const w = WarpBuffSettings(targetMs: 50);
    expect(
        warpWatchdogDecide(
            expectConnected: true,
            isConnected: false,
            isError: true,
            settings: w,
            inCooldown: true),
        WarpWatchdogAction.none);
    WarpEndpointProbe p(String ip, int ms) => WarpEndpointProbe(
        candidate: WarpEndpointCandidate(ip, '::2', 443, ip),
        samplesMs: ms == 0 ? [] : [ms],
        attempts: 1);
    final ranked = [p('1.0.0.1', 40), p('1.0.0.2', 45), p('1.0.0.3', 0),
        p('1.0.0.4', 50)];
    expect(
        warpFailoverBackups(ranked, '1.0.0.2:443')
            .map((e) => e.candidate.key)
            .toList(),
        ['1.0.0.4:443', '1.0.0.1:443']); // after current, wrap, skip dead
    expect(warpFailoverBackups(ranked, '9.9.9.9:443').length, 3);
  });

  test('unknown proto is not guessed as udp; corrupt settings fall back', () {
    final a = analyzeOvpn('client\nproto foo\nremote a.example.com 1194\n');
    expect(a.globalProto, '');
    expect(a.publishedProtos, isEmpty);
    final b = OvpnBuffSettings.fromJson(<String, Object?>{
      'preset': 'bogus', 'mode': 'bogus', 'tlsVersionMin': '9.9',
      'mtuDisc': 'bogus', 'remapUsr1': 'bogus', 'preferProto': 'sctp',
    });
    expect(b.preset, 'allround');
    expect(b.mode, 'warp');
    expect(b.tlsVersionMin, 'keep');
    expect(b.mtuDisc, 'keep');
    expect(b.remapUsr1, 'keep');
    expect(b.preferProto, 'auto');
    final w = WarpBuffSettings.fromJson(<String, Object?>{
      'preset': 'bogus', 'sameCountry': '美国',
    });
    expect(w.preset, 'allround');
    expect(w.sameCountry, ''); // not a four-country filter: no silent empty list
  });

  test('antiblock dns race does not duplicate or swap resolvers', () {
    final out = buildOptimizedOvpn(
      'client\nremote a.example.com 443 tcp\n',
      ovpnBuffPreset('antiblock', const OvpnBuffSettings())
          .copyWith(dnsRace: true, dnsFast: true),
    );
    expect(out, contains('dhcp-option DNS 223.5.5.5'));
    expect(out, isNot(contains('dhcp-option DNS 1.1.1.1')));
    expect('dhcp-option DNS'.allMatches(out).length, 2);
  });

  test('chain reneg garbage and duplicate fallback are not emitted', () {
    final (config, _) = buildChainOvpn(
      'client\ndev tun\nremote a.example.com 1194 udp\n'
      'cipher AES-256-GCM\nreneg-sec abc\n<ca>\nMIIB\n</ca>\n',
      const OvpnBuffSettings(),
    );
    expect(config, isNot(contains('reneg-sec abc')));
    final external = buildOptimizedOvpn(
      'client\nremote a.example.com 1194 udp\ncipher AES-256-GCM\n'
      'data-ciphers-fallback AES-128-GCM\n',
      const OvpnBuffSettings(),
    );
    expect('data-ciphers-fallback'.allMatches(external).length, 1);
  });

  test('probe guardrails: tunnel results never qualify or auto-switch', () {
    WarpEndpointProbe p({bool viaTunnel = false, bool masque = false}) =>
        WarpEndpointProbe(
          candidate: const WarpEndpointCandidate(
              '162.159.199.2', '2606:4700:104::2', 443, '199.2', h3: true),
          samplesMs: const [30, 32, 31, 33, 30],
          attempts: 5,
          udpResponded: true,
          masqueVerified: masque,
          probedViaTunnel: viaTunnel,
        );
    // Dart TCP+trace probe is unverified by default, badge says so.
    expect(p().masqueVerified, isFalse);
    expect(p().verificationBadge, 'MASQUE未验证');
    expect(p().detail(null), contains('MASQUE未验证'));
    expect(warpIsQualified(p(), 50), isTrue);
    // Same numbers probed through the tunnel: not qualified, no
    // auto-switch, badge carries both warnings. ignoreTunnel is only
    // for scan early-exit timing.
    final tun = p(viaTunnel: true);
    expect(tun.verificationBadge, '隧道内探测·MASQUE未验证');
    expect(warpIsQualified(tun, 50), isFalse);
    expect(warpIsQualified(tun, 50, ignoreTunnel: true), isTrue);
    expect(
        warpShouldAutoSwitchTarget(
            current: null, bestJapan: tun, targetMs: 50),
        isFalse);
    expect(
        warpShouldAutoSwitchTarget(
            current: null, bestJapan: p(), targetMs: 50),
        isTrue);
    // Guard decision: connected or transitional both warn.
    expect(
        warpProbeGuard(tunnelConnected: false, tunnelTransitional: false),
        WarpProbeGuard.clear);
    expect(
        warpProbeGuard(tunnelConnected: true, tunnelTransitional: false),
        WarpProbeGuard.warnTunnel);
    expect(
        warpProbeGuard(tunnelConnected: false, tunnelTransitional: true),
        WarpProbeGuard.warnTunnel);
    expect(warpProbeTunnelWarning, contains('未做 MASQUE 握手验证'));
  });

  test('speed result freshness shares probe ttl', () {
    const now = 1000000000000;
    WarpSpeedResult at(int atMs) => WarpSpeedResult(
        endpointKey: 'k', downMbps: 1, upMbps: 1, atMs: atMs);
    expect(warpSpeedFresh(at(now - 1000), now), isTrue);
    expect(warpSpeedFresh(at(now - warpProbeCacheTtlMs - 1), now), isFalse);
    expect(warpSpeedFresh(at(0), now), isFalse);
  });
}
