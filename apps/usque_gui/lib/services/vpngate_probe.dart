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
        final rtt = await _measure(ip);
        if (_cache.length >= 1024) _cache.clear();
        _cache[ip] = (DateTime.now(), rtt);
        return rtt;
      } finally {
        _inflight.remove(ip);
      }
    });
  }

  Future<int?> _measure(String ip) async {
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
      return rtt < 1 ? 1 : rtt;
    } on SocketException catch (e) {
      final elapsed = watch.elapsedMilliseconds;
      final refused = _refusedCodes.contains(e.osError?.errorCode);
      // Refused/reset = host answered; timeout and local routing
      // errors = unmeasured (an instant "no route" is not a 2 ms RTT).
      if (!refused || elapsed >= timeout - 100) return null;
      return elapsed < 1 ? 1 : elapsed;
    } on Object {
      return null;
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
}
