import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/auto_try_sequence.dart';
import 'package:usque/models/openvpn_buff.dart';
import 'package:usque/models/warp_endpoint_auto.dart';

WarpEndpointProbe warpProbe(String ip, int ms,
        {bool h3 = false, bool? udp}) =>
    WarpEndpointProbe(
      candidate: WarpEndpointCandidate(ip, '::1', 443, ip, h3: h3),
      samplesMs: <int>[ms, ms, ms],
      attempts: 3,
      udpResponded: udp,
    );

void main() {
  group('WARP planner', () {
    test('only JP/KR/TW/HK trace colo, qualified tier first, honest fallback',
        () {
      final ranked = <WarpEndpointProbe>[
        warpProbe('162.159.199.10', 30), // LAX: fastest but not target
        warpProbe('162.159.199.11', 80), // NRT unqualified
        warpProbe('162.159.199.12', 40), // ICN qualified
        warpProbe('162.159.199.13', 45), // no colo: unconfirmed
      ];
      final colo = <String, String>{
        '162.159.199.10:443': 'LAX',
        '162.159.199.11:443': 'NRT',
        '162.159.199.12:443': 'ICN',
      };
      final plan = planWarpAutoTry(
        ranked: ranked,
        coloByKey: colo,
        settings: const WarpBuffSettings(targetMs: 50),
        currentPreset: 'allround',
      );
      expect(plan, isNotEmpty);
      expect(plan.every((m) => warpIsTargetColo(m.colo)), isTrue);
      expect(plan.any((m) => m.endpointKey.contains('.10')), isFalse);
      expect(plan.any((m) => m.endpointKey.contains('.13')), isFalse);
      // Qualified ICN first even though unqualified NRT ranked earlier.
      expect(plan.first.endpointKey, '162.159.199.12:443');
      expect(plan.first.qualified, isTrue);
      final fallback =
          plan.firstWhere((m) => m.endpointKey == '162.159.199.11:443');
      expect(fallback.qualified, isFalse);
      expect(fallback.label, contains('未达标'));
    });

    test('http3 only when QUIC measured, presets only the five', () {
      final ranked = <WarpEndpointProbe>[
        warpProbe('162.159.199.20', 40, h3: true, udp: false),
        warpProbe('162.159.199.21', 42, h3: true, udp: true),
      ];
      final colo = <String, String>{
        '162.159.199.20:443': 'NRT',
        '162.159.199.21:443': 'TPE',
      };
      final plan = planWarpAutoTry(
        ranked: ranked,
        coloByKey: colo,
        settings: const WarpBuffSettings(preset: 'speed', preferH3: true),
        currentPreset: 'speed',
      );
      expect(
        plan.where((m) => m.endpointKey.contains('.20')),
        everyElement(predicate<AutoTryMethod>((m) => m.transport != 'http3')),
      );
      expect(
        plan.map((m) => m.presetId).toSet(),
        everyElement(isIn(autoTryPresetIds)),
      );
      expect(plan.length, lessThanOrEqualTo(8));
      // Deduped ids.
      expect(plan.map((m) => m.id).toSet().length, plan.length);
    });

    test('remembered winner goes first', () {
      final ranked = <WarpEndpointProbe>[
        warpProbe('162.159.199.30', 35),
        warpProbe('162.159.199.31', 40),
      ];
      final colo = <String, String>{
        '162.159.199.30:443': 'NRT',
        '162.159.199.31:443': 'HKG',
      };
      final base = planWarpAutoTry(
        ranked: ranked,
        coloByKey: colo,
        settings: const WarpBuffSettings(),
        currentPreset: 'allround',
      );
      final winnerId = base[1].id;
      final plan = planWarpAutoTry(
        ranked: ranked,
        coloByKey: colo,
        settings: const WarpBuffSettings(),
        currentPreset: 'allround',
        winnerId: winnerId,
      );
      expect(plan.first.id, winnerId);
    });
  });

  group('OpenVPN planner', () {
    test('dual published: both families, never guesses unpublished', () {
      final analysis = analyzeOvpn('''
client
remote vpn.example.com 1194 udp
remote vpn.example.com 443 tcp
''');
      final plan = planOpenVpnAutoTry(
        analysis: analysis,
        probes: const <RemoteProbe>[],
        currentPreset: 'antiblock',
        mode: 'warp',
      );
      expect(plan.map((m) => m.remoteProto).toSet(), <String>{'tcp', 'udp'});
      // Antiblock: published TCP first.
      expect(plan.first.remoteProto, 'tcp');
      expect(plan.every((m) => m.remotePort == 443 || m.remotePort == 1194),
          isTrue);
    });

    test('udp-only config never invents tcp', () {
      final analysis = analyzeOvpn('''
client
proto udp
remote vpn.example.com 1194
''');
      final plan = planOpenVpnAutoTry(
        analysis: analysis,
        probes: const <RemoteProbe>[],
        currentPreset: 'allround',
        mode: 'direct',
      );
      expect(plan, isNotEmpty);
      expect(plan.every((m) => m.remoteProto == 'udp'), isTrue);
      expect(plan.every((m) => m.transport.isEmpty), isTrue);
    });

    test('unknown proto stays unknown', () {
      final analysis = analyzeOvpn('''
client
remote vpn.example.com 1194
''');
      final plan = planOpenVpnAutoTry(
        analysis: analysis,
        probes: const <RemoteProbe>[],
        currentPreset: 'custom',
        mode: 'direct',
      );
      expect(plan.every((m) => m.remoteProto.isEmpty), isTrue);
      expect(plan.first.label, contains('协议未写明'));
      // custom preset normalized into the five.
      expect(plan.map((m) => m.presetId).toSet(),
          everyElement(isIn(autoTryPresetIds)));
    });

    test('reachable probe ranks before unreachable in family', () {
      final analysis = analyzeOvpn('''
client
remote dead.example.com 1194 udp
remote alive.example.com 1194 udp
''');
      final probes = <RemoteProbe>[
        const RemoteProbe(
          remote: OvpnRemote('dead.example.com', 1194, 'udp'),
          proto: 'udp',
          reachable: false,
          detail: 'x',
        ),
        const RemoteProbe(
          remote: OvpnRemote('alive.example.com', 1194, 'udp'),
          proto: 'udp',
          reachable: true,
          latencyMs: 60,
          detail: 'x',
        ),
      ];
      final plan = planOpenVpnAutoTry(
        analysis: analysis,
        probes: probes,
        currentPreset: 'allround',
        mode: 'warp',
      );
      expect(plan.first.remoteHost, 'alive.example.com');
      expect(plan.first.latencyMs, 60);
    });
  });

  group('winner memory', () {
    const method = AutoTryMethod(
      kind: AutoTryKind.warpStandalone,
      presetId: 'allround',
      transport: 'http2',
      endpointKey: '162.159.199.40:443',
      colo: 'NRT',
      qualified: true,
      latencyMs: 38,
    );

    test('keyed by network fingerprint + server, survives encode/decode', () {
      final store = AutoTryWinnerStore();
      final key = AutoTryWinnerStore.keyFor(
        networkFingerprint: autoTryNetworkFingerprint(
            <String>['wlan0', '192.168.1.20']),
        serverHost: 'VPN.Example.com',
      );
      store.recordSuccess(key, method, latencyMs: 36, nowMs: 1000);
      store.recordThroughput(key, method.id, 123.4);
      final restored = AutoTryWinnerStore.decode(store.encode());
      final winner = restored.winnerFor(key);
      expect(winner, isNotNull);
      expect(winner!.method.id, method.id);
      expect(winner.latencyMs, 36);
      expect(winner.throughputMbps, 123.4);
      expect(winner.line, contains('已选最快可用'));
      expect(winner.line, contains('123.4 Mbps'));
      // Different network: no winner (no cross-network pollution).
      final otherKey = AutoTryWinnerStore.keyFor(
        networkFingerprint:
            autoTryNetworkFingerprint(<String>['rmnet0', '10.0.0.2']),
        serverHost: 'vpn.example.com',
      );
      expect(restored.winnerFor(otherKey), isNull);
    });

    test('fingerprint is order-stable and hides raw addresses', () {
      final a = autoTryNetworkFingerprint(<String>['b', 'a']);
      final b = autoTryNetworkFingerprint(<String>['a', 'b']);
      expect(a, b);
      expect(a, isNot(contains('192.168')));
      expect(autoTryNetworkFingerprint(const <String>[]), 'unknown-network');
    });

    test('two failures evict the remembered winner', () {
      final store = AutoTryWinnerStore();
      store.recordSuccess('k', method, nowMs: 1);
      store.recordFailure('k', method.id);
      expect(store.winnerFor('k'), isNotNull);
      store.recordFailure('k', method.id);
      expect(store.winnerFor('k'), isNull);
    });

    test('corrupt persisted data decodes empty, invalid methods dropped', () {
      expect(AutoTryWinnerStore.decode('not json').entries, isEmpty);
      expect(AutoTryWinnerStore.decode(null).entries, isEmpty);
      expect(
        AutoTryMethod.fromJson(<String, Object?>{
          'kind': 'warpStandalone',
          'preset': 'allround',
          'transport': 'http2',
          'endpointKey': '1.2.3.4:443',
          'colo': 'LAX', // non-target colo must not resurrect
        }),
        isNull,
      );
    });
  });

  group('hedged probe', () {
    AutoTryMethod m(String key) => AutoTryMethod(
          kind: AutoTryKind.warpStandalone,
          presetId: 'allround',
          transport: 'http2',
          endpointKey: key,
          colo: 'NRT',
        );

    test('stagger 250-800ms, first success wins, losers cancelled', () async {
      expect(autoTryHedgeDelay(0), Duration.zero);
      expect(autoTryHedgeDelay(1).inMilliseconds, 250);
      expect(autoTryHedgeDelay(10).inMilliseconds, 800);

      final methods = <AutoTryMethod>[m('a:443'), m('b:443'), m('c:443')];
      final started = <String>[];
      var loserSawCancel = false;
      final token = AutoTryCancelToken();
      final result = await runHedgedProbe(
        methods: methods,
        token: token,
        hedgeDelay: (_) => const Duration(milliseconds: 20),
        probe: (method, probeToken) async {
          started.add(method.endpointKey);
          if (method.endpointKey == 'a:443') {
            // Slow loser: only finishes after winner cancels it.
            await Future<void>.delayed(const Duration(milliseconds: 200));
            loserSawCancel = probeToken.cancelled;
            return AutoTryProbeResult(method: method, latencyMs: 200);
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return AutoTryProbeResult(method: method, latencyMs: 30);
        },
      );
      expect(result, isNotNull);
      expect(result!.method.endpointKey, 'b:443');
      expect(result.latencyMs, 30);
      // Parent token not polluted by loser cancellation.
      expect(token.cancelled, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(loserSawCancel, isTrue);
    });

    test('concurrency capped, failure frees slot immediately', () async {
      final methods = List<AutoTryMethod>.generate(6, (i) => m('h$i:443'));
      var inFlight = 0;
      var maxInFlight = 0;
      final result = await runHedgedProbe(
        methods: methods,
        token: AutoTryCancelToken(),
        maxConcurrent: 3,
        hedgeDelay: (_) => const Duration(milliseconds: 5),
        probe: (method, _) async {
          inFlight++;
          maxInFlight = inFlight > maxInFlight ? inFlight : maxInFlight;
          await Future<void>.delayed(const Duration(milliseconds: 15));
          inFlight--;
          return method.endpointKey == 'h5:443'
              ? AutoTryProbeResult(method: method, latencyMs: 15)
              : null;
        },
      );
      expect(result!.method.endpointKey, 'h5:443');
      expect(maxInFlight, lessThanOrEqualTo(3));
    });

    test('all fail or user cancel returns null', () async {
      final methods = <AutoTryMethod>[m('a:443'), m('b:443')];
      final failed = await runHedgedProbe(
        methods: methods,
        token: AutoTryCancelToken(),
        hedgeDelay: (_) => Duration.zero,
        probe: (_, __) async => null,
      );
      expect(failed, isNull);

      final token = AutoTryCancelToken()..cancel();
      final cancelled = await runHedgedProbe(
        methods: methods,
        token: token,
        probe: (method, _) async =>
            AutoTryProbeResult(method: method, latencyMs: 1),
      );
      expect(cancelled, isNull);
    });

    test('status line shows trying n/N and winner', () {
      final methods = <AutoTryMethod>[m('a:443'), m('b:443')];
      final state = AutoTryState(
        phase: AutoTryPhase.connecting,
        methods: methods,
        currentIndex: 1,
      );
      expect(state.statusLine, contains('正在尝试：方法 2/2'));
      final done = AutoTryState(
        phase: AutoTryPhase.succeeded,
        methods: methods,
        winner: AutoTryWinner(method: methods.first, atMs: 1, latencyMs: 33),
      );
      expect(done.statusLine, contains('已选最快可用'));
      expect(done.statusLine, contains('延迟 33ms'));
      expect(done.statusLine, contains('吞吐未测'));
    });

    test('backoff bounded and short', () {
      expect(autoTryBackoff(0).inMilliseconds, 300);
      expect(autoTryBackoff(99).inMilliseconds, 3000);
    });
  });
}
