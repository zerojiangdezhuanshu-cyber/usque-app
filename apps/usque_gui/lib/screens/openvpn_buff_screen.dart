import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/chain_exit_models.dart';
import '../models/app_models.dart';
import '../models/openvpn_buff.dart';
import '../models/warp_endpoint_auto.dart';
import '../services/exit_geo_ipinfo.dart';
import '../state/app_controller.dart';
import '../widgets/common.dart';

/// OpenVPN 优化 · ゼロ：Buff 只给 OpenVPN 出口叠，不再有机场前置代理。
/// 两种走法：WARP→OpenVPN 链式出口 / 直连 OpenVPN。
/// 只用 .ovpn 已公开的 remote/端口/协议，没公开的绝不猜。
class OpenVpnBuffScreen extends StatefulWidget {
  const OpenVpnBuffScreen({required this.controller, super.key});
  final AppController controller;
  @override
  State<OpenVpnBuffScreen> createState() => _OpenVpnBuffScreenState();
}

const String _kBuff = 'zero_ovpn_buff';
const Duration _dnsTimeout = Duration(seconds: 4);
const Duration _tcpProbeTimeout = Duration(seconds: 3);
const Duration _udpProbeTimeout = Duration(milliseconds: 1400);
const Duration _warpProbeTimeout = Duration(seconds: 2);
const Duration _warpWatchInterval = Duration(minutes: 5);
const int _warpProbeSamples = 5;
const String _kWarpMemory = 'zero_warp_endpoint_memory';
const String _kWarpHistory = 'zero_warp_endpoint_history';
const String _kOvpn = 'zero_ovpn_text';
const String _kWarpBuff = 'zero_warp_buff';
const String _kWarpProbeCache = 'zero_warp_probe_cache';

class _OpenVpnBuffScreenState extends State<OpenVpnBuffScreen> {
  final TextEditingController _ovpn = TextEditingController();
  OvpnBuffSettings _buff = const OvpnBuffSettings();
  bool _loaded = false;
  bool _busy = false;
  bool _probing = false;
  String? _notice;
  List<RemoteProbe> _probes = const <RemoteProbe>[];
  final TextEditingController _log = TextEditingController();
  OvpnDiagnosis? _diagnosis;
  bool _warpProbing = false;
  bool _warpAuto = false;
  List<WarpEndpointProbe> _warpProbes = const <WarpEndpointProbe>[];
  Timer? _warpWatch;
  int _warpBestStreak = 0;
  String? _warpStreakKey;
  Map<String, String> _warpMemory = <String, String>{};
  List<WarpEndpointHistoryEntry> _warpHistory =
      const <WarpEndpointHistoryEntry>[];
  WarpBuffSettings _warpBuff = const WarpBuffSettings();
  Map<String, String> _warpCountry = <String, String>{};
  bool _warpShowAll = false;

  OvpnAnalysis? get _analysis =>
      _ovpn.text.trim().isEmpty ? null : analyzeOvpn(_ovpn.text);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _warpWatch?.cancel();
    _ovpn.dispose();
    _log.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    // 旧机场前置数据（mono_front_*）不再读取，留着无害；新键独立。
    final raw = prefs.getString(_kBuff);
    if (raw != null) {
      try {
        _buff = OvpnBuffSettings.fromJson(jsonDecode(raw));
      } on Object {
        _buff = const OvpnBuffSettings();
      }
    }
    _ovpn.text = prefs.getString(_kOvpn) ?? '';
    try {
      final mem = jsonDecode(prefs.getString(_kWarpMemory) ?? '{}');
      if (mem is Map) {
        _warpMemory = mem.map((k, v) => MapEntry('$k', '$v'));
      }
      final hist = jsonDecode(prefs.getString(_kWarpHistory) ?? '[]');
      if (hist is List) {
        _warpHistory = hist
            .map(WarpEndpointHistoryEntry.fromJson)
            .whereType<WarpEndpointHistoryEntry>()
            .toList();
      }
    } on Object {
      // 记忆/历史损坏不影响使用，重新探测即可。
    }
    try {
      final wb = prefs.getString(_kWarpBuff);
      if (wb != null) _warpBuff = WarpBuffSettings.fromJson(jsonDecode(wb));
      final cache = jsonDecode(prefs.getString(_kWarpProbeCache) ?? '[]');
      if (_warpBuff.cacheResults && cache is List && cache.isNotEmpty) {
        _warpProbes = cache.whereType<Map>().map((m) {
          final c = warpEndpointCandidatesExpanded().where(
              (x) => x.key == m['key']);
          if (c.isEmpty) return null;
          return WarpEndpointProbe(
            candidate: c.first,
            samplesMs: (m['samples'] as List? ?? const [])
                .whereType<num>().map((e) => e.toInt()).toList(),
            attempts: (m['attempts'] as num?)?.toInt() ?? _warpProbeSamples,
            udpResponded: m['udp'] as bool?,
            ipv6Ms: (m['v6'] as num?)?.toInt(),
          );
        }).whereType<WarpEndpointProbe>().toList();
      }
    } on Object {}
    if (mounted) setState(() => _loaded = true);
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kBuff, jsonEncode(_buff.toJson()));
    await prefs.setString(_kOvpn, _ovpn.text);
  }

  void _setNotice(String msg) {
    if (mounted) setState(() => _notice = msg);
  }

  /// 改 Buff：手动改变自定义；新出现冲突弹提醒（可撤销）。
  void _apply(OvpnBuffSettings next, {bool preset = false}) {
    final prev = _buff;
    final before = ovpnBuffConflicts(prev, _analysis).toSet();
    setState(() => _buff = preset ? next : next.copyWith(preset: 'custom'));
    unawaited(_save());
    if (preset && next.preset == 'china') {
      unawaited(_applyChinaWarp());
    }
    if (preset && next.preset == 'extreme') {
      unawaited(_applyExtreme());
    }
    final fresh = ovpnBuffConflicts(_buff, _analysis)
        .where((c) => !before.contains(c))
        .toList();
    if (fresh.isNotEmpty && mounted) {
      unawaited(showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Buff 冲突提醒'),
          content: Text('${fresh.join('\n')}\n\n生成配置时不兼容项会自动跳过，不写假指令。'),
          actions: <Widget>[
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                setState(() => _buff = prev);
                unawaited(_save());
              },
              child: const Text('撤销'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('知道了，保留'),
            ),
          ],
        ),
      ));
    }
  }

  /// 连接前探测：TCP 连接计时；UDP 发 OpenVPN hard-reset 包等响应。
  /// tls-crypt/tls-auth 服务器丢弃无密钥包 → 结果标「不确定」不误判。
  Future<List<RemoteProbe>> _probe() async {
    final analysis = _analysis;
    if (analysis == null || analysis.remotes.isEmpty) {
      _setNotice('先粘贴或导入含 remote 的 .ovpn');
      return const <RemoteProbe>[];
    }
    setState(() => _probing = true);
    try {
      final results = await Future.wait(
        analysis.remotes.map((r) => _probeOne(r, analysis)),
      );
      final ranked = rankProbes(results, china: _buff.preset == 'china');
      if (mounted) setState(() => _probes = ranked);
      return ranked;
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<RemoteProbe> _probeOne(OvpnRemote r, OvpnAnalysis a) async {
    final proto = effectiveProto(r, a);
    final swDns = Stopwatch()..start();
    List<InternetAddress> addrs;
    try {
      addrs = await InternetAddress.lookup(r.host)
          .timeout(_dnsTimeout);
    } on Object {
      return RemoteProbe(remote: r, proto: proto, reachable: false,
          detail: 'DNS 解析失败');
    }
    final dnsMs = swDns.elapsedMilliseconds;
    if (addrs.isEmpty) {
      return RemoteProbe(remote: r, proto: proto, reachable: false,
          dnsMs: dnsMs, detail: 'DNS 无结果');
    }
    final addr = addrs.first;
    if (proto == 'tcp') {
      final sw = Stopwatch()..start();
      try {
        final socket = await Socket.connect(addr, r.port,
            timeout: _tcpProbeTimeout);
        final ms = sw.elapsedMilliseconds;
        socket.destroy();
        return RemoteProbe(remote: r, proto: proto, reachable: true,
            latencyMs: ms, dnsMs: dnsMs, detail: 'TCP 端口可达');
      } on Object {
        return RemoteProbe(remote: r, proto: proto, reachable: false,
            dnsMs: dnsMs, detail: 'TCP 连接超时/被拒');
      }
    }
    // UDP hard-reset client v2: opcode 7<<3, 8B session id, ack=0, packet id 0。
    final rng = Random.secure();
    final packet = <int>[
      7 << 3,
      for (var i = 0; i < 8; i++) rng.nextInt(256),
      0, 0, 0, 0, 0,
    ];
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final sw = Stopwatch()..start();
      for (var attempt = 0; attempt < 2; attempt++) {
        sock.send(packet, addr, r.port);
        final reply = await sock
            .firstWhere((e) => e == RawSocketEvent.read)
            .timeout(_udpProbeTimeout,
                onTimeout: () => RawSocketEvent.closed);
        if (reply == RawSocketEvent.read) {
          final dg = sock.receive();
          if (dg != null && dg.data.isNotEmpty) {
            return RemoteProbe(remote: r, proto: proto, reachable: true,
                latencyMs: sw.elapsedMilliseconds, dnsMs: dnsMs,
                detail: 'UDP hard-reset 有响应');
          }
        }
      }
      final uncertain = a.hasTlsCrypt || a.hasTlsAuth;
      return RemoteProbe(remote: r, proto: proto,
          reachable: uncertain ? null : false, dnsMs: dnsMs,
          detail: uncertain
              ? '无响应（tls-crypt/auth 丢弃探测包，不确定）'
              : 'UDP 无响应（可能被封/丢包）');
    } on Object catch (e) {
      return RemoteProbe(remote: r, proto: proto, reachable: null,
          dnsMs: dnsMs, detail: '探测异常：$e');
    } finally {
      sock?.close();
    }
  }

  int? get _ovpnBestMs {
    for (final p in _probes) {
      if (p.reachable == true && p.latencyMs != null) return p.latencyMs;
    }
    return null;
  }

  bool get _china => _buff.preset == 'china';

  /// UDP/QUIC 可达性：发 QUIC Initial 形态包等响应。有响应=QUIC 通；
  /// 无响应不确定（服务器可能丢弃），评分只作加权不误判死刑。
  Future<bool> _udpQuicProbe(WarpEndpointCandidate c) async {
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final rng = Random.secure();
      // QUIC long header Initial 粗形态：0xC0 + version 1 + DCID/SCID 长度。
      final packet = <int>[
        0xC0, 0, 0, 0, 1, 8,
        for (var i = 0; i < 8; i++) rng.nextInt(256),
        0, 0,
        for (var i = 0; i < 64; i++) 0,
      ];
      sock.send(packet, InternetAddress(c.ipv4), c.port);
      final reply = await sock
          .firstWhere((e) => e == RawSocketEvent.read)
          .timeout(const Duration(milliseconds: 900),
              onTimeout: () => RawSocketEvent.closed);
      return reply == RawSocketEvent.read && sock.receive() != null;
    } on Object {
      return false;
    } finally {
      sock?.close();
    }
  }

  Future<int?> _tcpOnce(String host, int port, Duration timeout) async {
    final sw = Stopwatch()..start();
    try {
      final sock = await Socket.connect(host, port, timeout: timeout);
      final ms = sw.elapsedMilliseconds;
      sock.destroy();
      return ms;
    } on Object {
      return null;
    }
  }

  /// 两段式探测找低延迟：第一段扩候选（~110 个）1 次采样并行筛，
  /// 第二段前 24 名 5 次精测+QUIC+IPv6。并发受 WARP Buff 控制，
  /// 避免一次开几百连接被限速误判。找不到 50ms 如实显示最优。
  Future<List<WarpEndpointProbe>> _probeWarp() async {
    setState(() => _warpProbing = true);
    try {
      final candidates = warpEndpointCandidatesExpanded(
          lowLatencyHunt: _warpBuff.lowLatencyHunt);
      final conc = _warpBuff.parallel.clamp(8, 64);
      // 第一段：快速筛
      final quick = <WarpEndpointCandidate, int>{};
      for (var i = 0; i < candidates.length; i += conc) {
        final batch = candidates.skip(i).take(conc);
        final rs = await Future.wait(batch.map((c) async =>
            (c, await _tcpOnce(c.ipv4, c.port, const Duration(milliseconds: 1500)))));
        for (final (c, ms) in rs) {
          if (ms != null) quick[c] = ms;
        }
      }
      final sortedQuick = quick.entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      final finalists = sortedQuick.take(24).map((e) => e.key).toList();
      // 备用端口/H3 候选即使快筛没进前 24 也保留精测（抗封锁判断）
      for (final c in candidates.where((c) => c.port != 443 || c.h3)) {
        if (!finalists.contains(c) && quick.containsKey(c)) finalists.add(c);
      }
      // 第二段：精测
      final results = <WarpEndpointProbe>[];
      for (var i = 0; i < finalists.length; i += conc) {
        final batch = finalists.skip(i).take(conc);
        results.addAll(await Future.wait(batch.map((c) async {
          final samples = <int>[];
          for (var j = 0; j < _warpProbeSamples; j++) {
            final ms = await _tcpOnce(c.ipv4, c.port, _warpProbeTimeout);
            if (ms != null) samples.add(ms);
          }
          final udp = c.h3 ? await _udpQuicProbe(c) : null;
          final v6ms = await _tcpOnce(
              c.ipv6, c.port, const Duration(milliseconds: 1200));
          return WarpEndpointProbe(
            candidate: c, samplesMs: samples,
            attempts: _warpProbeSamples, udpResponded: udp, ipv6Ms: v6ms,
          );
        })));
      }
      // 国家（ipinfo 注册地，anycast 仅供参考）：只查精测名单的唯一 IP
      final ips = results.map((r) => r.candidate.ipv4).toSet();
      final geo = await Future.wait(ips.map((ip) async =>
          (ip, await ExitGeoIpinfo.fetch(exitIp: ip))));
      final country = <String, String>{
        for (final r in results)
          r.candidate.key: geo
                  .where((g) => g.$1 == r.candidate.ipv4)
                  .firstOrNull?.$2?.countryZh ??
              '未知地区',
      };
      var ranked = rankWarpBuff(results, _ovpnBestMs, _warpBuff,
          china: _china, countryByKey: country);
      if (_warpBuff.sameCountry.isNotEmpty) {
        final filtered = ranked
            .where((r) => country[r.candidate.key] == _warpBuff.sameCountry)
            .toList();
        if (filtered.isEmpty) {
          _setNotice('同国家「${_warpBuff.sameCountry}」筛选后 0 个节点'
              '（anycast 注册地仅供参考），已显示全部');
        } else {
          ranked = filtered;
        }
      }
      if (mounted) {
        setState(() {
          _warpProbes = ranked;
          _warpCountry = country;
        });
      }
      if (_warpBuff.cacheResults) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_kWarpProbeCache, jsonEncode(<Object?>[
          for (final r in ranked)
            <String, Object?>{
              'key': r.candidate.key, 'samples': r.samplesMs,
              'attempts': r.attempts, 'udp': r.udpResponded, 'v6': r.ipv6Ms,
            },
        ]));
      }
      final bestMs = ranked.isEmpty ? null : ranked.first.minMs;
      if (bestMs != null && bestMs > _warpBuff.targetMs) {
        _setNotice('本轮最优 ${bestMs}ms，未达 ${_warpBuff.targetMs}ms 目标'
            '（物理距离/线路决定，已扩候选尽力找）');
      }
      return ranked;
    } finally {
      if (mounted) setState(() => _warpProbing = false);
    }
  }

  /// 手动选择筛选后的 WARP 节点（H2/H3 分组里点选）。
  Future<void> _applyWarpCandidate(WarpEndpointProbe probe) async {
    final c = probe.candidate;
    final profile = widget.controller.activeProfile;
    final saved = await widget.controller.saveNetwork(
      profile.copyWith(
        endpointSelection: EndpointSelection.custom,
        endpointIpv4: c.ipv4, endpointIpv6: c.ipv6, endpointPort: c.port,
        clearEndpointPresetRegion: true, clearEndpointSubscriptionId: true,
        transport: c.h3 && probe.udpResponded == true
            ? TransportPolicy.automatic
            : TransportPolicy.http2,
      ),
      changedFields: const <String>[
        'endpoint.selection', 'endpoint.ipv4', 'endpoint.ipv6',
        'endpoint.port', 'endpoint.preset_region',
        'endpoint.subscription_id', 'transport',
      ],
    );
    if (saved) await _rememberWarp(c, '手动选择');
    _setNotice(saved
        ? '已手动选择 WARP 节点 ${c.key}（${c.h3 ? 'H3' : 'H2'} · '
            '${_warpCountry[c.key] ?? '未知地区'} · ${probe.detail(_ovpnBestMs, china: _china)}）；'
            '${widget.controller.snapshot.isConnected ? '重连后生效' : '连接即生效'}'
        : '保存失败：${widget.controller.lastError ?? ''}');
  }

  void _applyWarpBuff(WarpBuffSettings next, {bool preset = false}) {
    setState(() => _warpBuff =
        preset ? next : next.copyWith(preset: 'custom'));
    unawaited(SharedPreferences.getInstance().then(
        (prefs) => prefs.setString(_kWarpBuff, jsonEncode(_warpBuff.toJson()))));
    // 已有探测结果按新 Buff 立即重排，不用重测
    if (_warpProbes.isNotEmpty) {
      setState(() => _warpProbes = rankWarpBuff(
          _warpProbes, _ovpnBestMs, _warpBuff,
          china: _china, countryByKey: _warpCountry));
    }
  }

  Future<void> _rememberWarp(WarpEndpointCandidate best, String reason) async {
    final prefs = await SharedPreferences.getInstance();
    final analysis = _analysis;
    if (analysis != null && analysis.remotes.isNotEmpty) {
      final r = analysis.remotes.first;
      _warpMemory[warpMemoryKey(r.host, r.port, effectiveProto(r, analysis))] =
          best.key;
      await prefs.setString(_kWarpMemory, jsonEncode(_warpMemory));
    }
    final entry = WarpEndpointHistoryEntry(
      atMs: DateTime.now().millisecondsSinceEpoch,
      endpointKey: best.key,
      score: _warpProbes.isEmpty
          ? 0
          : _warpProbes.first.score(_ovpnBestMs, china: _china).round(),
      reason: reason,
    );
    _warpHistory = <WarpEndpointHistoryEntry>[entry, ..._warpHistory]
        .take(12)
        .toList();
    await prefs.setString(
        _kWarpHistory, jsonEncode(_warpHistory.map((e) => e.toJson()).toList()));
    if (mounted) setState(() {});
  }

  /// 把最优端点写入当前配置（自定义端点）；下次连接生效，连接中需重连。
  Future<void> _applyWarpBest({bool silent = false}) async {
    final ranked = _warpProbes.isEmpty ? await _probeWarp() : _warpProbes;
    if (ranked.isEmpty || ranked.first.avgMs == null) {
      if (!silent) _setNotice('WARP 候选全不可达，保持引擎自动模式');
      return;
    }
    final best = ranked.first.candidate;
    final profile = widget.controller.activeProfile;
    if (profile.endpointSelection == EndpointSelection.custom &&
        profile.endpointIpv4 == best.ipv4 &&
        profile.endpointPort == best.port) {
      if (!silent) _setNotice('当前已是最优 WARP 端点 ${best.ipv4}:${best.port}');
      return;
    }
    final saved = await widget.controller.saveNetwork(
      profile.copyWith(
        endpointSelection: EndpointSelection.custom,
        endpointIpv4: best.ipv4,
        endpointIpv6: best.ipv6,
        endpointPort: best.port,
        clearEndpointPresetRegion: true,
        clearEndpointSubscriptionId: true,
      ),
      changedFields: const <String>[
        'endpoint.selection', 'endpoint.ipv4', 'endpoint.ipv6', 'endpoint.port',
        'endpoint.preset_region', 'endpoint.subscription_id',
      ],
    );
    if (saved) {
      await _rememberWarp(best, silent ? '劣化自动切换' : '手动分配最优');
      // 传输联动：QUIC 全不通切 HTTP/2 抗封锁；通则自动竞速（大陆保 H2）。
      final advice = warpTransportAdvice(ranked, china: _china);
      final want = advice == 'http2'
          ? TransportPolicy.http2
          : TransportPolicy.automatic;
      final cur = widget.controller.activeProfile;
      if (cur.transport != want) {
        await widget.controller.saveNetwork(cur.copyWith(transport: want),
            changedFields: const <String>['transport']);
      }
    }
    _setNotice(saved
        ? '已自动分配最优 WARP 端点 ${best.ipv4}:${best.port}'
            '（${ranked.first.detail(_ovpnBestMs, china: _china)}）；'
            '传输${warpTransportAdvice(ranked, china: _china) == 'http2' ? 'HTTP/2 抗封锁' : 'H3/H2 自动竞速'}；'
            '${widget.controller.snapshot.isConnected ? '重连后生效' : '连接即生效'}'
        : '保存失败：${widget.controller.lastError ?? ''}');
  }

  /// 恢复引擎自动竞速端点。
  Future<void> _warpBackToAuto() async {
    final profile = widget.controller.activeProfile;
    final saved = await widget.controller.saveNetwork(
      profile.copyWith(endpointSelection: EndpointSelection.automatic),
      changedFields: const <String>['endpoint.selection'],
    );
    _setNotice(saved ? '已恢复 WARP 引擎自动选端点（内部竞速）' : '保存失败');
  }

  void _setWarpAuto(bool v) {
    setState(() => _warpAuto = v);
    _warpWatch?.cancel();
    if (v) {
      unawaited(_applyWarpBest());
      // 每 5 分钟复测：当前端点劣化（差 40%+）自动切换。
      _warpWatch = Timer.periodic(_warpWatchInterval, (_) async {
        final ranked = await _probeWarp();
        if (ranked.isEmpty || ranked.first.avgMs == null) return;
        final profile = widget.controller.activeProfile;
        final current = ranked.where((p) =>
            p.candidate.ipv4 == profile.endpointIpv4 &&
            p.candidate.port == profile.endpointPort);
        if (current.isEmpty) {
          await _applyWarpBest(silent: true);
          return;
        }
        // 粘性防抖：同一挑战者连续 2 次复测都大胜才换，避免反复重连。
        final bestKey = ranked.first.candidate.key;
        _warpBestStreak = bestKey == _warpStreakKey ? _warpBestStreak + 1 : 1;
        _warpStreakKey = bestKey;
        if (warpShouldSwitch(
          current: current.first,
          best: ranked.first,
          ovpnMs: _ovpnBestMs,
          china: _china,
          consecutiveWins: _warpBestStreak,
        )) {
          _warpBestStreak = 0;
          await _applyWarpBest(silent: true);
        }
      });
    }
  }

  /// 大陆专项 WARP 侧：QUIC/HTTP3 常被封 → MASQUE 切 HTTP/2（TCP 443），
  /// 并自动分配最优端点（避开被封端口，探测选可达的 443/8443/4443）。
  /// 与速度优先冲突：HTTP/2 延迟略高但连接率优先；恢复在高级设置改回自动。
  Future<void> _applyChinaWarp() async {
    final profile = widget.controller.activeProfile;
    if (profile.transport != TransportPolicy.http2) {
      await widget.controller.saveNetwork(
        profile.copyWith(transport: TransportPolicy.http2),
        changedFields: const <String>['transport'],
      );
    }
    await _applyWarpBest(silent: true);
    _setNotice('大陆专项已生效：WARP 切 HTTP/2（抗 QUIC 封锁）+端点自动分配'
        '+OpenVPN 已公开 TCP 优先（没公开不猜）+防污染 DNS+MTU 1280+抗 NAT 保活');
  }

  /// 极限模式 WARP/平台侧：H3/H2 自动竞速（transport=automatic 引擎竞速）
  /// + 端点自动分配 + WakeLock + 电池优化豁免提示。费电发热已在冲突区说明。
  Future<void> _applyExtreme() async {
    final profile = widget.controller.activeProfile;
    if (profile.transport != TransportPolicy.automatic) {
      await widget.controller.saveNetwork(
        profile.copyWith(transport: TransportPolicy.automatic),
        changedFields: const <String>['transport'],
      );
    }
    _setWarpAuto(true);
    if (Platform.isAndroid) {
      const channel = MethodChannel('com.roi.mono/engine');
      try {
        await channel.invokeMethod<void>('setWakeLock', <String, Object?>{
          'enabled': _buff.wakeLock,
        });
        if (_buff.batteryPrompt) {
          await channel.invokeMethod<void>('requestBatteryExemption');
        }
      } on Object {
        // 旧引擎/桌面无此通道：清单如实标注，不造假。
      }
    }
    _setNotice('极限模式已生效：4M缓冲+DCO+最快加密+探测竞速+WARP H3/H2竞速'
        '+端点优选+DNS竞速+即时重连+WakeLock。费电发热，服务器带宽是上限。');
  }

  void _diagnose() {
    if (_log.text.trim().isEmpty) {
      _setNotice('先粘贴 OpenVPN 日志（最后 30 行）');
      return;
    }
    setState(() => _diagnosis = classifyOvpnLog(_log.text));
  }

  /// 一键修复：套诊断建议预设 + 针对性开关。
  void _applyDiagnosisFix() {
    final d = _diagnosis;
    if (d == null) return;
    var next = ovpnBuffPreset(d.fixPreset, _buff);
    if (d.stage == '压缩兼容') next = next.copyWith(stripComp: false);
    if (d.stage == 'DNS解析') next = next.copyWith(dnsFast: true);
    if (d.stage == '路由下发') next = next.copyWith(routeMode: 'keep');
    _apply(next, preset: true);
    _setNotice('已套用「${d.stage}」修复：${d.fixPreset} 预设+针对开关，重新拨号试');
  }

  Future<void> _importFile() async {
    try {
      final files = await widget.controller.pickChainConfigurations();
      if (files.isEmpty) return;
      final picked = files.first;
      if (picked.errorCode != null || picked.configuration == null) {
        _setNotice('文件读取失败：${picked.errorCode ?? ''}');
        return;
      }
      setState(() => _ovpn.text = picked.configuration!);
      await _save();
      _setNotice('已导入 ${picked.name}');
    } on Object catch (error) {
      _setNotice('文件导入失败：$error（可改粘贴内容）');
    }
  }

  Future<void> _copyGenerated() async {
    if (_ovpn.text.trim().isEmpty) {
      _setNotice('先粘贴或导入 .ovpn');
      return;
    }
    await Clipboard.setData(
      ClipboardData(text: buildOptimizedOvpn(_ovpn.text, _buff)),
    );
    _setNotice('优化后的 .ovpn 已复制');
  }

  /// 一键拨号：优化配置经链式出口导入并启用；WARP 模式先连 WARP。
  Future<void> _dial() async {
    final raw = _ovpn.text.trim();
    if (raw.isEmpty) {
      _setNotice('先粘贴或导入 .ovpn');
      return;
    }
    setState(() => _busy = true);
    try {
      var ranked = _probes;
      if (_buff.probeFirst && ranked.isEmpty) ranked = await _probe();
      final config = buildOptimizedOvpn(raw, _buff,
          rankedRemotes: ranked.map((p) => p.remote).toList());
      final result = await widget.controller.chainProfile(<String, Object?>{
        'action': 'import',
        'source': ChainSource.openvpnCustom.wire,
        'name': 'ゼロ OpenVPN 出口',
        'configuration': config,
        'username': '',
        'password': '',
        'private_key_password': '',
      });
      final preview = result.preview;
      if (result.error != null || preview == null) {
        _setNotice('OpenVPN 导入失败：${result.error ?? '无预览'}'
            '（需账号密码请到链式出口页补凭据）');
        return;
      }
      final profile = widget.controller.activeProfile;
      final saved = await widget.controller.saveNetwork(
        profile.copyWith(
          killSwitch: _buff.killSwitch,
          chainExit: ChainExitSettings(
            enabled: true,
            source: ChainSource.openvpnCustom,
            profileId: preview.id,
            revision: preview.revision,
          ),
          vpnGate: profile.vpnGate.copyWith(enabled: false),
        ),
        changedFields: <String>['chain_exit', 'vpn_gate', 'kill_switch'],
      );
      if (saved && !widget.controller.snapshot.isConnected) {
        await widget.controller.connectOrDisconnect();
      }
      _setNotice(saved
          ? 'OpenVPN 出口已启用（${_buff.mode == 'warp' ? 'WARP→OpenVPN' : '直连 OpenVPN'}），连接即拨号'
          : '保存失败：${widget.controller.lastError ?? ''}');
    } on Object catch (error) {
      _setNotice('拨号失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
      await _save();
    }
  }

  Widget _switch(String title, String desc, bool value,
      ValueChanged<bool> onChanged) {
    return SwitchListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      subtitle: Text(desc),
      value: value,
      onChanged: onChanged,
    );
  }

  Widget _chips<T>(String title, String desc, List<(T, String)> options,
      T current, ValueChanged<T> onPick) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SizedBox(
                width: 92,
                child: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(title),
                ),
              ),
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: <Widget>[
                    for (final o in options)
                      ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        label: Text(o.$2),
                        selected: current == o.$1,
                        onSelected: (_) => onPick(o.$1),
                      ),
                  ],
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 92, top: 2),
            child: Text(
              desc,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _group(String title, List<Widget> children) {
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: EdgeInsets.zero,
      title: Text(title),
      children: children,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final analysis = _analysis;
    final conflicts = ovpnBuffConflicts(_buff, analysis);
    return SubPage(
      title: 'OpenVPN 优化 · ゼロ',
      backLabel: widget.controller.strings.get('back'),
      subtitle: 'Buff 只叠 OpenVPN：WARP→OpenVPN / 直连 OpenVPN',
      child: !_loaded
          ? const Padding(
              padding: EdgeInsets.all(32),
              child: Center(child: CircularProgressIndicator()),
            )
          : PanelStack(
              children: <Widget>[
                if (_notice != null)
                  ContentGroup(
                    title: '状态',
                    children: <Widget>[
                      ContentSection(
                        padding: RowInsets.row,
                        child: Text(_notice!),
                      ),
                    ],
                  ),
                ContentGroup(
                  title: '走法',
                  hint: '机场前置已删。TCP 配置 WARP 模式写 socks-proxy 1080；'
                      'UDP 靠链式出口引擎承载。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        _chips<String>(
                          '模式',
                          'WARP→OpenVPN：先 WARP 再 OpenVPN 出口；直连：直接拨 OpenVPN。',
                          const <(String, String)>[
                            ('warp', 'WARP→OpenVPN'),
                            ('direct', '直连 OpenVPN'),
                          ],
                          _buff.mode,
                          (v) => _apply(_buff.copyWith(mode: v)),
                        ),
                      ],
                    ),
                  ],
                ),

                ContentGroup(
                  title: 'WARP 端点专项（链式 OpenVPN 命脉）',
                  hint: '扩候选两段式找低延迟（目标 50ms）：第一段 ~110 候选快筛，第二段前 24 名×5 精测：'
                      '延迟/p95/抖动/丢包+QUIC 可达+IPv6，大陆加权评分（速度/稳定/抗封锁）。'
                      '粘性防抖：挑战者须连续 2 次大胜才换，避免反复重连；当前死了立即故障转移。'
                      '按 OpenVPN 服务器记忆最优端点。Plus 池仅 199 段，198 段 Plus 会被引擎拒绝。'
                      '与引擎自动竞速互斥；WARP 已连接时探测走隧道视角，断开测更准。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        Text(
                          '当前端点：${widget.controller.activeProfile.endpointSelection == EndpointSelection.automatic ? '引擎自动竞速' : '${widget.controller.activeProfile.endpointIpv4}:${widget.controller.activeProfile.endpointPort}（自定义）'}'
                          '${widget.controller.snapshot.endpointSource != null ? ' · 来源 ${widget.controller.snapshot.endpointSource}' : ''}',
                          style: theme.textTheme.bodySmall,
                        ),
                        _switch('自动分配+劣化切换',
                            '开：立即选最优，每 5 分钟复测，粘性防抖（连续 2 次大胜才换），当前不可达立即转移；连接中切换需重连。',
                            _warpAuto, _setWarpAuto),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: <Widget>[
                            OutlinedButton.icon(
                              onPressed: _warpProbing ? null : _probeWarp,
                              icon: const Icon(LucideIcons.radar, size: 16),
                              label: Text(_warpProbing ? '探测中…' : '探测 WARP 节点'),
                            ),
                            FilledButton.icon(
                              onPressed: _warpProbing ? null : () => _applyWarpBest(),
                              icon: const Icon(LucideIcons.zap, size: 16),
                              label: const Text('分配最优'),
                            ),
                            OutlinedButton(
                              onPressed: _warpBackToAuto,
                              child: const Text('恢复引擎自动'),
                            ),
                          ],
                        ),
                        if (_warpProbes.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 8),
                          Text(
                            '故障转移名单（按序顶上）：'
                            '${warpFailoverList(_warpProbes).map((p) => p.candidate.key).join(' → ')}',
                            style: theme.textTheme.bodySmall,
                          ),
                          Text(
                            '点节点手动选择。国家为 ipinfo 注册地（anycast 仅供参考，'
                            '实际机房以连上后出口为准）；选日本 OpenVPN 时优先同国家组。',
                            style: theme.textTheme.bodySmall,
                          ),
                          for (final (title, group) in <(String, List<WarpEndpointProbe>)>[
                            ('H3 分组（QUIC，.1/.2）', warpH2H3Groups(_warpProbes).h3),
                            ('H2 分组（TCP）', warpH2H3Groups(_warpProbes).h2),
                          ]) ...<Widget>[
                            if (group.isNotEmpty) ...<Widget>[
                              Padding(
                                padding: const EdgeInsets.only(top: 10, bottom: 4),
                                child: Text('$title · ${group.length} 个',
                                    style: theme.textTheme.titleSmall),
                              ),
                              for (final entry in warpCountryGroups(
                                      _warpShowAll ? group : group.take(12).toList(),
                                      _warpCountry)
                                  .entries) ...<Widget>[
                                Text('🌐 ${entry.key}',
                                    style: theme.textTheme.bodySmall?.copyWith(
                                        color: theme.colorScheme.primary)),
                                for (final probe in entry.value)
                                  ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    leading: Icon(
                                      (probe.minMs ?? 9999) <= _warpBuff.targetMs
                                          ? LucideIcons.zap
                                          : LucideIcons.circle,
                                      size: 16,
                                    ),
                                    title: Text(
                                      '${probe.label}'
                                      '${probe.candidate.key == _warpProbes.first.candidate.key ? ' ★最优' : ''}'
                                      '${probe.candidate.ipv4 == widget.controller.activeProfile.endpointIpv4 && probe.candidate.port == widget.controller.activeProfile.endpointPort ? ' ●当前' : ''}'
                                      '${(probe.minMs ?? 9999) <= _warpBuff.targetMs ? ' ⚡≤${_warpBuff.targetMs}ms' : ''}',
                                    ),
                                    subtitle: Text(
                                        '延迟 ${probe.avgMs ?? '-'}ms（最低 ${probe.minMs ?? '-'}）· '
                                        '抖动 ${probe.jitterMs}ms · 丢包 ${probe.lossPercent}% · '
                                        '分 ${warpBuffScore(probe, _ovpnBestMs, _warpBuff, china: _china, country: _warpCountry[probe.candidate.key] ?? '').round()}'),
                                    trailing: const Icon(LucideIcons.chevronRight, size: 16),
                                    onTap: () => _applyWarpCandidate(probe),
                                  ),
                              ],
                            ],
                          ],
                          if (_warpProbes.length > 24)
                            TextButton(
                              onPressed: () =>
                                  setState(() => _warpShowAll = !_warpShowAll),
                              child: Text(_warpShowAll
                                  ? '收起'
                                  : '显示全部 ${_warpProbes.length} 个节点'),
                            ),
                        ],
                        if (_warpMemory.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 8),
                          Text(
                            '按服务器记忆：${_warpMemory.entries.map((e) => '${e.key}→${e.value}').join('；')}',
                            style: theme.textTheme.bodySmall,
                          ),
                        ],
                        if (_warpHistory.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 4),
                          Text(
                            '切换历史：${_warpHistory.take(5).map((e) => '${e.endpointKey}(${e.reason})').join(' · ')}',
                            style: theme.textTheme.bodySmall,
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
                ContentGroup(
                  title: 'WARP Buff（可与 TCP/UDP Buff 同时叠加）',
                  hint: 'WARP Buff 管端点筛选/偏好，TCP/UDP Buff 管 OpenVPN 参数，'
                      '两套独立同时生效，互不覆盖。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        Wrap(
                          spacing: 6, runSpacing: 6,
                          children: <Widget>[
                            for (final preset in warpBuffPresets)
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: Text(preset.$2),
                                selected: _warpBuff.preset == preset.$1,
                                onSelected: preset.$1 == 'custom'
                                    ? null
                                    : (_) => _applyWarpBuff(
                                        warpBuffPreset(preset.$1, _warpBuff),
                                        preset: true),
                              ),
                          ],
                        ),
                        _switch('50ms 狩猎（扩候选两段式）',
                            '扩到 ~110 候选快筛+前24精测找低延迟；达不到如实显示最优。',
                            _warpBuff.lowLatencyHunt,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(lowLatencyHunt: v))),
                        _chips<int>('目标延迟', '达标节点 ⚡ 高亮并大加分。',
                            const <(int, String)>[(30, '30ms'), (50, '50ms'), (80, '80ms'), (120, '120ms')],
                            _warpBuff.targetMs,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(targetMs: v))),
                        _switch('偏好 H3/QUIC', 'QUIC 通的 H3 节点加分；与偏好 H2 互斥。',
                            _warpBuff.preferH3,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(preferH3: v, preferH2: v ? false : _warpBuff.preferH2))),
                        _switch('偏好 H2/TCP', '大陆抗封锁：H2 节点优先；与偏好 H3 互斥。',
                            _warpBuff.preferH2,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(preferH2: v, preferH3: v ? false : _warpBuff.preferH3))),
                        _switch('443 端口优先', '备用端口只作保命，443 优先。',
                            _warpBuff.prefer443,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(prefer443: v))),
                        _switch('IPv6 优先', 'IPv6 可达节点额外加分。',
                            _warpBuff.ipv6Prefer,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(ipv6Prefer: v))),
                        _chips<String>('同国家筛选',
                            '连日本 OpenVPN 选日本等；anycast 注册地仅供参考，筛完 0 个如实提示。',
                            const <(String, String)>[('', '不限'), ('日本', '日本'), ('香港', '香港'), ('台湾', '台湾'), ('新加坡', '新加坡'), ('美国', '美国')],
                            _warpBuff.sameCountry,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(sameCountry: v))),
                        _switch('抖动守护', '抖动大的节点重罚，稳优先。',
                            _warpBuff.jitterGuard,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(jitterGuard: v))),
                        _switch('丢包守护', '丢包节点重罚。',
                            _warpBuff.lossGuard,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(lossGuard: v))),
                        _switch('粘性防抖', '不轻易换端点，避免链式反复重连。',
                            _warpBuff.sticky,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(sticky: v))),
                        _switch('故障转移', '当前端点死了按名单自动顶上。',
                            _warpBuff.failover,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(failover: v))),
                        _switch('缓存探测结果', '打开页面秒显上次结果，不用等探测。',
                            _warpBuff.cacheResults,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(cacheResults: v))),
                        _chips<int>('并行探测', '并发越高越快，过高可能被限速误判。',
                            const <(int, String)>[(16, '16'), (32, '32'), (48, '48')],
                            _warpBuff.parallel,
                            (v) => _applyWarpBuff(_warpBuff.copyWith(parallel: v))),
                        for (final c in warpBuffConflicts(_warpBuff))
                          Text('⚠ $c', style: theme.textTheme.bodySmall),
                      ],
                    ),
                  ],
                ),
                ContentGroup(
                  title: 'OpenVPN 配置',
                  hint: '粘贴或导入 .ovpn；只用配置已公开的 remote/端口/协议，没公开的不猜。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        TextField(
                          controller: _ovpn,
                          maxLines: 6,
                          minLines: 3,
                          decoration: const InputDecoration(
                            hintText: '粘贴 .ovpn 内容…',
                            border: OutlineInputBorder(),
                          ),
                          onChanged: (_) {
                            setState(() {});
                            unawaited(_save());
                          },
                        ),
                        const SizedBox(height: 8),
                        if (analysis != null)
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: <Widget>[
                              for (final r in analysis.remotes)
                                Chip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text(r.label),
                                ),
                              if (analysis.hasTlsCrypt)
                                const Chip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text('tls-crypt 保留'),
                                ),
                              if (analysis.hasTlsAuth)
                                const Chip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text('tls-auth 保留'),
                                ),
                              if (analysis.needsAuth)
                                const Chip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text('需账号密码'),
                                ),
                            ],
                          ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: <Widget>[
                            OutlinedButton.icon(
                              onPressed: _busy ? null : _importFile,
                              icon: const Icon(LucideIcons.fileUp, size: 16),
                              label: const Text('导入 .ovpn 文件'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _busy ? null : _copyGenerated,
                              icon: const Icon(LucideIcons.copy, size: 16),
                              label: const Text('复制优化配置'),
                            ),
                            FilledButton.icon(
                              onPressed: _busy ? null : _dial,
                              icon: const Icon(LucideIcons.play, size: 16),
                              label: Text(_busy ? '拨号中…' : '一键拨号'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
                ContentGroup(
                  title: '连接前探测（治连接率低）',
                  hint: 'TCP 连接计时 / UDP hard-reset 探测每个已公开 remote，'
                      '按可达+延迟排序，拨号按名次快切。tls-crypt 无响应=不确定不误判。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: <Widget>[
                            OutlinedButton.icon(
                              onPressed: _probing ? null : _probe,
                              icon: const Icon(LucideIcons.radar, size: 16),
                              label: Text(_probing ? '探测中…' : '探测全部 remote'),
                            ),
                            if (_probes.isNotEmpty && analysis != null)
                              OutlinedButton.icon(
                                onPressed: () {
                                  final (mtu, _) = suggestMtu(_probes, analysis);
                                  _apply(_buff.copyWith(mtu: mtu, mssfix: true));
                                  _setNotice('已按探测建议 tun-mtu=$mtu');
                                },
                                icon: const Icon(LucideIcons.gauge, size: 16),
                                label: const Text('套用 MTU 建议'),
                              ),
                          ],
                        ),
                        if (_probes.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 8),
                          for (var i = 0; i < _probes.length; i++)
                            Text(
                              '${i + 1}. ${_probes[i].label} · '
                              '${_probes[i].reachable == true ? '${_probes[i].latencyMs}ms' : _probes[i].reachable == null ? '不确定' : '不可达'}'
                              '${_probes[i].dnsMs != null ? ' · DNS ${_probes[i].dnsMs}ms' : ''}'
                              ' · ${_probes[i].detail}',
                              style: theme.textTheme.bodySmall,
                            ),
                          if (analysis != null) ...<Widget>[
                            const SizedBox(height: 6),
                            Text(
                              '建议：${probeRecommendation(_probes, analysis)}\n'
                              'MTU：${suggestMtu(_probes, analysis).$2}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.primary,
                              ),
                            ),
                          ],
                        ],
                      ],
                    ),
                  ],
                ),
                ContentGroup(
                  title: '失败诊断',
                  hint: '粘贴 OpenVPN 日志最后 30 行，分类失败阶段并一键套修复。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        TextField(
                          controller: _log,
                          maxLines: 4,
                          minLines: 2,
                          decoration: const InputDecoration(
                            hintText: '粘贴日志…',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          children: <Widget>[
                            OutlinedButton.icon(
                              onPressed: _diagnose,
                              icon: const Icon(LucideIcons.stethoscope, size: 16),
                              label: const Text('诊断'),
                            ),
                            if (_diagnosis != null)
                              FilledButton.icon(
                                onPressed: _applyDiagnosisFix,
                                icon: const Icon(LucideIcons.wrench, size: 16),
                                label: const Text('一键修复'),
                              ),
                          ],
                        ),
                        if (_diagnosis != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              '阶段：${_diagnosis!.stage}\n原因：${_diagnosis!.cause}\n处理：${_diagnosis!.advice}',
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
                ContentGroup(
                  title: '保障 Buff（OpenVPN）',
                  hint: '每个开关写清作用与冲突；互斥项单选，冲突生成时自动跳过。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: <Widget>[
                            for (final p in ovpnBuffPresets)
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: Text(p.$2),
                                selected: _buff.preset == p.$1,
                                onSelected: p.$1 == 'custom'
                                    ? null
                                    : (_) => _apply(
                                        ovpnBuffPreset(p.$1, _buff),
                                        preset: true,
                                      ),
                              ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            ovpnBuffPresets
                                .firstWhere(
                                  (p) => p.$1 == _buff.preset,
                                  orElse: () => ovpnBuffPresets.first,
                                )
                                .$3,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        _group('传输与缓冲', <Widget>[
                          _chips<String>(
                            '协议偏好',
                            '仅配置同时公开 TCP+UDP 时重排 remote；没公开的不猜。',
                            const <(String, String)>[
                              ('auto', '自动'),
                              ('tcp', '优先 TCP'),
                              ('udp', '优先 UDP'),
                            ],
                            _buff.preferProto,
                            (v) => _apply(_buff.copyWith(preferProto: v)),
                          ),
                          _switch('拨号前探测排序',
                              '先探测 remote 可达/延迟，拨号按名次试；与 remote-random 冲突（排序优先）。',
                              _buff.probeFirst,
                              (v) => _apply(_buff.copyWith(probeFirst: v))),
                          _chips<String>(
                            '拨号策略',
                            '探测排序=短超时快切下一个；顺序=按配置顺序；随机=remote-random。',
                            const <(String, String)>[
                              ('ranked', '探测排序'),
                              ('sequential', '顺序'),
                              ('random', '随机'),
                            ],
                            _buff.dialStrategy,
                            (v) => _apply(_buff.copyWith(dialStrategy: v)),
                          ),
                          _chips<int>(
                            '缓冲',
                            'sndbuf/rcvbuf：大缓冲抗高带宽时延积丢包，过大占内存。',
                            const <(int, String)>[
                              (256, '256K'),
                              (512, '512K'),
                              (1024, '1M'),
                              (2048, '2M'),
                              (4096, '4M极限'),
                            ],
                            _buff.bufKb,
                            (v) => _apply(_buff.copyWith(bufKb: v)),
                          ),
                          _chips<int>(
                            'tun-mtu',
                            '小 MTU+mssfix 防外层分片（UDP 被墙/丢包重灾区）；不写 fragment（与 DCO 冲突）。',
                            const <(int, String)>[
                              (0, '不写'),
                              (1400, '1400'),
                              (1360, '1360'),
                              (1280, '1280'),
                              (1200, '1200'),
                            ],
                            _buff.mtu,
                            (v) => _apply(_buff.copyWith(mtu: v)),
                          ),
                          _switch('mssfix', '钳制 TCP MSS 避免分片黑洞。', _buff.mssfix,
                              (v) => _apply(_buff.copyWith(mssfix: v))),
                          _switch('tcp-nodelay', 'TCP 关 Nagle 降延迟；UDP 配置自动跳过。',
                              _buff.tcpNoDelay,
                              (v) => _apply(_buff.copyWith(tcpNoDelay: v))),
                          _switch('fast-io 注释', '减少系统调用；Windows 不支持，只写注释。',
                              _buff.fastIo,
                              (v) => _apply(_buff.copyWith(fastIo: v))),
                          _chips<String>(
                            'DCO',
                            '内核数据通道加速；关掉兼容旧配置但吞吐降。与 fragment/comp 冲突。',
                            const <(String, String)>[
                              ('auto', '自动开'),
                              ('off', '关闭'),
                            ],
                            _buff.dco,
                            (v) => _apply(_buff.copyWith(dco: v)),
                          ),
                        ]),
                        _group('保活与重连', <Widget>[
                          _chips<String>(
                            '保活',
                            'keepalive=ping+ping-restart：激进早发现断线，费电费流量。',
                            const <(String, String)>[
                              ('off', '省电'),
                              ('normal', '正常'),
                              ('aggressive', '激进'),
                            ],
                            _buff.keepalive,
                            (v) => _apply(_buff.copyWith(keepalive: v)),
                          ),
                          _chips<String>(
                            '重连',
                            'connect-retry/resolv-retry 节奏与次数。',
                            const <(String, String)>[
                              ('off', '不重试'),
                              ('normal', '正常'),
                              ('aggressive', '激进'),
                            ],
                            _buff.reconnect,
                            (v) => _apply(_buff.copyWith(reconnect: v)),
                          ),
                          _switch('remote 随机', '多 remote 随机顺序分散负载；单 remote 不生效。',
                              _buff.remoteRandom,
                              (v) => _apply(_buff.copyWith(remoteRandom: v))),
                          _switch('看门狗 ping',
                              'ping/ping-restart 早发现死隧道触发重连；覆盖省电保活。',
                              _buff.watchdog,
                              (v) => _apply(_buff.copyWith(watchdog: v))),
                          _switch('explicit-exit-notify', 'UDP 断开时通知服务器即时释放；TCP 跳过。',
                              _buff.explicitExit,
                              (v) => _apply(_buff.copyWith(explicitExit: v))),
                          _switch('replay-window', '抗重放窗口 256/60，UDP 防重放攻击。',
                              _buff.replay,
                              (v) => _apply(_buff.copyWith(replay: v))),
                          _switch('persist', '重连保留 TUN 与密钥，少掉线少重协商。',
                              _buff.persist,
                              (v) => _apply(_buff.copyWith(persist: v))),
                          _switch('auth-retry', '认证失败自动重试不弹窗卡死。',
                              _buff.authRetry,
                              (v) => _apply(_buff.copyWith(authRetry: v))),
                          _chips<int>(
                            'server-poll',
                            '服务器无响应多久判死切换 remote；0 不写。',
                            const <(int, String)>[
                              (0, '不写'),
                              (5, '5s'),
                              (10, '10s'),
                              (20, '20s'),
                            ],
                            _buff.serverPoll,
                            (v) => _apply(_buff.copyWith(serverPoll: v)),
                          ),
                          _chips<int>(
                            'connect-timeout',
                            '单次连接超时。',
                            const <(int, String)>[
                              (5, '5s极限'),
                              (10, '10s'),
                              (30, '30s'),
                              (60, '60s'),
                            ],
                            _buff.connectTimeout,
                            (v) => _apply(_buff.copyWith(connectTimeout: v)),
                          ),
                          _chips<int>(
                            'hand-window',
                            '握手窗口；小于 connect-timeout 会提醒冲突。',
                            const <(int, String)>[
                              (30, '30s'),
                              (60, '60s'),
                              (120, '120s'),
                            ],
                            _buff.handWindow,
                            (v) => _apply(_buff.copyWith(handWindow: v)),
                          ),
                          _chips<int>(
                            'inactive',
                            '空闲多久自动断开；与关保活同开易误断。0 不写。',
                            const <(int, String)>[
                              (0, '不写'),
                              (300, '5分'),
                              (600, '10分'),
                            ],
                            _buff.inactiveSec,
                            (v) => _apply(_buff.copyWith(inactiveSec: v)),
                          ),
                        ]),
                        _group('加密与兼容', <Widget>[
                          _chips<int>(
                            'reneg-sec',
                            '密钥重协商间隔；0 不断更稳，3600 更安全。',
                            const <(int, String)>[
                              (-1, '默认'),
                              (0, '不断'),
                              (3600, '1小时'),
                            ],
                            _buff.reneg,
                            (v) => _apply(_buff.copyWith(reneg: v)),
                          ),
                          _chips<int>(
                            'tran-window',
                            '旧密钥过渡窗口，配合 reneg 防重协商掉线。',
                            const <(int, String)>[
                              (120, '120s'),
                              (3600, '3600s'),
                            ],
                            _buff.tranWindow,
                            (v) => _apply(_buff.copyWith(tranWindow: v)),
                          ),
                          _switch('cipher 协商', '保留原 cipher 作 fallback 并允许协商更强算法；tls-crypt/tls-auth 永远原样保留。',
                              _buff.cipherNegotiate,
                              (v) => _apply(_buff.copyWith(cipherNegotiate: v))),
                          _chips<String>(
                            '加密偏好',
                            'AES-GCM 有硬件加速最快；ChaCha20 适合无 AES 加速设备；服务器不支持自动回退。',
                            const <(String, String)>[
                              ('negotiate', '自动协商'),
                              ('aesgcm', 'AES-GCM'),
                              ('chacha', 'ChaCha20'),
                              ('keep', '跟随配置'),
                            ],
                            _buff.cipherPref,
                            (v) => _apply(_buff.copyWith(cipherPref: v)),
                          ),
                          _switch('去压缩', '移除 comp-lzo/compress（VORACLE+DCO 冲突）；服务器强制压缩时关掉。',
                              _buff.stripComp,
                              (v) => _apply(_buff.copyWith(stripComp: v))),
                        ]),
                        _group('路由与防泄漏', <Widget>[
                          _switch('快速 DNS',
                              'dhcp-option 1.1.1.1/8.8.8.8 覆盖服务器下发；内网域名异常时关。',
                              _buff.dnsFast,
                              (v) => _apply(_buff.copyWith(dnsFast: v))),
                          _switch('DNS 防泄漏', '写 block-outside-dns 注释（Windows 取消注释生效）。',
                              _buff.dnsLeak,
                              (v) => _apply(_buff.copyWith(dnsLeak: v))),
                          _chips<String>(
                            '路由',
                            'redirect-gateway 全流量走隧道；与 route-nopull 冲突自动跳过。',
                            const <(String, String)>[
                              ('keep', '跟随配置'),
                              ('redirect', '全流量'),
                            ],
                            _buff.routeMode,
                            (v) => _apply(_buff.copyWith(routeMode: v)),
                          ),
                          _chips<String>(
                            'IPv6',
                            '阻断=忽略服务器下发 IPv6 路由，防 v6 泄漏。',
                            const <(String, String)>[
                              ('keep', '跟随配置'),
                              ('block', '阻断'),
                            ],
                            _buff.ipv6Mode,
                            (v) => _apply(_buff.copyWith(ipv6Mode: v)),
                          ),
                          _switch('Kill Switch', '隧道断开阻断流量防泄漏，拨号时同步到配置。',
                              _buff.killSwitch,
                              (v) => _apply(_buff.copyWith(killSwitch: v))),
                          _switch('nobind', '不绑定本地端口，避开端口占用；与固定端口冲突。',
                              _buff.nobind,
                              (v) => _apply(_buff.copyWith(nobind: v))),
                          _switch('float', '允许服务器换源地址（NAT 漂移）；与固定端口不建议同开。',
                              _buff.float,
                              (v) => _apply(_buff.copyWith(float: v))),
                          _chips<int>(
                            '本地端口',
                            '固定 lport；nobind 开时被忽略并提醒。',
                            const <(int, String)>[
                              (0, '不绑定'),
                              (1194, '1194'),
                              (53, '53'),
                            ],
                            _buff.localPort,
                            (v) => _apply(_buff.copyWith(localPort: v)),
                          ),
                          _chips<int>(
                            '日志 verb',
                            '排障调高，日常 3 即可。',
                            const <(int, String)>[
                              (1, '1'),
                              (3, '3'),
                              (4, '4'),
                            ],
                            _buff.verb,
                            (v) => _apply(_buff.copyWith(verb: v)),
                          ),
                        ]),
                        _group('TCP/UDP 叠加 Buff（v1.8，可与 WARP Buff 同开）', <Widget>[
                          _switch('UDP 快重连', 'server-poll 3 早判死快切；只对 UDP。',
                              _buff.udpFastReconnect,
                              (v) => _apply(_buff.copyWith(udpFastReconnect: v))),
                          _switch('TCP 快故障转移', 'connect-timeout 收紧到 8s 快切下一个；只对 TCP。',
                              _buff.tcpFastFailover,
                              (v) => _apply(_buff.copyWith(tcpFastFailover: v))),
                          _chips<int>('tcp-queue-limit', 'TCP 输出队列上限，抗突发丢包；UDP 跳过。',
                              const <(int, String)>[(0, '不写'), (64, '64'), (256, '256'), (1024, '1024')],
                              _buff.tcpQueueLimit,
                              (v) => _apply(_buff.copyWith(tcpQueueLimit: v))),
                          _chips<String>('mtu-disc', 'PMTU 发现（Linux）；yes 探路径 MTU 防分片。',
                              const <(String, String)>[('keep', '跟随'), ('yes', 'yes'), ('maybe', 'maybe'), ('no', 'no')],
                              _buff.mtuDisc,
                              (v) => _apply(_buff.copyWith(mtuDisc: v))),
                          _switch('mute-replay-warnings', 'UDP 重放警告静默，减日志 CPU。',
                              _buff.muteReplayWarnings,
                              (v) => _apply(_buff.copyWith(muteReplayWarnings: v))),
                          _switch('allow-compression no', '禁压缩攻击面；与去压缩同开，服务器强制压缩时都关。',
                              _buff.allowCompressionNo,
                              (v) => _apply(_buff.copyWith(allowCompressionNo: v))),
                          _chips<String>('tls-version-min', '最低 TLS 版本；1.3 老服务器可能握手失败。',
                              const <(String, String)>[('keep', '跟随'), ('1.2', '1.2'), ('1.3', '1.3')],
                              _buff.tlsVersionMin,
                              (v) => _apply(_buff.copyWith(tlsVersionMin: v))),
                          _switch('single-session', '单会话防多开互踢。',
                              _buff.singleSession,
                              (v) => _apply(_buff.copyWith(singleSession: v))),
                          _switch('auth-nocache', '不缓存密码更安全；断线重连可能要重输。',
                              _buff.authNocache,
                              (v) => _apply(_buff.copyWith(authNocache: v))),
                          _chips<String>('remap-usr1', '信号重映射，断线处理方式。',
                              const <(String, String)>[('keep', '跟随'), ('SIGTERM', 'SIGTERM'), ('SIGHUP', 'SIGHUP')],
                              _buff.remapUsr1,
                              (v) => _apply(_buff.copyWith(remapUsr1: v))),
                          _chips<int>('route-delay', '路由下发延迟秒，慢设备防路由失败。',
                              const <(int, String)>[(0, '不写'), (2, '2s'), (5, '5s')],
                              _buff.routeDelay,
                              (v) => _apply(_buff.copyWith(routeDelay: v))),
                          _switch('ignore-unknown-option', '忽略未知指令，兼容新版配置。',
                              _buff.ignoreUnknown,
                              (v) => _apply(_buff.copyWith(ignoreUnknown: v))),
                          _switch('mlock', '锁内存防密钥进 swap；需权限，失败关掉。',
                              _buff.mlock,
                              (v) => _apply(_buff.copyWith(mlock: v))),
                          _chips<int>('nice', '进程优先级；负值需权限，日常 0。',
                              const <(int, String)>[(0, '0'), (-5, '-5极限'), (5, '5省电')],
                              _buff.nice,
                              (v) => _apply(_buff.copyWith(nice: v))),
                        ]),
                        _group('极限清单（客户端拉满）', <Widget>[
                          for (final item in extremeChecklist(_buff))
                            ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(
                                item.done
                                    ? LucideIcons.circleCheck
                                    : LucideIcons.circle,
                                size: 16,
                              ),
                              title: Text(item.name),
                              subtitle: Text(item.detail),
                            ),
                          _switch('WARP 竞速+端点优选',
                              'H3/H2 自动竞速+端点自动分配劣化切换；与大陆专项 HTTP/2 固定冲突，二选一。',
                              _buff.warpRace,
                              (v) => _apply(_buff.copyWith(warpRace: v))),
                          _switch('DNS 竞速', '多解析器并行先回者胜；内网域名异常时关。',
                              _buff.dnsRace,
                              (v) => _apply(_buff.copyWith(dnsRace: v))),
                          _switch('WakeLock', '防休眠杀隧道；持续费电发热，不用关掉。',
                              _buff.wakeLock,
                              (v) => _apply(_buff.copyWith(wakeLock: v))),
                          _switch('电池豁免提示', '套极限预设时弹系统豁免申请，防杀前台服务。',
                              _buff.batteryPrompt,
                              (v) => _apply(_buff.copyWith(batteryPrompt: v))),
                          _switch('分应用减负', '提醒去设置-分应用代理只放需要的 App，减隧道负载。',
                              _buff.perAppReduce,
                              (v) => _apply(_buff.copyWith(perAppReduce: v))),
                          _switch('关嗅探/低日志', 'verb 1 减 CPU；排障时关掉调高日志。',
                              _buff.sniffOff,
                              (v) => _apply(_buff.copyWith(
                                  sniffOff: v, verb: v ? 1 : 3))),
                          _chips<int>(
                            'replay-window',
                            'UDP 抗重放窗口；1024 极限，256 默认。',
                            const <(int, String)>[(256, '256'), (1024, '1024极限')],
                            _buff.replayWindow,
                            (v) => _apply(_buff.copyWith(replayWindow: v)),
                          ),
                          _chips<int>(
                            'route-metric',
                            '隧道路由优先级；1 最高，0 不写。',
                            const <(int, String)>[(0, '不写'), (1, '1极限')],
                            _buff.routeMetric,
                            (v) => _apply(_buff.copyWith(routeMetric: v)),
                          ),
                        ]),
                        if (conflicts.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              conflicts.map((c) => '⚠ $c').join('\n'),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.error,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
    );
  }
}
