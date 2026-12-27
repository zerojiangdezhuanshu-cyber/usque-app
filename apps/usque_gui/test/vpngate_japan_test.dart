import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';

VpnGateServer node(
  String id, {
  String hostname = 'public-vpn-1.example.jp',
  String? country = 'JP',
  String? protocol = 'tcp',
  int? ping = 50,
  int? speed = 10000000,
  int? score = 100,
  VpnGateProbeStatus status = VpnGateProbeStatus.unknown,
  bool withPool = true,
  String? unsupported,
  String ip = '203.0.113.1',
}) => VpnGateServer(
  id: id,
  ip: ip,
  hostname: hostname,
  configSha256: 'hash-$id',
  countryCode: country,
  protocol: protocol,
  pingMs: ping,
  speedBps: speed,
  score: score,
  unsupportedReason: unsupported,
  pool: withPool ? VpnGatePoolMetadata(vpnStatus: status) : null,
);

void main() {
  group('residential heuristic is honest', () {
    test('ISP hostname keywords suggest, never prove, residential', () {
      for (final (hostname, keyword) in [
        ('x.ntt-east.ne.jp', 'ntt'),
        ('host.kddi.ne.jp', 'kddi'),
        ('softbank123.example.jp', 'softbank'),
        ('a.nuro.jp', 'nuro'),
        ('ocn123.example.jp', 'ocn'),
        ('biglobe.ne.jp', 'biglobe'),
        ('plala.or.jp', 'plala'),
        ('so-net.ne.jp', 'so-net'),
        ('pikara.ne.jp', 'pikara'),
        ('eo光.example.jp', 'eo'),
        ('eonet.ne.jp', 'eo'),
        ('commufa.jp', 'commufa'),
        ('jcom.co.jp', 'jcom'),
        ('auone-net.jp', 'au'),
        ('docomo.ne.jp', 'docomo'),
      ]) {
        final server = node('a', hostname: hostname);
        expect(vpnGateResidentialHint(server), keyword, reason: hostname);
        expect(
          vpnGateResidentialLabel(server),
          '疑似住宅（主机名含 $keyword，未证实）',
        );
      }
    });

    test('short keywords need a token, unknown hosts stay unverified', () {
      for (final hostname in [
        'auth.example.jp',
        'australia.example',
        'public-vpn-171.opengw.net',
        'vpn123.example.jp',
        '',
      ]) {
        final server = node('a', hostname: hostname);
        expect(vpnGateResidentialHint(server), isNull, reason: hostname);
        expect(vpnGateResidentialLabel(server), '住宅未验证');
      }
    });
  });

  group('grouping by probe status and protocol', () {
    test('groups in order, preserving engine order inside a group', () {
      final servers = [
        node('failed-tcp', status: VpnGateProbeStatus.failed),
        node('unknown-udp', protocol: 'udp'),
        node('verified-udp', protocol: 'udp', status: VpnGateProbeStatus.verified),
        node('verified-tcp-2', status: VpnGateProbeStatus.verified),
        node('no-pool', withPool: false),
        node('verified-tcp-1', status: VpnGateProbeStatus.verified),
        node(
          'verified-no-protocol',
          protocol: null,
          status: VpnGateProbeStatus.verified,
        ),
      ];
      final groups = groupVpnGateServers(servers);
      expect(groups.map((g) => g.group.label), [
        '已验证TCP',
        '已验证UDP',
        '已验证（协议未报告）',
        '未验证',
        '失败',
      ]);
      expect(groups.first.servers.map((s) => s.id), [
        'verified-tcp-2',
        'verified-tcp-1',
      ]);
      expect(
        groups.expand((g) => g.servers).length,
        servers.length,
        reason: 'grouping drops nothing',
      );
    });

    test('verified TCP page filter needs both facts', () {
      expect(
        vpnGateIsVerifiedTcp(node('a', status: VpnGateProbeStatus.verified)),
        isTrue,
      );
      expect(
        vpnGateIsVerifiedTcp(
          node('a', protocol: 'udp', status: VpnGateProbeStatus.verified),
        ),
        isFalse,
      );
      expect(vpnGateIsVerifiedTcp(node('a')), isFalse);
      expect(vpnGateIsVerifiedTcp(node('a', withPool: false)), isFalse);
    });
  });

  group('japan ranking', () {
    test('verified beats unverified even at higher ping', () {
      final best = pickBestVpnGateJapan([
        node('fast-unknown', ping: 5),
        node('slow-verified', ping: 200, status: VpnGateProbeStatus.verified),
      ], l4: false);
      expect(best?.id, 'slow-verified');
    });

    test('lowest ping wins, speed breaks ties', () {
      expect(
        pickBestVpnGateJapan([
          node('a', ping: 60, speed: 90000000),
          node('b', ping: 40, speed: 1000000),
        ], l4: false)?.id,
        'b',
      );
      expect(
        pickBestVpnGateJapan([
          node('a', ping: 40, speed: 1000000),
          node('b', ping: 40, speed: 90000000),
        ], l4: false)?.id,
        'b',
      );
    });

    test('residential hint is a small bonus, not a trump card', () {
      // Within the 10 ms bonus the likely-residential node wins.
      expect(
        pickBestVpnGateJapan([
          node('plain', ping: 50),
          node('home', hostname: 'x.ntt.ne.jp', ping: 58),
        ], l4: false)?.id,
        'home',
      );
      // A clearly faster node still wins.
      expect(
        pickBestVpnGateJapan([
          node('plain', ping: 30),
          node('home', hostname: 'x.ntt.ne.jp', ping: 58),
        ], l4: false)?.id,
        'plain',
      );
    });

    test('L4 prefers TCP and never picks UDP', () {
      final servers = [
        node('udp-fast', protocol: 'udp', ping: 5),
        node('tcp-slow', ping: 90),
      ];
      expect(pickBestVpnGateJapan(servers, l4: true)?.id, 'tcp-slow');
      expect(pickBestVpnGateJapan(servers, l4: false)?.id, 'udp-fast');
      expect(
        pickBestVpnGateJapan([servers.first], l4: true),
        isNull,
        reason: 'honest none instead of an unusable UDP node',
      );
    });

    test('failed, foreign and unsupported nodes are never substituted', () {
      expect(
        pickBestVpnGateJapan([
          node('failed', status: VpnGateProbeStatus.failed),
          node('kr', country: 'KR'),
          node('no-country', country: null),
          node('unsupported', unsupported: 'cipher'),
        ], l4: false),
        isNull,
      );
      expect(pickBestVpnGateJapan(const [], l4: false), isNull);
    });

    test('missing ping falls back to pool https time, then speed', () {
      final withHttps = VpnGateServer(
        id: 'https',
        ip: '203.0.113.2',
        hostname: 'public-vpn-2.example.jp',
        configSha256: 'hash-https',
        countryCode: 'JP',
        protocol: 'tcp',
        pool: const VpnGatePoolMetadata(
          vpnStatus: VpnGateProbeStatus.verified,
          httpsMs: 300,
        ),
      );
      final noPing = node(
        'no-ping',
        ping: null,
        status: VpnGateProbeStatus.verified,
      );
      expect(
        pickBestVpnGateJapan([noPing, withHttps], l4: false)?.id,
        'https',
      );
    });
  });

  test('presets define the japan-first chips', () {
    expect(VpnGateJapanPreset.values.map((p) => p.label), [
      '🇯🇵日本最优',
      '日本TCP已验证',
      '🇰🇷韩国最优',
      '🇹🇼台湾最优',
      '🇭🇰香港最优',
      '全部',
    ]);
    final best = VpnGateJapanPreset.japanBest;
    expect(best.country, 'JP');
    expect(best.sort, VpnGateSort.latency);
    expect(
      best.matches(
        favoritesOnly: false,
        country: 'JP',
        sort: VpnGateSort.latency,
        tcpVerifiedOnly: false,
      ),
      isTrue,
    );
    expect(
      best.matches(
        favoritesOnly: true,
        country: 'JP',
        sort: VpnGateSort.latency,
        tcpVerifiedOnly: false,
      ),
      isFalse,
    );
    expect(VpnGateJapanPreset.japanTcpVerified.tcpVerifiedOnly, isTrue);
    expect(VpnGateJapanPreset.all.country, 'ALL');
  });

  group('v2.0.2 four-country optimize', () {
    test('dedupe same ip+protocol keeps better, keeps other protocol', () {
      final a = node('a', ping: 80);
      final b = node('b', ping: 30);
      final c = node('c', ping: 40, protocol: 'udp');
      final out = dedupeVpnGate([a, b, c], l4: false);
      expect(out.map((s) => s.id), containsAll(['b', 'c']));
      expect(out.length, 2);
    });
    test('failover chain four countries only, measured RTT wins', () {
      final jp = node('jp', ping: 20);
      final kr = node('kr', country: 'KR', ping: 90, ip: '203.0.113.2');
      final us = node('us', country: 'US', ping: 5, ip: '203.0.113.3');
      final chain = vpnGateFailoverChain([jp, kr, us],
          l4: false, measuredRttMs: {'jp': 180, 'kr': 45});
      expect(chain.map((s) => s.id), ['kr', 'jp']);
    });
    test('stability shrinks small samples', () {
      VpnGateServer withHistory(int att, int ok) => VpnGateServer(
            id: 'x$att-$ok', ip: '203.0.113.9', hostname: 'h',
            configSha256: 'h', countryCode: 'JP', protocol: 'tcp',
            pool: VpnGatePoolMetadata(
                scheduled: VpnGateProbeResult(attempts: att, successes: ok)),
          );
      expect(vpnGateStability(withHistory(20, 19)),
          greaterThan(vpnGateStability(withHistory(1, 1))));
    });
    test('country groups four first latency ranked', () {
      final groups = groupVpnGateByCountry([
        node('us', country: 'US'),
        node('hk', country: 'HK', ping: 60, ip: '203.0.113.4'),
        node('jp2', ping: 70),
        node('jp1', ping: 25),
      ]);
      expect(groups.map((g) => g.code), ['JP', 'HK', 'US']);
      expect(groups.first.servers.first.id, 'jp1');
      expect(groups.first.bestPingMs, 25);
    });
  });

  test('composite ranking is transitive (no stability cycles)', () {
    VpnGateServer withStab(String id, int att, int ok) => VpnGateServer(
          id: id, ip: '203.0.113.$id', hostname: 'h$id',
          configSha256: 'h$id', countryCode: 'JP', protocol: 'tcp',
          pool: VpnGatePoolMetadata(
              scheduled: VpnGateProbeResult(attempts: att, successes: ok)),
        );
    // Latencies 0/14/28 with rising stability cycled under the old
    // "within 15 ms stability wins" branch (b<a, c<b, a<c).
    final a = withStab('1', 20, 0);
    final b = withStab('2', 20, 18);
    final c = withStab('3', 20, 20);
    final rtt = {'1': 0, '2': 14, '3': 28};
    int cmp(VpnGateServer x, VpnGateServer y) =>
        compareVpnGateComposite(x, y, l4: false, measuredRttMs: rtt);
    final sorted = [c, a, b]..sort(cmp);
    for (var i = 0; i < sorted.length; i++) {
      for (var j = i + 1; j < sorted.length; j++) {
        expect(cmp(sorted[i], sorted[j]), lessThanOrEqualTo(0));
        expect(cmp(sorted[j], sorted[i]), greaterThanOrEqualTo(0));
      }
    }
    // Corrupt pool counts cannot push stability above 1.
    expect(vpnGateStability(withStab('9', 2, 99)), lessThanOrEqualTo(1));
  });
}
