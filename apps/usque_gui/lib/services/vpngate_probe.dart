import 'dart:async';
import 'dart:io';

import '../models/app_models.dart';

/// Real local latency to a VPN Gate exit host.
///
/// The Engine does not expose the OpenVPN port, so this measures TCP RTT
/// to host:443. A refused connection still proves the host answered (RST),
/// so its elapsed time is a true RTT; only a timeout is "unmeasured"
/// (443 may be filtered while OpenVPN works — never treated as dead).
/// Concurrency is capped at 16: the WARP hunt showed 96 parallel connects
/// manufacture their own latency on mobile/CGNAT links.
class VpnGateHostProbe {
  VpnGateHostProbe({this.concurrency = 16, this.timeoutMs = 1500});
  final int concurrency, timeoutMs;
  final _cache = <String, (DateTime, int?)>{};
  static const _ttl = Duration(minutes: 10);

  Future<int?> _one(String ip) async {
    final hit = _cache[ip];
    if (hit != null && DateTime.now().difference(hit.$1) < _ttl) {
      return hit.$2;
    }
    final watch = Stopwatch()..start();
    int? rtt;
    try {
      final socket = await Socket.connect(
        ip,
        443,
        timeout: Duration(milliseconds: timeoutMs),
      );
      rtt = watch.elapsedMilliseconds;
      socket.destroy();
    } on SocketException {
      // Refused/reset = host answered; timeout = unmeasured.
      final elapsed = watch.elapsedMilliseconds;
      rtt = elapsed < timeoutMs - 100 ? elapsed : null;
    } on Object {
      rtt = null;
    }
    _cache[ip] = (DateTime.now(), rtt);
    return rtt;
  }

  /// Probes [servers] in parallel batches; returns serverId -> RTT ms
  /// (null = timed out). Duplicate IPs are probed once.
  Future<Map<String, int?>> probeAll(List<VpnGateServer> servers) async {
    final ips = {for (final s in servers) s.ip}.toList();
    final byIp = <String, int?>{};
    for (var i = 0; i < ips.length; i += concurrency) {
      final batch = ips.skip(i).take(concurrency);
      final results = await Future.wait(batch.map(_one));
      var j = 0;
      for (final ip in batch) {
        byIp[ip] = results[j++];
      }
    }
    return {for (final s in servers) s.id: byIp[s.ip]};
  }
}
