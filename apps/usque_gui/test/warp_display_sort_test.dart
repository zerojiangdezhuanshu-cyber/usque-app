import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/warp_endpoint_auto.dart';

/// v2.6 WARP 探测后排列：9 种展示排序的纯函数行为。
void main() {
  const now = 1000000000000;

  WarpEndpointProbe p(
    String ip,
    List<int> samples, {
    int? attempts,
    bool h3 = false,
    bool? udp,
    bool tunnel = false,
  }) => WarpEndpointProbe(
    candidate: WarpEndpointCandidate(ip, '::1', 443, ip, h3: h3),
    samplesMs: samples,
    attempts: attempts ?? samples.length,
    udpResponded: udp,
    probedViaTunnel: tunnel,
  );

  List<String> keys(List<WarpEndpointProbe> list) =>
      list.map((e) => e.candidate.key).toList();

  List<WarpEndpointProbe> sorted(
    List<WarpEndpointProbe> list,
    WarpDisplaySort sort, {
    Map<String, String> colo = const {},
    Map<String, WarpSpeedResult> speed = const {},
  }) => sortWarpDisplay(
    list,
    sort: sort,
    coloByKey: colo,
    speedByKey: speed,
    nowMs: now,
  );

  test('latency is min-first, median is median-first', () {
    final a = p('10.0.0.1', [20, 90, 90]);
    final b = p('10.0.0.2', [50, 50, 50]);
    expect(keys(sorted([b, a], WarpDisplaySort.latency)).first, a.candidate.key);
    expect(keys(sorted([a, b], WarpDisplaySort.median)).first, b.candidate.key);
  });

  test('jitter: single-sample fake zero and unreachable sink last', () {
    final steady = p('10.0.0.1', [40, 42, 41]);
    final single = p('10.0.0.2', [10]);
    final dead = p('10.0.0.3', [], attempts: 5);
    final out = sorted([single, dead, steady], WarpDisplaySort.jitter);
    expect(out.first.candidate.key, steady.candidate.key);
    expect(out.last.candidate.key, dead.candidate.key);
  });

  test('loss ascending, unreachable last', () {
    final clean = p('10.0.0.1', [80, 80]);
    final lossy = p('10.0.0.2', [30], attempts: 5);
    final dead = p('10.0.0.3', [], attempts: 5);
    expect(
      keys(sorted([dead, lossy, clean], WarpDisplaySort.loss)),
      [clean.candidate.key, lossy.candidate.key, dead.candidate.key],
    );
  });

  test('throughput: fresh measured first, unmeasured/stale last by latency', () {
    final fast = p('10.0.0.1', [90, 90]);
    final slow = p('10.0.0.2', [80, 80]);
    final unmeasured = p('10.0.0.3', [30, 30]);
    final stale = p('10.0.0.4', [40, 40]);
    final speed = <String, WarpSpeedResult>{
      fast.candidate.key: WarpSpeedResult(
        endpointKey: fast.candidate.key,
        downMbps: 300,
        upMbps: 50,
        atMs: now - 1000,
      ),
      slow.candidate.key: WarpSpeedResult(
        endpointKey: slow.candidate.key,
        downMbps: 100,
        upMbps: 20,
        atMs: now - 1000,
      ),
      stale.candidate.key: WarpSpeedResult(
        endpointKey: stale.candidate.key,
        downMbps: 999,
        upMbps: 999,
        atMs: now - warpProbeCacheTtlMs - 1,
      ),
    };
    expect(
      keys(
        sorted(
          [unmeasured, stale, slow, fast],
          WarpDisplaySort.throughput,
          speed: speed,
        ),
      ),
      [
        fast.candidate.key,
        slow.candidate.key,
        unmeasured.candidate.key,
        stale.candidate.key,
      ],
    );
  });

  test('countryColo: JP/KR/TW/HK then colo, others and unknown last', () {
    final nrt = p('10.0.0.1', [30, 30]);
    final kix = p('10.0.0.2', [90, 90]);
    final icn = p('10.0.0.3', [20, 20]);
    final lax = p('10.0.0.4', [10, 10]);
    final unknown = p('10.0.0.5', [5, 5]);
    final colo = {
      nrt.candidate.key: 'NRT',
      kix.candidate.key: 'KIX',
      icn.candidate.key: 'ICN',
      lax.candidate.key: 'LAX',
    };
    expect(
      keys(
        sorted(
          [unknown, lax, icn, nrt, kix],
          WarpDisplaySort.countryColo,
          colo: colo,
        ),
      ),
      [
        kix.candidate.key,
        nrt.candidate.key,
        icn.candidate.key,
        lax.candidate.key,
        unknown.candidate.key,
      ],
    );
  });

  test('h3/h2 first only counts measured QUIC', () {
    final quic = p('10.0.0.1', [90, 90], h3: true, udp: true);
    final blocked = p('10.0.0.2', [30, 30], h3: true, udp: false);
    final plain = p('10.0.0.3', [40, 40]);
    expect(
      keys(sorted([blocked, plain, quic], WarpDisplaySort.h3First)).first,
      quic.candidate.key,
    );
    expect(
      keys(sorted([quic, plain, blocked], WarpDisplaySort.h2First)).first,
      blocked.candidate.key,
    );
  });

  test('qualifiedFirst requires target colo and real qualification', () {
    final qualified = p('10.0.0.1', [40, 42, 41]);
    final laxFast = p('10.0.0.2', [20, 20, 20]);
    final tunnel = p('10.0.0.3', [25, 25, 25], tunnel: true);
    final colo = {
      qualified.candidate.key: 'NRT',
      laxFast.candidate.key: 'LAX',
      tunnel.candidate.key: 'KIX',
    };
    final out = sorted(
      [laxFast, tunnel, qualified],
      WarpDisplaySort.qualifiedFirst,
      colo: colo,
    );
    expect(out.first.candidate.key, qualified.candidate.key);
  });

  test('deterministic, input untouched, empty samples safe', () {
    final list = [
      p('10.0.0.3', [], attempts: 3),
      p('10.0.0.1', [50, 50]),
      p('10.0.0.2', [50, 50]),
    ];
    final before = keys(list);
    for (final sort in WarpDisplaySort.values) {
      final a = keys(sorted(list, sort));
      final b = keys(sorted(list.reversed.toList(), sort));
      expect(a, b, reason: sort.name);
    }
    expect(keys(list), before);
  });

  test('persisted name roundtrip and fallback', () {
    for (final sort in WarpDisplaySort.values) {
      expect(warpDisplaySortFromName(sort.name), sort);
    }
    expect(warpDisplaySortFromName(null), WarpDisplaySort.latency);
    expect(warpDisplaySortFromName('bogus'), WarpDisplaySort.latency);
    expect(warpDisplaySortOptions.length, 9);
  });
}
