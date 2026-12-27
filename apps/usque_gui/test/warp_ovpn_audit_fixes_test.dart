import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/models/openvpn_buff.dart';
import 'package:usque/models/warp_endpoint_auto.dart';
import 'package:usque/services/vpngate_probe.dart';

WarpEndpointProbe probe(String ipv4, String ipv6, List<int> samples,
        {bool h3 = false, bool? udp, bool ipv6Only = false, int port = 443}) =>
    WarpEndpointProbe(
      candidate: WarpEndpointCandidate(ipv4, ipv6, port, ipv4,
          h3: h3, ipv6Only: ipv6Only),
      samplesMs: samples,
      attempts: samples.length,
      udpResponded: udp,
    );

void main() {
  group('1) .1 candidates excluded from H2 auto/manual unless quicOk', () {
    final dotOneDead = probe(
        '162.159.199.1', '2606:4700:104::1', [30, 30, 30],
        h3: true, udp: false);
    final dotOneQuic = probe(
        '162.159.198.1', '2606:4700:103::1', [35, 35, 35],
        h3: true, udp: true);
    final normal = probe('162.159.199.3', '2606:4700:104::3', [45, 45, 45]);
    final colo = {
      dotOneDead.candidate.key: 'NRT',
      dotOneQuic.candidate.key: 'KIX',
      normal.candidate.key: 'NRT',
    };
    test('auto/manual/qualified/target lists drop dead .1, keep QUIC .1', () {
      final auto = warpAutoRanked(
          [dotOneDead, dotOneQuic, normal], colo, const WarpBuffSettings());
      expect(auto.map((p) => p.candidate.key),
          isNot(contains(dotOneDead.candidate.key)));
      expect(auto.map((p) => p.candidate.key),
          contains(dotOneQuic.candidate.key));
      final groups = warpH2H3Groups([dotOneDead, dotOneQuic, normal]);
      expect(groups.h3.map((p) => p.candidate.key),
          [dotOneQuic.candidate.key]);
      expect(groups.h2.map((p) => p.candidate.key), [normal.candidate.key]);
      expect(warpQualified([dotOneDead], colo), isEmpty);
      expect(warpIsQualified(dotOneDead, 50), isFalse);
    });
    test('preferH2 auto selection also drops QUIC .1; advice forces http3',
        () {
      final auto = warpAutoRanked([dotOneQuic, normal], colo,
          const WarpBuffSettings(preferH2: true));
      expect(auto.map((p) => p.candidate.key), [normal.candidate.key]);
      expect(warpTransportAdvice(dotOneQuic), 'http3');
      expect(
          warpTransportAdvice(dotOneQuic,
              settings: const WarpBuffSettings(preferH2: true)),
          'http3');
    });
  });

  group('3) trace parse strict', () {
    const good = 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n'
        'fl=1\nh=www.cloudflare.com\nip=162.159.199.3\ncolo=NRT\nloc=JP\n';
    test('accepts only HTTP200 + exact h line + anchored colo line', () {
      expect(parseWarpTraceColo(good), 'NRT');
      expect(parseWarpTraceColo(good.replaceFirst('200 OK', '403 Forbidden')),
          isNull);
      expect(
          parseWarpTraceColo(
              good.replaceFirst('h=www.cloudflare.com', 'h=evil.example')),
          isNull);
      // colo as substring / header injection / unanchored must not count
      expect(parseWarpTraceColo(good.replaceFirst('colo=NRT', 'xcolo=NRT')),
          isNull);
      expect(
          parseWarpTraceColo(
              'HTTP/1.1 200 OK\r\nX-Inject: colo=NRT\r\n\r\n'
              'h=www.cloudflare.com\nloc=JP\n'),
          isNull);
      // truncated colo line (no terminating newline) is not trusted
      expect(
          parseWarpTraceColo(
              good.substring(0, good.indexOf('colo=NRT') + 8)),
          isNull);
      // conflicting colo lines are ambiguous
      expect(parseWarpTraceColo('${good}colo=LAX\n'), isNull);
    });
  });

  group('4) IPv6 candidate identity / speedtest key', () {
    test('profile key distinguishes IPv6-only from .2 fallback', () {
      expect(
          warpEndpointKeyForProfile(
              ipv4: '162.159.199.2', ipv6: '2606:4700:104::10', port: 443),
          '[2606:4700:104::10]:443');
      expect(
          warpEndpointKeyForProfile(
              ipv4: '162.159.199.2', ipv6: '2606:4700:104::2', port: 443),
          '162.159.199.2:443');
      expect(
          warpEndpointKeyForProfile(
              ipv4: '162.159.199.10', ipv6: '2606:4700:104::10', port: 8443),
          '162.159.199.10:8443');
      expect(
          warpProbeHostForProfile(
              ipv4: '162.159.199.2', ipv6: '2606:4700:104::10'),
          '2606:4700:104::10');
    });
  });

  group('5) qualified stricter / median score', () {
    test('inconsistent node neither qualifies nor outranks consistent', () {
      final inconsistent =
          probe('162.159.199.3', '2606:4700:104::3', [30, 70, 70, 70, 70]);
      final consistent =
          probe('162.159.199.4', '2606:4700:104::4', [50, 50, 50, 50, 50]);
      expect(warpIsQualified(inconsistent, 50), isFalse);
      expect(warpIsQualified(consistent, 50), isTrue);
      expect(warpLatencyScore(inconsistent),
          greaterThan(warpLatencyScore(consistent)));
      final colo = {
        inconsistent.candidate.key: 'NRT',
        consistent.candidate.key: 'NRT',
      };
      expect(
          warpAutoRanked([inconsistent, consistent], colo,
                  const WarpBuffSettings())
              .first
              .candidate
              .key,
          consistent.candidate.key);
      // avg cap is target+20%: avg 61 with min 45 no longer qualifies
      final borderline =
          probe('162.159.199.5', '2606:4700:104::5', [45, 65, 65, 65, 65]);
      expect(warpIsQualified(borderline, 50), isFalse);
    });
  });

  group('7) <connection> dual published TCP/UDP', () {
    const raw = 'client\ndev tun\n'
        '<connection>\nremote a.example.com 443\nproto tcp\n</connection>\n'
        '<connection>\nproto udp\nremote b.example.com 1194\n</connection>\n'
        '<ca>\nMIIB\n</ca>\n';
    test('analyze sees both families, no global overwrite', () {
      final a = analyzeOvpn(raw);
      expect(a.publishedProtos, {'tcp', 'udp'});
      expect(a.isDualProto, isTrue);
      expect(a.globalProto, '');
      expect(a.remotes.map((r) => r.proto), ['tcp', 'udp']);
    });
    test('buildOptimized flattens and preferProto reorders units', () {
      final out = buildOptimizedOvpn(
          raw, const OvpnBuffSettings().copyWith(preferProto: 'udp'));
      expect(out, contains('remote b.example.com 1194 udp'));
      expect(out, contains('remote a.example.com 443 tcp'));
      expect(out.indexOf('b.example.com'),
          lessThan(out.indexOf('a.example.com')));
      expect(out, isNot(contains('<connection>')));
    });
    test('buildChain picks one published family only', () {
      final (config, dropped) = buildChainOvpn(
          raw, const OvpnBuffSettings().copyWith(preferProto: 'tcp'));
      expect(config, contains('remote a.example.com 443'));
      expect(config, contains('proto tcp-client'));
      expect(config, isNot(contains('b.example.com')));
      expect(dropped.join(), contains('双公开'));
    });
    test('connection block with own directives kept as unit / reported', () {
      const withProxy = 'client\ndev tun\n'
          '<connection>\nremote a.example.com 443 tcp\n'
          'http-proxy proxy.example.com 8080\n</connection>\n'
          'remote b.example.com 1194 udp\n<ca>\nMIIB\n</ca>\n';
      final out = buildOptimizedOvpn(withProxy, const OvpnBuffSettings());
      expect(out, contains('<connection>'));
      expect(out, contains('http-proxy proxy.example.com 8080'));
      final (_, dropped) =
          buildChainOvpn(withProxy, const OvpnBuffSettings());
      expect(dropped.join(), contains('http-proxy'));
    });
  });

  group('8) unpublished proto stays unknown, strict tokens', () {
    test('unknown is not udp anywhere', () {
      final a = analyzeOvpn('client\nremote a.example.com 1194\n');
      expect(a.isUdp, isFalse);
      expect(a.isTcp, isFalse);
      expect(a.hasUnknownProto, isTrue);
      expect(effectiveProto(a.remotes.single, a), '');
      final out = buildOptimizedOvpn(
          'client\nremote a.example.com 1194\n', const OvpnBuffSettings());
      expect(out, isNot(contains('explicit-exit-notify')));
      expect(out, isNot(contains('mute-replay-warnings')));
      expect(out, contains('tun-mtu'));
      final (config, dropped) = buildChainOvpn(
          'client\ndev tun\nremote a.example.com 1194\n<ca>\nMIIB\n</ca>\n',
          const OvpnBuffSettings());
      expect(config, isNot(contains('\nproto ')));
      expect(config, isNot(contains('explicit-exit-notify')));
      expect(dropped.join(), contains('未写明协议'));
    });
    test('prefix-similar tokens are not published protocols', () {
      final a = analyzeOvpn('client\nproto tcpfoo\n'
          'remote a.example.com 1194 udpx\n'
          'remote b.example.com 443 tcp-client\n'
          'remote c.example.com 1194 udp6\n');
      expect(a.globalProto, '');
      // invalid remote line dropped, strict variants accepted
      expect(a.remotes.map((r) => '${r.host}:${r.proto}'),
          ['b.example.com:tcp', 'c.example.com:udp']);
      expect(ovpnProtoFamily('tcpfoo'), '');
      expect(ovpnProtoFamily('udp'), 'udp');
    });
  });

  group('9) chain/optimized config gaps', () {
    test('tun-mtu emitted for TCP too', () {
      final out = buildOptimizedOvpn('client\nremote a.example.com 443 tcp\n',
          const OvpnBuffSettings());
      expect(out, contains('tun-mtu 1400'));
      expect(out, contains('mssfix 1360'));
    });
    test('reneg-sec 0 respected', () {
      const raw = 'client\ndev tun\nremote a.example.com 1194 udp\n'
          'reneg-sec 0\n<ca>\nMIIB\n</ca>\n';
      final (config, _) = buildChainOvpn(raw, const OvpnBuffSettings());
      expect(config, contains('reneg-sec 0'));
      final out = buildOptimizedOvpn(
          raw, const OvpnBuffSettings().copyWith(reneg: -1));
      expect(out, contains('reneg-sec 0'));
    });
    test('tls-version-min/max conflict resolved, orig pair kept', () {
      const raw = 'client\ndev tun\nremote a.example.com 1194 udp\n'
          'tls-version-min 1.2\ntls-version-max 1.2\n<ca>\nMIIB\n</ca>\n';
      final (config, dropped) = buildChainOvpn(
          raw, const OvpnBuffSettings().copyWith(tlsVersionMin: '1.3'));
      expect(config, contains('tls-version-min 1.3'));
      expect(config, isNot(contains('tls-version-max')));
      expect(dropped.join(), contains('tls-version-max'));
      final out = buildOptimizedOvpn(raw, const OvpnBuffSettings());
      expect(out, contains('tls-version-min 1.2'));
      expect(out, contains('tls-version-max 1.2'));
      final out2 = buildOptimizedOvpn(
          raw, const OvpnBuffSettings().copyWith(tlsVersionMin: '1.3'));
      expect(out2, contains('tls-version-min 1.3'));
      expect(out2, isNot(contains('\ntls-version-max')));
    });
    test('cipher + data-ciphers never duplicated', () {
      const raw = 'client\ndev tun\nremote a.example.com 1194 udp\n'
          'cipher AES-256-GCM\n'
          'data-ciphers AES-256-GCM:AES-128-GCM\n<ca>\nMIIB\n</ca>\n';
      for (final settings in [
        const OvpnBuffSettings(),
        const OvpnBuffSettings().copyWith(cipherPref: 'keep'),
      ]) {
        final out = buildOptimizedOvpn(raw, settings);
        expect('data-ciphers '.allMatches(out).length, 1);
        expect('\ncipher '.allMatches(out).length, 0);
        expect('data-ciphers-fallback'.allMatches(out).length, 1);
        final (config, _) = buildChainOvpn(raw, settings);
        expect('data-ciphers '.allMatches(config).length, 1);
        expect('\ncipher '.allMatches(config).length, 0);
        expect('data-ciphers-fallback'.allMatches(config).length, 1);
      }
    });
  });

  group('10) antiblock forces H2 at model level', () {
    test('china advice overrides QUIC automatic', () {
      final quic = probe('162.159.199.2', '2606:4700:104::2', [40],
          h3: true, udp: true);
      expect(warpTransportAdvice(quic), 'automatic');
      expect(warpTransportAdvice(quic, china: true), 'http2');
    });
  });

  group('11) VPN Gate final ranking only among measured', () {
    VpnGateServer node(String id, {int? ping, String ip = '203.0.113.1'}) =>
        VpnGateServer(
          id: id,
          ip: ip,
          hostname: 'h-$id.example.jp',
          configSha256: 'hash-$id',
          countryCode: 'JP',
          protocol: 'tcp',
          pingMs: ping,
        );
    test('unmeasured reported ping cannot win final ranking', () {
      final measured = node('measured', ping: 20, ip: '203.0.113.1');
      final unmeasured = node('unmeasured', ping: 5, ip: '203.0.113.2');
      final chain = vpnGateFailoverChain([measured, unmeasured],
          l4: false, measuredRttMs: {'measured': 180});
      expect(chain.map((s) => s.id), ['measured']);
      // no measured map: pre-rank still sees everyone
      final pre = vpnGateFailoverChain([measured, unmeasured], l4: false);
      expect(pre.length, 2);
    });
    test('dedupe keeper decided by composite measured rank', () {
      // same ip+protocol: reported ping favours a, measured favours b
      final a = node('a', ping: 10);
      final b = node('b', ping: 90);
      final out = dedupeVpnGate([a, b],
          l4: false, measuredRttMs: {'a': 200, 'b': 40});
      expect(out.map((s) => s.id), ['b']);
      // measured duplicate is never discarded for an unmeasured one
      final out2 =
          dedupeVpnGate([a, b], l4: false, measuredRttMs: {'b': 40});
      expect(out2.map((s) => s.id), ['b']);
    });
  });

  group('12) RST probe bias guards', () {
    test('implausibly instant / non-RST / near-timeout are unmeasured', () {
      expect(
          VpnGateHostProbe.rstRttMs(
              errorCode: 111, elapsedMs: 1, timeoutMs: 1500),
          isNull);
      expect(
          VpnGateHostProbe.rstRttMs(
              errorCode: 111, elapsedMs: 42, timeoutMs: 1500),
          42);
      expect(
          VpnGateHostProbe.rstRttMs(
              errorCode: 101, elapsedMs: 42, timeoutMs: 1500),
          isNull);
      expect(
          VpnGateHostProbe.rstRttMs(
              errorCode: 104, elapsedMs: 1450, timeoutMs: 1500),
          isNull);
    });
    test('RST needs confirmation, reported conservatively', () {
      expect(VpnGateHostProbe.confirmedRttMs([5, null]), isNull);
      expect(VpnGateHostProbe.confirmedRttMs([5, 80]), 80);
      expect(VpnGateHostProbe.confirmedRttMs([null, null]), isNull);
    });
  });
}
