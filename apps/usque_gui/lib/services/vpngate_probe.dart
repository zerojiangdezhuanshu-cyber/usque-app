import 'dart:async';
import 'dart:io';

import '../models/app_models.dart';

/// Real local latency to a VPN Gate exit host.
///
/// The Engine does not expose the OpenVPN port, so this measures TCP RTT
/// to host:443. A refused/reset connection still proves the host answered
/// (RST), so its elapsed time is a true RTT; any other immediate error
/// (no route, network unreachable, DNS-style failure) proves nothing
/// about the host and is "unmeasured", exactly like a timeout (443 may
/// be filtered while OpenVPN works — never treated as dead).
/// Concurrency is capped at 16: the WARP hunt showed 96 parallel connects
/// manufacture their own latency on mobile/CGNAT links.
///
/// RST bias guards: a middlebox/local firewall can inject a RST far
/// closer than the host, making a blocked or distant node look like a
/// 1 ms winner. An RST-derived RTT is therefore only trusted when it
/// is not implausibly instant (<3 ms to a public IP is local stack,
/// not the host) and a second probe confirms it; the conservative
/// (larger) of the confirming samples is reported, never the min.
class VpnGateHostProbe {
  VpnGateHostProbe({this.concurrency = 16, this.timeoutMs = 1500});
  final int concurrency, timeoutMs;
  final _cache = <String, (DateTime, int?)>{};
  final _inflight = <String, Future<int?>>{};
  static const _ttl = Duration(minutes: 10);

  /// A timeout is weak evidence (transient loss/filtering): caching it
  /// for the full TTL sinks a good node for 10 minutes after one drop.
  static const _nullTtl = Duration(minutes: 1);

  /// RST error codes: Linux 111/104, macOS 61/54, Windows 10061/10054.
  static const _refusedCodes = <int>{111, 104, 61, 54, 10061, 10054};

  /// Pure RST-RTT judgement (unit-tested): refused/reset error codes
  /// only, not near the timeout (that elapsed includes retransmits),
  /// and not implausibly instant. Null = unmeasured, never a fake RTT.
  static int? rstRttMs({
    required int? errorCode,
    required int elapsedMs,
    required int timeoutMs,
  }) {
    if (!_refusedCodes.contains(errorCode)) return null;
    if (elapsedMs < 3 || elapsedMs >= timeoutMs - 100) return null;
    return elapsedMs;
  }

  /// Confirming samples for an RST result: at least two successful
  /// measurements, reported conservatively as their max (a single
  /// fast injected RST must not win). Fewer = unmeasured.
  static int? confirmedRttMs(List<int?> samples) {
    final ok = samples.whereType<int>().toList()..sort();
    if (ok.length < 2) return null;
    return ok.last;
  }

  Future<int?> _one(String ip) {
    final hit = _cache[ip];
    if (hit != null) {
      final ttl = hit.$2 == null ? _nullTtl : _ttl;
      if (DateTime.now().difference(hit.$1) < ttl) {
        return Future<int?>.value(hit.$2);
      }
    }
    // Concurrent probeAll calls (one-tap scan + manual refresh) share
    // one socket per IP instead of racing duplicate connects.
    return _inflight.putIfAbsent(ip, () async {
      try {
        var (rtt, viaRst) = await _measure(ip);
        if (viaRst && rtt != null) {
          // Confirm once more; an injected RST that does not repeat
          // (or repeats much slower) must not rank as a fast host.
          final (again, _) = await _measure(ip);
          rtt = confirmedRttMs([rtt, again]);
        }
        if (_cache.length >= 1024) _cache.clear();
        _cache[ip] = (DateTime.now(), rtt);
        return rtt;
      } finally {
        _inflight.remove(ip);
      }
    });
  }

  /// (rttMs, viaRst): viaRst marks results that need confirmation.
  Future<(int?, bool)> _measure(String ip) async {
    final timeout = timeoutMs < 100 ? 100 : timeoutMs;
    final watch = Stopwatch()..start();
    try {
      final socket = await Socket.connect(
        ip,
        443,
        timeout: Duration(milliseconds: timeout),
      );
      final rtt = watch.elapsedMilliseconds;
      socket.destroy();
      return (rtt < 1 ? 1 : rtt, false);
    } on SocketException catch (e) {
      // Refused/reset = something answered; timeout and local routing
      // errors = unmeasured (an instant "no route" is not a 2 ms RTT).
      final rtt = rstRttMs(
        errorCode: e.osError?.errorCode,
        elapsedMs: watch.elapsedMilliseconds,
        timeoutMs: timeout,
      );
      return (rtt, rtt != null);
    } on Object {
      return (null, false);
    }
  }

  /// Probes [servers] with a continuous worker pool; returns
  /// serverId -> RTT ms (null = unmeasured). Duplicate IPs are probed
  /// once. A batch barrier would let one 1.5 s timeout stall the next
  /// batch's fast hosts behind it.
  Future<Map<String, int?>> probeAll(List<VpnGateServer> servers) async {
    final ips = {for (final s in servers) s.ip}.toList();
    final byIp = <String, int?>{};
    var next = 0;
    Future<void> worker() async {
      while (next < ips.length) {
        final ip = ips[next++];
        byIp[ip] = await _one(ip);
      }
    }

    final workers = concurrency.clamp(1, ips.isEmpty ? 1 : ips.length);
    await Future.wait(List<Future<void>>.generate(workers, (_) => worker()));
    return {for (final s in servers) s.id: byIp[s.ip]};
  }

  /// Hedged dialing for the pre-ranked candidate list: launch the
  /// first few probes at once, then hedge one more every [hedgeDelay]
  /// until [want] hosts have answered, everything launched has
  /// finished, or [deadline] passes. The old all-of-24 barrier made
  /// one-tap wait out every 1.5 s timeout even when five good exits
  /// answered in 80 ms. Only completed probes are returned; absent =
  /// unmeasured (never a fake RTT), and ranking over a measured map
  /// already excludes the absent. Probes still in flight keep their
  /// cache/inflight entry, so a follow-up [probeAll] reuses them
  /// instead of re-dialing. This hedges host probing only: the engine
  /// runs a single chain session, so OpenVPN applies stay sequential
  /// failover, never parallel sessions.
  Future<Map<String, int?>> probeHedged(
    List<VpnGateServer> servers, {
    int want = 5,
    Duration hedgeDelay = const Duration(milliseconds: 250),
    Duration deadline = const Duration(milliseconds: 2500),
    int initialBurst = 4,
  }) async {
    final idsByIp = <String, List<String>>{};
    for (final s in servers) {
      idsByIp.putIfAbsent(s.ip, () => []).add(s.id);
    }
    final ips = idsByIp.keys.toList();
    if (ips.isEmpty) return const {};
    final done = <String, int?>{};
    var launched = 0, successes = 0, finished = false;
    final completer = Completer<Map<String, int?>>();
    Timer? hedgeTimer, deadlineTimer;

    void finish() {
      if (finished) return;
      finished = true;
      hedgeTimer?.cancel();
      deadlineTimer?.cancel();
      completer.complete({
        for (final e in done.entries)
          for (final id in idsByIp[e.key]!) id: e.value,
      });
    }

    void launch() {
      if (finished || launched >= ips.length) return;
      final ip = ips[launched++];
      unawaited(
        _one(ip).then(
          (rtt) {
            done[ip] = rtt;
            if (rtt != null) successes++;
            if (successes >= want ||
                (launched >= ips.length && done.length >= ips.length)) {
              finish();
            }
          },
          onError: (Object _) {
            done[ip] = null;
            if (launched >= ips.length && done.length >= ips.length) {
              finish();
            }
          },
        ),
      );
    }

    for (var i = 0; i < initialBurst && i < ips.length; i++) {
      launch();
    }
    if (launched < ips.length) {
      hedgeTimer = Timer.periodic(hedgeDelay, (_) {
        launch();
        if (launched >= ips.length) hedgeTimer?.cancel();
      });
    }
    deadlineTimer = Timer(deadline, finish);
    return completer.future;
  }
}
