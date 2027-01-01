import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_models.dart';
import '../models/auto_try_sequence.dart';
import '../models/chain_exit_models.dart';
import '../models/openvpn_buff.dart';
import '../models/warp_endpoint_auto.dart';
import '../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/warp_node_list_section.dart';

/// OpenVPN 优化 · ゼロ：Buff 只给 OpenVPN 出口叠，不再有机场前置代理。
/// 两种走法：WARP→OpenVPN 链式出口 / 直连 OpenVPN。
/// 只用 .ovpn 已公开的 remote/端口/协议，没公开的绝不猜。
class OpenVpnBuffScreen extends StatefulWidget {
  const OpenVpnBuffScreen({
    required this.controller,
    this.initialTab = 0,
    this.embeddedConfig = false,
    super.key,
  });
  final AppController controller;

  /// 配置页内嵌模式：只渲染预览顺序的自动尝试卡 + WARP 节点列表本体
  /// （筛选/9 种排列/达标四国分组）+ 端点卡，复用本状态机的探测、
  /// 自动尝试、手动选择与持久化，不在配置页另写一份。内嵌时不启动
  /// 后台持续猎取，避免与 Buff 页实例双跑；手动探测照常。
  final bool embeddedConfig;

  /// 0 = WARP调试，1 = Open调试 (settings/profiles entries deep-link here).
  final int initialTab;
  @override
  State<OpenVpnBuffScreen> createState() => _OpenVpnBuffScreenState();
}

const String _kBuff = 'zero_ovpn_buff';
const Duration _dnsTimeout = Duration(seconds: 4);
const Duration _tcpProbeTimeout = Duration(seconds: 3);
const Duration _udpProbeTimeout = Duration(milliseconds: 1400);
const Duration _warpWatchInterval = Duration(minutes: 2);
const int _warpProbeSamples = 5;
const String _kWarpMemory = 'zero_warp_endpoint_memory';
const String _kWarpHistory = 'zero_warp_endpoint_history';
const String _kOvpn = 'zero_ovpn_text';
const String _kWarpBuff = 'zero_warp_buff';
const String _kWarpProbeCache = 'zero_warp_probe_cache';
const String _kWarpSpeedCache = 'zero_warp_speed_cache';
const String _kWarpBestJapan = 'zero_warp_best_japan';
const String _kWarpV19 = 'zero_warp_v19_migrated';
const String _kWarpV20 = 'zero_warp_v20_migrated';
const String _kAutoTryWinners = 'zero_auto_try_winners_v250';
const String _kWarpDisplaySort = 'zero_warp_display_sort';

class _OpenVpnBuffScreenState extends State<OpenVpnBuffScreen> {
  final TextEditingController _ovpn = TextEditingController();
  OvpnBuffSettings _buff = const OvpnBuffSettings();
  late int _tab = widget.initialTab == 1 ? 1 : 0;
  bool _loaded = false;
  bool _busy = false;
  bool _probing = false;
  /// Status line, isolated so timer-driven notices (watchdog, continuous
  /// hunt) rebuild only the status section, not this whole long page.
  final ValueNotifier<String?> _notice = ValueNotifier<String?>(null);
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
  Map<String, String> _warpCountry = <String, String>{}; // key->trace colo
  bool _warpShowOthers = false;
  // v2.6 探测后排列：纯展示排序，持久化独立 key，不触发 Buff 副作用。
  WarpDisplaySort _warpSort = WarpDisplaySort.latency;
  // 分组展开态：默认只展开达标区，不拥挤；点标题展开/收起。
  final Set<String> _warpExpandedGroups = <String>{'qualified'};
  /// Probe rows shown per country group; "显示更多" adds one page to
  /// every group instead of building hundreds of ListTiles in one
  /// Column in a single frame.
  int _warpVisiblePerGroup = 12;
  Map<String, WarpSpeedResult> _warpSpeed = <String, WarpSpeedResult>{};
  bool _speedTesting = false;
  String? _speedLive;
  bool _standaloneBusy = false;
  Timer? _watchdogTimer;
  bool _expectConnected = false;
  int _watchdogBad = 0;
  bool _watchdogBusy = false;
  DateTime? _watchdogCooldownUntil;
  int _watchdogActions = 0;
  Timer? _huntTimer;
  bool _huntBusy = false;
  // v2.5 猎取阶段进度 + 取消：取消只停本轮新任务（在飞候选测完），
  // 部分结果展示但不写缓存、不覆盖最佳节点记录。
  WarpHuntProgress? _huntProgress;
  bool _warpHuntCancel = false;
  bool _warpHuntSilent = false;
  // v2.5.0 自动尝试：对冲探测竞速 + 引擎真连失败自动换方法，
  // 胜出按网络指纹+服务器记忆；用户断开/取消立即停，不背后重连。
  AutoTryState _autoTry = const AutoTryState();
  AutoTryCancelToken? _autoTryToken;
  AutoTryWinnerStore _autoTryWinners = AutoTryWinnerStore();
  String _networkFingerprint = 'unknown-network';
  bool _autoTrySelfDisconnect = false;

  void _cancelWarpHunt() {
    if (!_warpProbing || _warpHuntSilent) return;
    setState(() => _warpHuntCancel = true);
    _setNotice('正在取消探测…在飞候选测完即停，已精测结果保留展示、不写缓存。');
  }
  int? _watchdogLastAvgMs;
  int _watchdogLastJitterMs = 0;
  int _watchdogLastLossPercent = 0;

  // Memoised parse: build and every Buff toggle read [_analysis], and
  // re-parsing the pasted .ovpn each time is wasted work.
  String? _analysisText;
  OvpnAnalysis? _analysisCache;
  OvpnAnalysis? get _analysis {
    final text = _ovpn.text;
    if (_analysisText != text) {
      _analysisText = text;
      _analysisCache = text.trim().isEmpty ? null : analyzeOvpn(text);
    }
    return _analysisCache;
  }

  /// 用户在别处断开（非自动尝试自己断的）→ 立即取消序列，
  /// 绝不把用户断开当失败再自动重连。
  String? _embeddedSignature;

  void _onControllerChanged() {
    // 内嵌配置页：端点/传输/连接态变化时刷新 ●当前 与端点卡，
    // 流量 tick 不触发（签名只含这几项）。
    if (widget.embeddedConfig && mounted) {
      final profile = widget.controller.activeProfile;
      final signature =
          '${profile.endpointSelection}/${profile.endpointIpv4}/'
          '${profile.endpointIpv6}/${profile.endpointPort}/'
          '${profile.transport}/${widget.controller.snapshot.phase}';
      if (signature != _embeddedSignature) {
        _embeddedSignature = signature;
        setState(() {});
      }
    }
    if (!_autoTry.running || _autoTrySelfDisconnect) return;
    if (widget.controller.snapshot.phase ==
        ConnectionPhase.disconnecting) {
      _autoTryToken?.cancel();
    }
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _autoTryToken?.cancel();
    widget.controller.removeListener(_onControllerChanged);
    _warpWatch?.cancel();
    _watchdogTimer?.cancel();
    _huntTimer?.cancel();
    _notice.dispose();
    _ovpn.dispose();
    _log.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    // Disposed while loading: touching _ovpn (disposed controller) throws,
    // and starting the hunt timer would leak it past dispose().
    if (!mounted) return;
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
    _warpSort = warpDisplaySortFromName(prefs.getString(_kWarpDisplaySort));
    _autoTryWinners =
        AutoTryWinnerStore.decode(prefs.getString(_kAutoTryWinners));
    unawaited(_refreshNetworkFingerprint());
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
        final byKey = <String, WarpEndpointCandidate>{
          for (final c in warpEndpointCandidatesExpanded()) c.key: c,
        };
        // 缓存带时间戳+TTL：过期/旧格式无时间戳直接丢弃，机房 colo
        // 同样只认新鲜缓存，不拿旧落点冒充当前。
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final fresh = cache.whereType<Map>().where((m) =>
            warpCacheFresh((m['at'] as num?)?.toInt(), nowMs));
        // Corrupt cache entries must not duplicate rows, invent a colo,
        // or carry impossible samples into ranking/qualification.
        final seenKeys = <String>{};
        _warpProbes = fresh.map((m) {
          final c = byKey[m['key']];
          if (c == null || !seenKeys.add(c.key)) return null;
          final samples = (m['samples'] as List? ?? const [])
              .whereType<num>()
              .map((e) => e.toInt())
              .where((ms) => ms >= 0 && ms <= 10000)
              .take(20)
              .toList();
          final attempts = (m['attempts'] as num?)?.toInt() ?? samples.length;
          final v6 = (m['v6'] as num?)?.toInt();
          return WarpEndpointProbe(
            candidate: c,
            samplesMs: samples,
            attempts: attempts < samples.length ? samples.length : attempts,
            udpResponded: m['udp'] is bool ? m['udp'] as bool : null,
            ipv6Ms: v6 != null && v6 >= 0 && v6 <= 10000 ? v6 : null,
            // masqueVerified 永不从 Dart 缓存恢复：Dart 探测没做过
            // MASQUE 握手，缓存里就算有该字段也不认，徽标保持未验证。
            probedViaTunnel: m['tun'] == true,
          );
        }).whereType<WarpEndpointProbe>().toList();
        _warpCountry = <String, String>{
          for (final m in fresh)
            if (m['key'] is String &&
                m['colo'] is String &&
                RegExp(r'^[A-Z]{3}$').hasMatch(m['colo'] as String) &&
                seenKeys.contains(m['key']))
              m['key'] as String: m['colo'] as String,
        };
      }
    } on Object {}
    try {
      final sp = jsonDecode(prefs.getString(_kWarpSpeedCache) ?? '[]');
      if (sp is List) {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        _warpSpeed = <String, WarpSpeedResult>{
          for (final e in sp.map(WarpSpeedResult.fromJson)
              .whereType<WarpSpeedResult>()
              .where((e) => warpSpeedFresh(e, nowMs)))
            e.endpointKey: e,
        };
      }
    } on Object {}
    // v1.9 硬条件迁移（一次性）：日本 ≤50ms + 吞吐拉满 + 持续猎取。
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool(_kWarpV19) ?? false)) {
        _warpBuff = _warpBuff.copyWith(
          targetMs: 50, sameCountry: '日本', masqueConnections: 8,
          congestion: 'bbr3', mtu: 1400, speedStreams: 8, parallel: 96,
          continuousHunt: true, autoSwitchTarget: true, mtuAuto: true,
          throughputAutoTune: true, watchdog: true, autoFailover: true,
          autoReconnect: true, lowLatencyHunt: true,
        );
        await prefs.setString(_kWarpBuff, jsonEncode(_warpBuff.toJson()));
        await prefs.setBool(_kWarpV19, true);
      }
    } on Object {}
    // v2.0 真优化迁移（一次性）：四国节点、探测并发降到 24（96 并发
    // 自造排队延迟虚高到 200+），并把吞吐参数真写进引擎 profile——
    // 旧版只存 Buff 设置、不点「应用」引擎仍是并行1/MTU1280/Cubic。
    try {
      if (!(prefs.getBool(_kWarpV20) ?? false)) {
        _warpBuff = _warpBuff.copyWith(
          targetMs: 50, sameCountry: '', parallel: 24,
          masqueConnections: 8, congestion: 'bbr3', mtu: 1400,
          continuousHunt: true, autoSwitchTarget: true,
          lowLatencyHunt: true, watchdog: true, autoFailover: true,
          autoReconnect: true,
        );
        await prefs.setString(_kWarpBuff, jsonEncode(_warpBuff.toJson()));
        await prefs.setBool(_kWarpV20, true);
        // Disposed during migration: do not write engine settings
        // behind a closed page.
        if (mounted) await _applyThroughputBuff();
      }
    } on Object {}
    if (!mounted) return;
    setState(() => _loaded = true);
    _startContinuousHunt();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kBuff, jsonEncode(_buff.toJson()));
    await prefs.setString(_kOvpn, _ovpn.text);
  }

  void _setNotice(String msg) {
    if (mounted) _notice.value = msg;
  }

  // ---------------------------------------------------------------------
  // v2.5.0 自动尝试共用件：状态/取消/等待真连/胜出记忆/快速吞吐实测。
  // 引擎只有一个隧道：探测层对冲竞速（并行、错峰、取消败者），
  // 引擎层胜出者先真连、失败自动换下一个方法（有界+短退避）。
  // ---------------------------------------------------------------------

  void _setAutoTry(AutoTryState state) {
    if (!mounted) return;
    setState(() => _autoTry = state);
    if (state.statusLine.isNotEmpty) _setNotice(state.statusLine);
  }

  Future<void> _refreshNetworkFingerprint() async {
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        includeLinkLocal: false,
      ).timeout(const Duration(seconds: 2));
      final parts = <String>[
        for (final iface in interfaces)
          for (final addr in iface.addresses)
            '${iface.name}/${addr.address}',
      ];
      // 只存哈希指纹，不存原始局域网地址。
      _networkFingerprint = autoTryNetworkFingerprint(parts);
    } on Object {
      // 拿不到接口信息：保持 unknown-network，仍按服务器记忆。
    }
  }

  Future<void> _persistAutoTryWinners() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kAutoTryWinners, _autoTryWinners.encode());
  }

  /// 取消按钮：停序列 + 断开在飞尝试（用户意图，不再自动换方法）。
  Future<void> _cancelAutoTry() async {
    _autoTryToken?.cancel();
    _setAutoTry(AutoTryState(
      phase: AutoTryPhase.cancelled,
      methods: _autoTry.methods,
      currentIndex: _autoTry.currentIndex,
      detail: '用户取消',
    ));
    final snap = widget.controller.snapshot;
    if (snap.isConnected || snap.isTransitional) {
      _autoTrySelfDisconnect = true;
      try {
        await widget.controller.connectOrDisconnect();
      } finally {
        _autoTrySelfDisconnect = false;
      }
    }
  }

  /// 自动尝试自己的断开（换方法前）：标记自断，防误判用户断开。
  Future<void> _autoTryDisconnect() async {
    final snap = widget.controller.snapshot;
    if (!snap.isConnected && !snap.isTransitional) return;
    _autoTrySelfDisconnect = true;
    try {
      await widget.controller.connectOrDisconnect();
      for (var i = 0; i < 40; i++) {
        if (widget.controller.snapshot.phase ==
            ConnectionPhase.disconnected) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    } finally {
      _autoTrySelfDisconnect = false;
    }
  }

  /// 等引擎真连结果：'connected' / 'failed' / 'cancelled'。
  /// OpenVPN 拨号还须链式出口 stage=connected（WARP 通≠出口通）。
  Future<String> _waitAutoTryConnected({
    required bool requireChain,
    required AutoTryCancelToken token,
    required Duration timeout,
  }) async {
    final startedAt = DateTime.now();
    final deadline = startedAt.add(timeout);
    var sawTransitional = false;
    while (true) {
      if (token.cancelled || !mounted) return 'cancelled';
      final snap = widget.controller.snapshot;
      if (snap.isTransitional) sawTransitional = true;
      if (snap.isConnected &&
          (!requireChain || snap.chainExit.stage == 'connected')) {
        return 'connected';
      }
      if (snap.phase == ConnectionPhase.error) return 'failed';
      if (requireChain && snap.isConnected &&
          snap.chainExit.stage == 'error') {
        return 'failed';
      }
      if (snap.phase == ConnectionPhase.disconnecting) {
        // 等待期间进入断开中：用户/外部断开，停序列不重连。
        return 'cancelled';
      }
      if (snap.phase == ConnectionPhase.disconnected &&
          (sawTransitional ||
              DateTime.now().difference(startedAt) >
                  const Duration(milliseconds: 1500))) {
        return 'failed';
      }
      if (DateTime.now().isAfter(deadline)) return 'failed';
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  /// 连接成功后快速吞吐实测（4 流、约 4 秒封顶、非阻塞）：
  /// 测到才回填胜出记忆与状态行，测不到如实保持「吞吐未测」。
  Future<void> _quickThroughputCheck(String key, AutoTryMethod method) async {
    if (!widget.controller.snapshot.isConnected) return;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5);
    var total = 0;
    final sw = Stopwatch()..start();
    try {
      await Future.wait(List<Future<void>>.generate(4, (_) async {
        final req = await client.getUrl(Uri.parse(
            'https://speed.cloudflare.com/__down?bytes=8000000'));
        final resp = await req.close().timeout(const Duration(seconds: 6));
        await for (final chunk in resp) {
          total += chunk.length;
          if (sw.elapsed > const Duration(seconds: 4)) break;
        }
      }));
    } on Object {
      return;
    } finally {
      client.close(force: true);
    }
    final secs = sw.elapsedMilliseconds / 1000;
    if (total == 0 || secs <= 0 || !mounted) return;
    if (!widget.controller.snapshot.isConnected) return;
    final mbps = total * 8 / secs / 1000000;
    _autoTryWinners.recordThroughput(key, method.id, mbps);
    await _persistAutoTryWinners();
    final winner = _autoTryWinners.winnerFor(key);
    if (winner != null && _autoTry.phase == AutoTryPhase.succeeded) {
      _setAutoTry(AutoTryState(
        phase: AutoTryPhase.succeeded,
        methods: _autoTry.methods,
        currentIndex: _autoTry.currentIndex,
        winner: winner,
      ));
    }
  }

  TransportPolicy _transportPolicyOf(String transport) => switch (transport) {
        'http3' => TransportPolicy.http3,
        'http2' => TransportPolicy.http2,
        _ => TransportPolicy.automatic,
      };

  /// 改 Buff：手动改变自定义；新出现冲突弹提醒（可撤销）。
  void _apply(OvpnBuffSettings next, {bool preset = false}) {
    final prev = _buff;
    final before = ovpnBuffConflicts(prev, _analysis).toSet();
    setState(() => _buff = preset ? next : next.copyWith(preset: 'custom'));
    unawaited(_save());
    if (preset && next.preset == 'antiblock') {
      unawaited(_applyChinaWarp());
    }
    if (preset && next.preset == 'speed') {
      unawaited(_applyExtreme());
    }
    if (!preset) {
      // These switches used to only flip a stored flag: wire them to the
      // real action so toggling them does something immediately.
      if (next.warpRace != prev.warpRace) _setWarpAuto(next.warpRace);
      if (next.wakeLock != prev.wakeLock ||
          (next.batteryPrompt && !prev.batteryPrompt)) {
        unawaited(_applyWakeLock());
      }
      if (next.perAppReduce && !prev.perAppReduce) {
        _setNotice('分应用减负：到设置-分应用代理只放需要的 App 走隧道，减隧道负载。');
      }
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
                if (!mounted) return;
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
    if (_probing) return _probes;
    final analysis = _analysis;
    if (analysis == null || analysis.remotes.isEmpty) {
      _setNotice('先粘贴或导入含 remote 的 .ovpn');
      return const <RemoteProbe>[];
    }
    if (!mounted) return const <RemoteProbe>[];
    setState(() => _probing = true);
    try {
      final results = await Future.wait(
        analysis.remotes.map((r) => _probeOne(r, analysis)),
      );
      final ranked = rankProbes(results,
          china: _buff.preset == 'antiblock',
          chainViaWarp: _buff.mode == 'warp');
      if (mounted) setState(() => _probes = ranked);
      return ranked;
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<RemoteProbe> _probeOne(OvpnRemote r, OvpnAnalysis a) async {
    final proto = effectiveProto(r, a);
    if (proto.isEmpty) {
      // 协议未写明保持未知：不猜 UDP 探测，结论标不确定。
      return RemoteProbe(remote: r, proto: proto, reachable: null,
          detail: '协议未写明，未探测（不猜 TCP/UDP）');
    }
    final swDns = Stopwatch()..start();
    List<InternetAddress> addrs;
    try {
      addrs = await InternetAddress.lookup(r.host).timeout(_dnsTimeout);
    } on Object {
      return RemoteProbe(remote: r, proto: proto, reachable: false,
          detail: 'DNS 解析失败');
    }
    final dnsMs = swDns.elapsedMilliseconds;
    // 逐个试解析出的地址（上限 4 个）：旧版只试第一个，DNS 返回
    // 不可达的 IPv6 在前时整台 remote 被误判死。
    final seen = <String>{};
    addrs = addrs.where((e) => seen.add(e.address)).take(4).toList();
    if (addrs.isEmpty) {
      return RemoteProbe(remote: r, proto: proto, reachable: false,
          dnsMs: dnsMs, detail: 'DNS 无结果');
    }
    if (proto == 'tcp') {
      for (final addr in addrs) {
        final sw = Stopwatch()..start();
        try {
          final socket = await Socket.connect(addr, r.port,
              timeout: _tcpProbeTimeout);
          final ms = sw.elapsedMilliseconds;
          socket.destroy();
          return RemoteProbe(remote: r, proto: proto, reachable: true,
              latencyMs: ms, dnsMs: dnsMs, detail: 'TCP 端口可达');
        } on Object {
          continue; // 换下一个解析地址再试
        }
      }
      return RemoteProbe(remote: r, proto: proto, reachable: false,
          dnsMs: dnsMs, detail: 'TCP 连接超时/被拒（${addrs.length} 个地址全试）');
    }
    // UDP hard-reset client v2: opcode 7<<3, 8B session id, ack=0, packet id 0。
    final rng = Random.secure();
    final packet = <int>[
      7 << 3,
      for (var i = 0; i < 8; i++) rng.nextInt(256),
      0, 0, 0, 0, 0,
    ];
    var refused = false;
    for (final addr in addrs) {
      RawDatagramSocket? sock;
      try {
        // Bind the same family as the resolved address: an IPv4 socket
        // cannot send to an IPv6 remote (lookup may return IPv6 first).
        sock = await RawDatagramSocket.bind(
            addr.type == InternetAddressType.IPv6
                ? InternetAddress.anyIPv6
                : InternetAddress.anyIPv4,
            0);
        final events = sock.asBroadcastStream();
        for (var attempt = 0; attempt < 2; attempt++) {
          // Per-attempt clock: a reply to the retry must not include
          // the first attempt's full timeout in its latency.
          final sw = Stopwatch()..start();
          sock.send(packet, addr, r.port);
          final deadline = DateTime.now().add(_udpProbeTimeout);
          while (true) {
            final remain = deadline.difference(DateTime.now());
            if (remain.isNegative) break;
            final reply = await events
                .firstWhere((e) => e == RawSocketEvent.read)
                .timeout(remain, onTimeout: () => RawSocketEvent.closed);
            if (reply != RawSocketEvent.read) break;
            final dg = sock.receive();
            if (dg == null) continue;
            // 只认目标地址/端口回的 hard-reset server（opcode 2=v1,
            // 8=v2）：任意 UDP 包都算可达会把噪声/中间设备误判成活节点。
            final opcode = dg.data.isEmpty ? -1 : dg.data[0] >> 3;
            if (dg.address.address == addr.address &&
                dg.port == r.port &&
                dg.data.length >= 10 &&
                (opcode == 2 || opcode == 8)) {
              return RemoteProbe(remote: r, proto: proto, reachable: true,
                  latencyMs: sw.elapsedMilliseconds, dnsMs: dnsMs,
                  detail: 'UDP hard-reset 有响应');
            }
          }
        }
      } on SocketException catch (e) {
        // ICMP port-unreachable / 连接被拒证明该地址无服务，即使
        // tls-crypt 也不是「不确定」。
        final code = e.osError?.errorCode;
        if (code == 111 || code == 61 || code == 10061) refused = true;
      } on Object {
        // 换下一个地址
      } finally {
        sock?.close();
      }
    }
    if (refused) {
      return RemoteProbe(remote: r, proto: proto, reachable: false,
          dnsMs: dnsMs, detail: 'UDP 端口被拒（ICMP unreachable）');
    }
    final uncertain = a.hasTlsCrypt || a.hasTlsAuth;
    return RemoteProbe(remote: r, proto: proto,
        reachable: uncertain ? null : false, dnsMs: dnsMs,
        detail: uncertain
            ? '无响应（tls-crypt/auth 丢弃探测包，不确定）'
            : 'UDP 无响应（可能被封/丢包）');
  }

  int? get _ovpnBestMs {
    for (final p in _probes) {
      if (p.reachable == true && p.latencyMs != null) return p.latencyMs;
    }
    return null;
  }

  bool get _china => _buff.preset == 'antiblock';

  /// UDP/QUIC 可达性：发 ≥1200B QUIC Initial（RFC 9000 填充要求，
  /// 小包会被服务器丢弃）等响应；响应必须来源地址+端口与目标一致
  /// 且为 QUIC 长包头才算通，杂散 UDP 包不误判。IPv6 候选绑 v6
  /// 发往 IPv6 地址（旧版一律发 IPv4 回退地址，测的不是它本身）。
  /// 无响应不确定（服务器可能丢弃），评分只作加权不误判死刑。
  Future<bool> _udpQuicProbe(WarpEndpointCandidate c) async {
    RawDatagramSocket? sock;
    StreamSubscription<RawSocketEvent>? sub;
    Timer? timer;
    try {
      final target = InternetAddress(c.probeHost);
      sock = await RawDatagramSocket.bind(
          target.type == InternetAddressType.IPv6
              ? InternetAddress.anyIPv6
              : InternetAddress.anyIPv4,
          0);
      final rng = Random.secure();
      final packet = warpQuicInitialPacket(
        List<int>.generate(8, (_) => rng.nextInt(256)),
        List<int>.generate(8, (_) => rng.nextInt(256)),
      );
      final done = Completer<bool>();
      timer = Timer(const Duration(milliseconds: 450), () {
        if (!done.isCompleted) done.complete(false);
      });
      // One lost Initial must not brand a QUIC-capable node H2-only:
      // resend once mid-window (same packet, still source-validated).
      Timer(const Duration(milliseconds: 200), () {
        if (!done.isCompleted) {
          try {
            sock?.send(packet, target, c.port);
          } on Object {
            // Socket already closing; the 450 ms timer settles it.
          }
        }
      });
      sub = sock.listen((event) {
        if (event != RawSocketEvent.read || done.isCompleted) return;
        final dg = sock?.receive();
        if (dg == null) return;
        if (warpQuicResponseValid(
          data: dg.data,
          sourceAddress: dg.address.address,
          sourcePort: dg.port,
          targetAddress: target.address,
          targetPort: c.port,
        )) {
          done.complete(true);
        }
        // 来源不符的包忽略，继续等到超时。
      }, onError: (Object _) {
        if (!done.isCompleted) done.complete(false);
      });
      sock.send(packet, target, c.port);
      return await done.future;
    } on Object {
      return false;
    } finally {
      timer?.cancel();
      await sub?.cancel();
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
  /// 直连端点 IP 查 Cloudflare trace，拿 anycast 实际落点机房 colo。
  /// 这是连接前唯一诚实判定：ipinfo 查 162.159.x 只会显示美国注册地（假象）。
  /// 无 SNI 时证书不匹配，故仅此探测放行证书，内容只取 colo/loc 两行。
  Future<String?> _traceColo(WarpEndpointCandidate c) async {
    SecureSocket? sock;
    try {
      // 短超时：达标节点 RTT≤50ms，trace 两趟约 150ms；1.2s 足够，
      // 旧版 3s+3s 让每个慢候选拖住整批。
      sock = await SecureSocket.connect(InternetAddress(c.probeHost), c.port,
          timeout: const Duration(milliseconds: 1200),
          onBadCertificate: (_) => true);
      sock.write('GET /cdn-cgi/trace HTTP/1.1\r\n'
          'Host: www.cloudflare.com\r\nConnection: close\r\n\r\n');
      final buf = StringBuffer();
      await for (final chunk
          in sock.timeout(const Duration(milliseconds: 1200))) {
        buf.write(utf8.decode(chunk, allowMalformed: true));
        // 严格解析通过（HTTP200 + 整行 h= + 整行 colo=）才收工，
        // 子串出现不算，防截断/注入冒充机房。
        if (parseWarpTraceColo(buf.toString()) != null) break;
        if (buf.length > 4096) break;
      }
      return parseWarpTraceColo(buf.toString());
    } on Object {
      return null;
    } finally {
      sock?.destroy();
    }
  }

  /// 连续工作池：工人做完立刻领下一个，不等整批最慢者（旧版批屏障
  /// 是探测慢的主因）。[stop] 为 true 时不再领新任务。
  Future<void> _pool<T>(List<T> items, int concurrency,
      Future<void> Function(T item) work,
      {bool Function()? stop}) async {
    var next = 0;
    Future<void> worker() async {
      while (next < items.length && !(stop?.call() ?? false)) {
        final item = items[next++];
        await work(item);
      }
    }
    final n = concurrency.clamp(1, items.isEmpty ? 1 : items.length);
    await Future.wait(List<Future<void>>.generate(n, (_) => worker()));
  }

  /// 本轮探测是否可能走隧道（连接/连接中且 Dart socket 无物理绑定）。
  bool get _probeViaTunnel =>
      warpProbeGuard(
        tunnelConnected: widget.controller.snapshot.isConnected,
        tunnelTransitional: widget.controller.snapshot.isTransitional,
      ) ==
      WarpProbeGuard.warnTunnel;

  /// 精测一个候选（准确度层）：顺序采样丢首样本，5 样本计延迟；
  /// 明显慢（3 样本最低 >120ms）提前收工不浪费时间。UDP/IPv6 并行。
  Future<WarpEndpointProbe> _preciseWarp(WarpEndpointCandidate c,
      {bool? viaTunnel}) async {
    final udpFuture = c.h3 ? _udpQuicProbe(c) : Future<bool?>.value(null);
    final v6Future = (_warpBuff.ipv6Prefer && !c.ipv6Only)
        ? _tcpOnce(c.ipv6, c.port, const Duration(milliseconds: 500))
        : Future<int?>.value(null);
    await _tcpOnce(c.probeHost, c.port, const Duration(milliseconds: 600));
    final samples = <int>[];
    var attempts = 0;
    for (var i = 0; i < _warpProbeSamples; i++) {
      attempts++;
      final ms = await _tcpOnce(
          c.probeHost, c.port, const Duration(milliseconds: 600));
      if (ms != null) samples.add(ms);
      // Dead (3 timeouts = 1.8 s already) or clearly slow: stop early.
      // Two more samples cannot make either qualify (loss/min gates).
      if (attempts >= 3 &&
          (samples.isEmpty ||
              samples.reduce((a, b) => a < b ? a : b) > 120)) {
        break;
      }
    }
    return WarpEndpointProbe(
      candidate: c, samplesMs: samples, attempts: attempts,
      udpResponded: await udpFuture,
      ipv6Ms: await v6Future,
      // TCP+trace+QUIC Initial 不是 MASQUE 握手，masqueVerified 恒 false。
      probedViaTunnel: viaTunnel ?? _probeViaTunnel,
    );
  }

  /// 极速探测流水线：缓存候选最先，端口×网段×IPv6 交错覆盖；
  /// 分块快筛（并发严格按 WarpBuffSettings.parallel，不再写死 64，
  /// 超时/贴阈值重试一次）→ 每块后立即精测+trace 入围者渐进显示
  /// （不等全扫完）→ 国家感知早停（选单国只数该国达标）；不够才
  /// 扩扫剩余（带时间预算）。达标只认精测（最低/平均/丢包）+trace。
  Future<List<WarpEndpointProbe>> _probeWarp({bool silent = false}) async {
    if (_warpProbing || !mounted) return _warpProbes;
    // 护栏：隧道连接/连接中手动探测先警告（不拦截，用户明确要测）；
    // 结果逐节点打「隧道内探测」标，不算达标、不自动切换。静默后台
    // 探测不弹警告，但同样打标（_preciseWarp 按当时状态判定）。
    if (!silent && _probeViaTunnel) _setNotice(warpProbeTunnelWarning);
    _warpHuntCancel = false;
    _warpHuntSilent = silent;
    final prevProbes = _warpProbes;
    final prevCountry = Map<String, String>.of(_warpCountry);
    if (!silent) setState(() => _warpProbing = true);
    _warpProbing = true;
    final sw = Stopwatch()..start();
    try {
      final parallel = _warpBuff.parallel.clamp(1, 128);
      final promisingMs = max(120, _warpBuff.targetMs * 2);
      final candidates = warpEndpointCandidatesExpanded(
          lowLatencyHunt: _warpBuff.lowLatencyHunt);
      final cachedKeys = _warpProbes.map((p) => p.candidate.key).toSet();
      final ordered = warpProbeOrder(candidates, cachedKeys);
      final core = ordered
          .where((c) => warpIsCoreCandidate(c, cachedKeys)).toList();
      final rest = ordered
          .where((c) => !warpIsCoreCandidate(c, cachedKeys)).toList();
      final colo = Map<String, String>.of(_warpCountry); // 新鲜缓存机房复用
      final quick = <WarpEndpointCandidate, int>{};
      final byKey = <String, WarpEndpointProbe>{};
      final scannedKeys = <String>{};
      var scanned = 0;
      var lastUiMs = -1000;
      var stage = WarpHuntStage.core;

      // 早停计数 ignoreTunnel：隧道内扫描也别拖满预算；这只是停扫
      // 时机，不产生达标宣称（展示/自动切换仍走严格 warpIsQualified）。
      Map<String, int> qualifiedByCountry({bool ignoreTunnel = false}) {
        final out = <String, int>{};
        for (final p in byKey.values) {
          final country = warpCountryOfColo(colo[p.candidate.key]);
          if (country != null &&
              warpIsQualified(p, _warpBuff.targetMs,
                  ignoreTunnel: ignoreTunnel)) {
            out[country] = (out[country] ?? 0) + 1;
          }
        }
        return out;
      }

      Map<String, int> bestMsByCountry({bool ignoreTunnel = false}) {
        final out = <String, int>{};
        for (final p in byKey.values) {
          final country = warpCountryOfColo(colo[p.candidate.key]);
          if (country != null &&
              warpIsQualified(p, _warpBuff.targetMs,
                  ignoreTunnel: ignoreTunnel) &&
              p.minMs != null &&
              (out[country] == null || p.minMs! < out[country]!)) {
            out[country] = p.minMs!;
          }
        }
        return out;
      }

      bool earlyExit() {
        final byCountry = qualifiedByCountry(ignoreTunnel: true);
        final bestByCountry = bestMsByCountry(ignoreTunnel: true);
        return warpProbeEarlyExit(
          qualifiedCount: byCountry.values.fold(0, (a, b) => a + b),
          bestQualifiedMs: bestByCountry.values.isEmpty
              ? null
              : bestByCountry.values.reduce(min),
          targetMs: _warpBuff.targetMs,
          sameCountry: _warpBuff.sameCountry,
          qualifiedByCountry: byCountry,
          bestMsByCountry: bestByCountry,
        );
      }

      int qualifiedCount() {
        final byCountry = qualifiedByCountry();
        return _warpBuff.sameCountry.isEmpty
            ? byCountry.values.fold(0, (a, b) => a + b)
            : byCountry[_warpBuff.sameCountry] ?? 0;
      }

      // 渐进显示：边测边出结果，不等全部测完。
      void publish({bool force = false}) {
        if (!mounted || silent) return;
        final now = sw.elapsedMilliseconds;
        // Throttled even from verify(): force-publishing per verified
        // candidate rebuilt this whole long page up to ~100 times per
        // scan. The final setState below always shows the full result.
        if (!force && now - lastUiMs < 300) return;
        lastUiMs = now;
        final progress = WarpHuntProgress(
          stage: _warpHuntCancel ? WarpHuntStage.cancelled : stage,
          scanned: scanned,
          total: candidates.length,
          verified: byKey.length,
          qualified: qualifiedCount(),
          elapsedMs: now,
        );
        setState(() {
          _huntProgress = progress;
          _warpProbes = warpDisplayOrder(byKey.values.toList(), colo);
          _warpCountry = Map<String, String>.of(colo);
        });
        _setNotice('⚡ 极速探测中…${progress.summaryZh(
          scope: _warpBuff.sameCountry.isEmpty ? '四国' : _warpBuff.sameCountry,
          targetMs: _warpBuff.targetMs,
        )}（可取消）');
      }

      Future<void> quickScan(List<WarpEndpointCandidate> items,
          {required int timeoutMs, int? budgetMs}) async {
        await _pool<WarpEndpointCandidate>(items, parallel, (c) async {
          var ms = await _tcpOnce(
              c.probeHost, c.port, Duration(milliseconds: timeoutMs));
          // 超时/贴阈值重试一次取最低（瞬时丢包不误杀好节点）。但整条
          // 线路全超时（443 被封）时逐个重试会让核心集扫描翻倍耗时：
          // 无任何成功样本时只重试缓存候选，贴阈值重试不受影响。
          final retryWorth = warpQuickRetryWorth(ms,
                  targetMs: _warpBuff.targetMs, promisingMs: promisingMs) &&
              (ms != null || quick.isNotEmpty || cachedKeys.contains(c.key));
          if (retryWorth &&
              (budgetMs == null || sw.elapsedMilliseconds <= budgetMs)) {
            final retry = await _tcpOnce(
                c.probeHost, c.port, Duration(milliseconds: timeoutMs));
            if (retry != null && (ms == null || retry < ms)) ms = retry;
          }
          if (scannedKeys.add(c.key)) scanned++;
          if (ms != null) {
            final prev = quick[c];
            if (prev == null || ms < prev) quick[c] = ms;
          }
          publish();
        }, stop: () =>
            !mounted ||
            _warpHuntCancel ||
            earlyExit() ||
            (budgetMs != null && sw.elapsedMilliseconds > budgetMs));
      }

      // 入围精测：每个入围者必重 trace（anycast 落点随线路变，
      // 缓存 colo 可能已过期；凡可能达标/被选中的候选都不许靠旧
      // 落点过关）+ 精测；并发不超 parallel 且封顶 12 保准确度。
      // trace 失败即失效旧 colo，不拿缓存落点冒充本轮实测。
      Future<void> verify(List<WarpEndpointCandidate> items,
          {int cap = 96}) async {
        final todo = items
            .where((c) => !byKey.containsKey(c.key)).toList()
          ..sort((a, b) {
            final c = (quick[a] ?? 9999).compareTo(quick[b] ?? 9999);
            return c != 0 ? c : a.key.compareTo(b.key);
          });
        await _pool<WarpEndpointCandidate>(
            todo.take(cap).toList(), min(12, parallel), (c) async {
          final traceFuture = _traceColo(c);
          final probe = await _preciseWarp(c);
          final co = await traceFuture;
          if (co != null) {
            colo[c.key] = co;
          } else {
            colo.remove(c.key);
          }
          byKey[c.key] = probe;
          publish();
        }, stop: () => !mounted || _warpHuntCancel || earlyExit());
      }

      List<WarpEndpointCandidate> promising({required bool onlyFast}) {
        final sorted = quick.entries.toList()
          ..sort((a, b) {
            final c = a.value.compareTo(b.value);
            return c != 0 ? c : a.key.key.compareTo(b.key.key);
          });
        final set = <WarpEndpointCandidate>{
          ...sorted
              .where((e) => e.value <= promisingMs)
              .map((e) => e.key),
          // 缓存候选优先复测，哪怕本轮快筛偏慢。
          ...sorted
              .where((e) => cachedKeys.contains(e.key.key))
              .map((e) => e.key),
        };
        if (!onlyFast) {
          set.addAll(sorted.take(48).map((e) => e.key));
          for (final port in <int>[443, 8443, 4443, 2053, 2083, 2087, 2096]) {
            set.addAll(sorted
                .where((e) => e.key.port == port).take(4).map((e) => e.key));
          }
        }
        return set.toList();
      }

      // 流水线：分块快筛，每块后立即精测入围者，早停即停。
      Future<void> scanPipeline(List<WarpEndpointCandidate> items,
          {required int timeoutMs, int? budgetMs}) async {
        final chunkSize = (parallel * 4).clamp(64, 256);
        for (var offset = 0; offset < items.length; offset += chunkSize) {
          // Page closed mid-scan: stop burning network/CPU on a result
          // nobody will see (in-flight workers finish their candidate).
          if (!mounted || _warpHuntCancel || earlyExit()) return;
          if (budgetMs != null && sw.elapsedMilliseconds > budgetMs) return;
          final end = min(offset + chunkSize, items.length);
          await quickScan(items.sublist(offset, end),
              timeoutMs: timeoutMs, budgetMs: budgetMs);
          await verify(promising(onlyFast: true), cap: 24);
        }
      }

      // 新鲜缓存已在页面上秒显，流水线从缓存候选开始复测刷新。
      // 阶段一：核心集（缓存+443全段+备用/IPv6代表）流水线。
      publish(force: true);
      await scanPipeline(core, timeoutMs: 300);
      // 阶段二：不够达标才扩扫剩余（总预算 9s，有达标即提前收）。
      if (!_warpHuntCancel && !earlyExit()) {
        stage = WarpHuntStage.expand;
        publish(force: true);
        await scanPipeline(rest,
            timeoutMs: 250,
            budgetMs: qualifiedCount() > 0 ? 6000 : 9000);
        if (!_warpHuntCancel) await verify(promising(onlyFast: false));
      }
      // 线路整体慢（快筛几乎全超时）：放宽超时补扫核心集保底，
      // 保证有最优结果如实显示，不空白。
      if (!_warpHuntCancel && quick.length < 20 && !earlyExit()) {
        stage = WarpHuntStage.relaxed;
        publish(force: true);
        await scanPipeline(core, timeoutMs: 900);
        if (!_warpHuntCancel) await verify(promising(onlyFast: false));
      }
      stage = _warpHuntCancel
          ? WarpHuntStage.cancelled
          : WarpHuntStage.finishing;

      // colo 只保留本轮精测过的候选，旧条目不带进新结果。
      colo.removeWhere((key, _) => !byKey.containsKey(key));
      final results = warpDisplayOrder(byKey.values.toList(), colo);
      final japan = warpAutoRanked(results, colo, _warpBuff);
      if (_warpHuntCancel) {
        // 取消：部分精测结果保留展示（空则恢复上一轮），不写缓存、
        // 不更新最佳节点记录，不冒充完整一轮。
        if (mounted && !silent) {
          setState(() {
            _huntProgress = WarpHuntProgress(
              stage: WarpHuntStage.cancelled,
              scanned: scanned,
              total: candidates.length,
              verified: byKey.length,
              qualified: qualifiedCount(),
              elapsedMs: sw.elapsedMilliseconds,
            );
            if (results.isEmpty) {
              _warpProbes = prevProbes;
              _warpCountry = prevCountry;
            } else {
              _warpProbes = results;
              _warpCountry = colo;
            }
          });
          _setNotice('已取消探测：已快筛 $scanned/${candidates.length}、'
              '已精测 ${byKey.length} 个'
              '${results.isEmpty ? '，无新结果，已恢复上一轮列表' : '，部分结果已保留展示'}；'
              '未写入缓存。$warpProbeUnverifiedNote');
        }
        return results;
      }
      if (mounted) {
        setState(() {
          _warpProbes = results;
          _warpCountry = colo;
          if (!silent) {
            _huntProgress = WarpHuntProgress(
              stage: WarpHuntStage.done,
              scanned: scanned,
              total: candidates.length,
              verified: byKey.length,
              qualified: qualifiedCount(),
              elapsedMs: sw.elapsedMilliseconds,
            );
          }
        });
      }
      if (_warpBuff.cacheResults && results.isNotEmpty) {
        final prefs = await SharedPreferences.getInstance();
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await prefs.setString(_kWarpProbeCache, jsonEncode(<Object?>[
          // Only reachable nodes are cached: caching dead ones made
          // them next scan's cache-first core set, slowing every hunt.
          for (final r in results.where((r) => r.avgMs != null))
            <String, Object?>{
              'key': r.candidate.key, 'samples': r.samplesMs,
              'attempts': r.attempts, 'udp': r.udpResponded, 'v6': r.ipv6Ms,
              'tun': r.probedViaTunnel,
              'colo': colo[r.candidate.key], 'at': nowMs,
            },
        ]));
        if (japan.isEmpty) {
          await prefs.remove(_kWarpBestJapan);
        } else {
          await prefs.setString(_kWarpBestJapan, jsonEncode(<String, Object?>{
            'key': japan.first.candidate.key,
            'colo': colo[japan.first.candidate.key],
            'minMs': japan.first.minMs,
            'tun': japan.first.probedViaTunnel,
            'at': nowMs,
          }));
        }
      }
      if (silent) return results;
      final secs = (sw.elapsedMilliseconds / 1000).toStringAsFixed(1);
      final scope =
          _warpBuff.sameCountry.isEmpty ? '日韩台港' : _warpBuff.sameCountry;
      // 本轮任一节点隧道内探测（或结束时隧道已连）都要把警告带到
      // 结果通知里，不能只在开始时闪一下就宣称达标。
      final viaTunnel =
          _probeViaTunnel || results.any((p) => p.probedViaTunnel);
      final suffix = viaTunnel
          ? ' $warpProbeTunnelWarning'
          : ' $warpProbeUnverifiedNote';
      if (japan.isEmpty) {
        _setNotice('本轮极速探测 ${secs}s（已测 $scanned/${candidates.length}），'
            'trace 实测无$scope机房落点'
            '（当前线路 anycast 被路由到 ${colo.values.toSet().take(4).join('/')}），'
            '已折叠显示其他/未确认；换网络/时段再扫。绝不假标。$suffix');
      } else {
        final best = japan.first;
        _setNotice((warpIsQualified(best, _warpBuff.targetMs)
                ? '⚡ ${secs}s 猎到$scope ≤${_warpBuff.targetMs}ms 达标：'
                    '${warpColoLabel(colo[best.candidate.key])} '
                    '${best.candidate.key} 最低 ${best.minMs}ms 平均 ${best.avgMs}ms'
                    '（达标 ${qualifiedCount()} 个，$scope共 ${japan.length} 个）'
                : '$scope机房 ${japan.length} 个（${secs}s），最优 '
                    '${warpColoLabel(colo[best.candidate.key])} '
                    '${best.candidate.key} 最低 ${best.minMs}ms 平均 ${best.avgMs}ms '
                    '丢包 ${best.lossPercent}%，'
                    '本轮未达标 ≤${_warpBuff.targetMs}ms（最低/平均/丢包三项，线路路由决定，不假标）；'
                    '${viaTunnel ? '隧道内结果不触发自动切换，断开后重测。' : '持续猎取中，猎到自动切换。'}') +
            suffix);
      }
      return results;
    } finally {
      _warpProbing = false;
      if (mounted && !silent) setState(() {});
    }
  }

  /// 后台持续猎日本 ≤50ms（本页开启期间，每 retestMinutes 分钟）：
  /// 猎到且优于当前自动切换（连接中重连生效），猎不到诚实保持最优日本。
  void _startContinuousHunt() {
    _huntTimer?.cancel();
    if (widget.embeddedConfig || !_warpBuff.continuousHunt) return;
    _huntTimer = Timer.periodic(
        Duration(minutes: _warpBuff.retestMinutes.clamp(1, 30)),
        (_) => unawaited(_huntTick()));
  }

  Future<void> _huntTick() async {
    if (_huntBusy || _warpProbing || !mounted || _autoTry.running) return;
    _huntBusy = true;
    try {
      final ranked = await _probeWarp(silent: true);
      // Page closed during the scan: do not switch/reconnect behind it.
      if (!mounted) return;
      final japan = warpAutoRanked(ranked, _warpCountry, _warpBuff);
      if (japan.isEmpty || !_warpBuff.autoSwitchTarget) return;
      final current = _currentProbe(ranked);
      if (warpShouldAutoSwitchTarget(
        current: current != null &&
                warpIsTargetColo(_warpCountry[current.candidate.key])
            ? current
            : null,
        bestJapan: japan.first,
        targetMs: _warpBuff.targetMs,
      )) {
        await _applyWarpCandidate(japan.first);
        _setNotice('⚡ 持续猎取命中四国 ≤${_warpBuff.targetMs}ms：'
            '${warpColoLabel(_warpCountry[japan.first.candidate.key])} '
            '${japan.first.candidate.key} 最低 ${japan.first.minMs}ms，已自动切换'
            '${widget.controller.snapshot.isConnected ? '并重连' : ''}');
        if (widget.controller.snapshot.isConnected) await _reconnect();
      }
    } on Object {
      // Background hunt failures must not surface as unhandled errors.
    } finally {
      _huntBusy = false;
    }
  }

  /// 当前配置端点对应的探测结果（IPv6 节点靠 ipv6 区分，多个
  /// IPv6 候选共用同一 IPv4 回退地址+端口，只比 ipv4 会认错）。
  WarpEndpointProbe? _currentProbe([List<WarpEndpointProbe>? probes]) {
    final profile = widget.controller.activeProfile;
    // 按端点 key 精确匹配：IPv6 节点共用 .2 回退地址，只比 ipv4
    // 会认错节点（测速/看门狗/传输全跟着错）。无精确匹配返回 null，
    // 绝不拿同 ipv4 的另一个 IPv6 节点冒充当前。
    final key = warpEndpointKeyForProfile(
        ipv4: profile.endpointIpv4,
        ipv6: profile.endpointIpv6,
        port: profile.endpointPort);
    for (final p in probes ?? _warpProbes) {
      if (p.candidate.key == key) return p;
    }
    return null;
  }

  /// 传输按选中节点本身定（QUIC 实测+Buff 偏好），不看榜里其他节点。
  TransportPolicy _transportPolicyFor(WarpEndpointProbe probe) =>
      switch (warpTransportAdvice(probe, china: _china, settings: _warpBuff)) {
        'http2' => TransportPolicy.http2,
        'http3' => TransportPolicy.http3,
        _ => TransportPolicy.automatic,
      };

  /// 手动选择筛选后的 WARP 节点（H2/H3 分组里点选）。
  Future<void> _applyWarpCandidate(WarpEndpointProbe probe) async {
    final c = probe.candidate;
    final profile = widget.controller.activeProfile;
    // 选节点同一次保存写吞吐真参数（并行8/BBRv3/MTU），不用再点应用。
    final saved = await widget.controller.saveNetwork(
      profile.copyWith(
        endpointSelection: EndpointSelection.custom,
        endpointIpv4: c.ipv4, endpointIpv6: c.ipv6, endpointPort: c.port,
        clearEndpointPresetRegion: true, clearEndpointSubscriptionId: true,
        transport: _transportPolicyFor(probe),
        masqueConnections: _warpBuff.masqueConnections.clamp(1, 8),
        mtu: _effectiveMtu.clamp(1280, 9000),
        congestionControl: _congestionAlgo,
      ),
      changedFields: const <String>[
        'endpoint.selection', 'endpoint.ipv4', 'endpoint.ipv6',
        'endpoint.port', 'endpoint.preset_region',
        'endpoint.subscription_id', 'transport',
        'masque_connections', 'mtu', 'congestion_control',
      ],
    );
    if (saved) await _rememberWarp(c, '手动选择');
    _setNotice(saved
        ? '已手动选择 WARP 节点 ${c.key}（${probe.quicOk ? 'H3' : 'H2'} · '
            '${_warpCountry[c.key] ?? '未知地区'} · ${probe.detail(_ovpnBestMs, china: _china)}）；'
            '${widget.controller.snapshot.isConnected ? '重连后生效' : '连接即生效'}'
        : '保存失败：${widget.controller.lastError ?? ''}');
  }

  void _applyWarpBuff(WarpBuffSettings next, {bool preset = false}) {
    if (!mounted) return;
    setState(() => _warpBuff =
        preset ? next : next.copyWith(preset: 'custom'));
    // 看门狗/持续猎取开关与定时器同步：关了必须真停，不留后台动作。
    if (!_warpBuff.watchdog) _watchdogTimer?.cancel();
    _startContinuousHunt();
    // 预设/参数真生效：立即写引擎（并行/MTU/拥塞/传输），不等点应用。
    unawaited(_applyThroughputBuff());
    unawaited(SharedPreferences.getInstance().then(
        (prefs) => prefs.setString(_kWarpBuff, jsonEncode(_warpBuff.toJson()))));
    // 已有探测结果按新 Buff 立即重排（展示序：四国在前+延迟升序；
    // Buff 偏好作用于自动选择排名），不用重测。
    if (_warpProbes.isNotEmpty) {
      setState(() =>
          _warpProbes = warpDisplayOrder(_warpProbes, _warpCountry));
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
  /// 自动选择走 warpAutoRanked：达标档优先+延迟+Buff 偏好+sameCountry，
  /// 传输按选中节点本身定，端点与传输同一次保存。
  Future<void> _applyWarpBest({bool silent = false}) async {
    final ranked = _warpProbes.isEmpty ? await _probeWarp() : _warpProbes;
    final jp = warpAutoRanked(ranked, _warpCountry, _warpBuff);
    if (jp.isEmpty || jp.first.avgMs == null) {
      if (!silent) {
        _setNotice('无 trace 实测'
            '${_warpBuff.sameCountry.isEmpty ? '日韩台港' : _warpBuff.sameCountry}'
            '机房可达节点，未自动分配其他节点；可展开其他/未确认手动选，或换网络再扫。');
      }
      return;
    }
    final bestProbe = jp.first;
    final best = bestProbe.candidate;
    final profile = widget.controller.activeProfile;
    final transport = _transportPolicyFor(bestProbe);
    if (profile.endpointSelection == EndpointSelection.custom &&
        profile.endpointIpv4 == best.ipv4 &&
        profile.endpointIpv6 == best.ipv6 &&
        profile.endpointPort == best.port &&
        profile.transport == transport) {
      if (!silent) _setNotice('当前已是最优 WARP 端点 ${best.key}');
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
        transport: transport,
      ),
      changedFields: const <String>[
        'endpoint.selection', 'endpoint.ipv4', 'endpoint.ipv6', 'endpoint.port',
        'endpoint.preset_region', 'endpoint.subscription_id', 'transport',
      ],
    );
    if (saved) {
      await _rememberWarp(best, silent ? '劣化自动切换' : '手动分配最优');
    }
    _setNotice(saved
        ? '已自动分配最优 WARP 端点 ${best.key}'
            '（${bestProbe.detail(_ovpnBestMs, china: _china)}）；'
            '传输${switch (transport) {
              TransportPolicy.http2 => 'HTTP/2 抗封锁',
              TransportPolicy.http3 => 'HTTP/3/QUIC',
              TransportPolicy.automatic => 'H3/H2 自动竞速',
            }}（按选中节点 QUIC 实测）；'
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

  CongestionControlAlgorithm get _congestionAlgo =>
      CongestionControlAlgorithm.values.firstWhere(
          (e) => e.name == _warpBuff.congestion,
          orElse: () => CongestionControlAlgorithm.bbr3);

  /// 吞吐 Buff 落到引擎真参数：MASQUE 并行连接/MTU/QUIC 拥塞控制/传输。
  /// 都是引擎已有字段，不写假开关；连接中改动需重连生效。
  int get _effectiveMtu {
    if (!_warpBuff.mtuAuto) return _warpBuff.mtu;
    final jp = warpAutoRanked(_warpProbes, _warpCountry, _warpBuff);
    if (jp.isEmpty) return _warpBuff.mtu;
    return warpAutoMtu(
        lossPercent: jp.first.lossPercent, jitterMs: jp.first.jitterMs);
  }

  Future<bool> _applyThroughputBuff() async {
    final profile = widget.controller.activeProfile;
    // 传输按当前选中节点的 QUIC 实测+Buff 偏好；无探测数据时保持
    // 现有传输不乱改（旧版只看 preferH2 会覆盖选中节点的传输）。
    final current = _currentProbe();
    // 抗封锁/偏好 H2 真强制：无探测数据时也不许保持自动竞速覆盖。
    final wantTransport = current != null
        ? _transportPolicyFor(current)
        : (_china || _warpBuff.preferH2
            ? TransportPolicy.http2
            : profile.transport);
    return widget.controller.saveNetwork(
      profile.copyWith(
        masqueConnections: _warpBuff.masqueConnections.clamp(1, 8),
        mtu: _effectiveMtu.clamp(1280, 9000),
        congestionControl: _congestionAlgo,
        transport: wantTransport,
      ),
      changedFields: const <String>[
        'masque_connections', 'mtu', 'congestion_control', 'transport',
      ],
    );
  }

  Future<void> _reconnect() async {
    if (widget.controller.snapshot.isConnected) {
      await widget.controller.connectOrDisconnect();
      for (var i = 0; i < 40; i++) {
        if (widget.controller.snapshot.phase ==
            ConnectionPhase.disconnected) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    if (!widget.controller.snapshot.isConnected) {
      await widget.controller.connectOrDisconnect();
    }
  }

  /// 单独节点一键连接（v2.5.0 自动尝试）：只认 trace 实测日韩台港，
  /// ≤50ms 达标档优先、未达标如实回退；探测对冲竞速选最快可用，
  /// 引擎真连失败自动换端点/传输/预设（有界），胜出按网络+服务器记忆。
  Future<void> _connectStandalone() async {
    if (_autoTry.running) return;
    final token = AutoTryCancelToken();
    _autoTryToken = token;
    setState(() => _standaloneBusy = true);
    _setAutoTry(const AutoTryState(
        phase: AutoTryPhase.probing, detail: '猎取日韩台港≤50ms节点'));
    try {
      if (_warpProbes.isEmpty) await _probeWarp();
      if (token.cancelled || !mounted) return;
      final ranked = warpAutoRanked(_warpProbes, _warpCountry, _warpBuff);
      if (ranked.isEmpty || ranked.first.avgMs == null) {
        _setAutoTry(const AutoTryState(
          phase: AutoTryPhase.failed,
          detail: '无 trace 实测日韩台港机房节点，未连接其他节点冒充；'
              '换网络/时段再扫，或展开其他/未确认手动选',
        ));
        return;
      }
      await _refreshNetworkFingerprint();
      final analysis = _analysis;
      final serverHost = (analysis != null && analysis.remotes.isNotEmpty)
          ? analysis.remotes.first.host
          : 'warp-standalone';
      final winnerKey = AutoTryWinnerStore.keyFor(
        networkFingerprint: _networkFingerprint,
        serverHost: serverHost,
      );
      final plan = planWarpAutoTry(
        ranked: ranked,
        coloByKey: _warpCountry,
        settings: _warpBuff,
        currentPreset: _warpBuff.preset,
        throughputByKey: <String, double>{
          for (final e in _warpSpeed.entries) e.key: e.value.downMbps,
        },
        winnerId: _autoTryWinners.winnerFor(winnerKey)?.method.id,
      );
      if (plan.isEmpty) {
        _setAutoTry(const AutoTryState(
          phase: AutoTryPhase.failed,
          detail: '四国名单为空，未自动分配其他机房冒充；可展开手动列表选',
        ));
        return;
      }
      final probeByKey = <String, WarpEndpointProbe>{
        for (final p in ranked) p.candidate.key: p,
      };
      // 已连在计划首选端点且链式关：不 churn，直接记胜出。
      final profile0 = widget.controller.activeProfile;
      final firstProbe = probeByKey[plan.first.endpointKey];
      if (widget.controller.snapshot.isConnected &&
          firstProbe != null &&
          profile0.endpointIpv4 == firstProbe.candidate.ipv4 &&
          profile0.endpointIpv6 == firstProbe.candidate.ipv6 &&
          profile0.endpointPort == firstProbe.candidate.port &&
          !(profile0.chainExit?.enabled ?? false)) {
        _autoTryWinners.recordSuccess(winnerKey, plan.first,
            nowMs: DateTime.now().millisecondsSinceEpoch);
        await _persistAutoTryWinners();
        _expectConnected = true;
        _startWatchdog();
        _setAutoTry(AutoTryState(
          phase: AutoTryPhase.succeeded,
          methods: plan,
          winner: _autoTryWinners.winnerFor(winnerKey),
        ));
        unawaited(_quickThroughputCheck(winnerKey, plan.first));
        return;
      }
      // 对冲探测：每个端点取首个方法竞速（新鲜 TCP 连接计时），
      // 错峰 250–800ms、并发 ≤3，先成功者最快，败者取消。
      final seenEndpoints = <String>{};
      final probeMethods = <AutoTryMethod>[
        for (final m in plan)
          if (seenEndpoints.add(m.endpointKey)) m,
      ].take(6).toList();
      _setAutoTry(AutoTryState(
        phase: AutoTryPhase.probing,
        methods: plan,
        inFlight: probeMethods.take(1).toList(),
        detail: '达标≤${_warpBuff.targetMs}ms优先，未达标如实回退',
      ));
      final hedge = await runHedgedProbe(
        methods: probeMethods,
        token: token,
        onUpdate: (inFlight, started) {
          if (!token.cancelled) {
            _setAutoTry(AutoTryState(
              phase: AutoTryPhase.probing,
              methods: plan,
              currentIndex: (started - 1).clamp(0, plan.length - 1),
              inFlight: inFlight,
              detail: '达标≤${_warpBuff.targetMs}ms优先，未达标如实回退',
            ));
          }
        },
        probe: (method, probeToken) async {
          final probe = probeByKey[method.endpointKey];
          if (probe == null || probeToken.cancelled) return null;
          final ms = await _tcpOnce(probe.candidate.probeHost,
              probe.candidate.port, const Duration(milliseconds: 900));
          if (ms == null || probeToken.cancelled) return null;
          return AutoTryProbeResult(
            method: method,
            latencyMs: ms,
            throughputMbps: _warpSpeed[method.endpointKey]?.downMbps,
          );
        },
      );
      if (token.cancelled || !mounted) {
        _setAutoTry(AutoTryState(
            phase: AutoTryPhase.cancelled, methods: plan, detail: '用户断开/取消'));
        return;
      }
      // 引擎尝试序：对冲胜出端点的方法在前，其余按计划序，有界。
      final ordered = <AutoTryMethod>[
        if (hedge != null)
          ...plan.where((m) => m.endpointKey == hedge.method.endpointKey),
        ...plan.where(
            (m) => hedge == null || m.endpointKey != hedge.method.endpointKey),
      ].take(autoTryMaxEngineAttempts).toList();
      for (var i = 0; i < ordered.length; i++) {
        if (token.cancelled || !mounted) break;
        final method = ordered[i];
        final probe = probeByKey[method.endpointKey];
        if (probe == null) continue;
        final c = probe.candidate;
        _setAutoTry(AutoTryState(
          phase: AutoTryPhase.connecting,
          methods: ordered,
          currentIndex: i,
          detail: hedge == null
              ? '探测全未响应，仍按计划真连'
              : '对冲胜出 ${hedge.method.endpointKey} 探测 ${hedge.latencyMs}ms',
        ));
        // 预设真参数随方法走：custom 当前档保留用户设置不重置。
        final presetSettings =
            (_warpBuff.preset == 'custom' &&
                    method.presetId ==
                        autoTryNormalizePreset(_warpBuff.preset))
                ? _warpBuff
                : warpBuffPreset(method.presetId, _warpBuff);
        final profile = widget.controller.activeProfile;
        final saved = await widget.controller.saveNetwork(
          profile.copyWith(
            endpointSelection: EndpointSelection.custom,
            endpointIpv4: c.ipv4, endpointIpv6: c.ipv6, endpointPort: c.port,
            clearEndpointPresetRegion: true,
            clearEndpointSubscriptionId: true,
            chainExit: profile.chainExit?.copyWith(enabled: false) ??
                const ChainExitSettings(enabled: false),
            vpnGate: profile.vpnGate.copyWith(enabled: false),
            masqueConnections: presetSettings.masqueConnections.clamp(1, 8),
            mtu: (presetSettings.mtuAuto ? _effectiveMtu : presetSettings.mtu)
                .clamp(1280, 9000),
            congestionControl: CongestionControlAlgorithm.values.firstWhere(
                (e) => e.name == presetSettings.congestion,
                orElse: () => CongestionControlAlgorithm.bbr3),
            transport: _transportPolicyOf(method.transport),
          ),
          changedFields: const <String>[
            'endpoint.selection', 'endpoint.ipv4', 'endpoint.ipv6',
            'endpoint.port', 'endpoint.preset_region',
            'endpoint.subscription_id', 'chain_exit', 'vpn_gate',
            'masque_connections', 'mtu', 'congestion_control', 'transport',
          ],
        );
        if (!saved) {
          _autoTryWinners.recordFailure(winnerKey, method.id);
          continue;
        }
        await _autoTryDisconnect();
        if (token.cancelled || !mounted) break;
        await widget.controller.connectOrDisconnect();
        final result = await _waitAutoTryConnected(
          requireChain: false,
          token: token,
          timeout: const Duration(seconds: 25),
        );
        if (result == 'connected') {
          if (mounted) setState(() => _warpBuff = presetSettings);
          unawaited(SharedPreferences.getInstance().then((prefs) =>
              prefs.setString(_kWarpBuff, jsonEncode(_warpBuff.toJson()))));
          _startContinuousHunt();
          await _rememberWarp(c, '自动尝试胜出');
          _autoTryWinners.recordSuccess(
            winnerKey,
            method,
            latencyMs: (hedge != null &&
                    hedge.method.endpointKey == method.endpointKey)
                ? hedge.latencyMs
                : method.latencyMs,
            throughputMbps: _warpSpeed[method.endpointKey]?.downMbps,
            nowMs: DateTime.now().millisecondsSinceEpoch,
          );
          await _persistAutoTryWinners();
          _expectConnected = true;
          _startWatchdog();
          _setAutoTry(AutoTryState(
            phase: AutoTryPhase.succeeded,
            methods: ordered,
            currentIndex: i,
            winner: _autoTryWinners.winnerFor(winnerKey),
          ));
          unawaited(_quickThroughputCheck(winnerKey, method));
          return;
        }
        if (result == 'cancelled') {
          _setAutoTry(AutoTryState(
              phase: AutoTryPhase.cancelled,
              methods: ordered,
              currentIndex: i,
              detail: '用户断开/取消，未再自动重连'));
          return;
        }
        // 真连失败：记失败、断开残局、短退避后自动换下一个方法。
        _autoTryWinners.recordFailure(winnerKey, method.id);
        await _persistAutoTryWinners();
        await _autoTryDisconnect();
        if (i + 1 < ordered.length) {
          await Future<void>.delayed(autoTryBackoff(i));
        }
      }
      if (token.cancelled) {
        _setAutoTry(AutoTryState(
            phase: AutoTryPhase.cancelled, methods: ordered, detail: '用户断开/取消'));
      } else {
        _setAutoTry(AutoTryState(
          phase: AutoTryPhase.failed,
          methods: ordered,
          detail: '已自动试完 ${ordered.length} 个方法（端点/传输/预设轮换），'
              '换网络/时段再扫，或展开手动列表选',
        ));
      }
    } finally {
      if (mounted) setState(() => _standaloneBusy = false);
    }
  }

  /// 隧道内测速：speed.cloudflare.com 并行流上下行，实测 Mbps 不估算。
  /// 必须已连接（测的是当前隧道出口；单独模式=WARP 日本出口，
  /// 前置模式=链式出口全路径）。结果记到当前端点并参与综合排名。
  Future<void> _speedTest() async {
    if (!widget.controller.snapshot.isConnected) {
      _setNotice('先连接再测速：测速走隧道出口才是真实吞吐，未连接测的是直连宽带。');
      return;
    }
    setState(() { _speedTesting = true; _speedLive = '下载测速中…'; });
    final streams = _warpBuff.speedStreams.clamp(1, 8);
    try {
      final down = await _measureDown(streams);
      if (mounted) setState(() => _speedLive = '上传测速中…');
      final up = await _measureUp(streams);
      final profile = widget.controller.activeProfile;
      // IPv6 节点 key 是 [ipv6]:port，只用 ipv4:port 会记到 .2 回退
      // 地址上，排名永远对不上、还可能串到别的 IPv6 节点。
      final key = warpEndpointKeyForProfile(
          ipv4: profile.endpointIpv4,
          ipv6: profile.endpointIpv6,
          port: profile.endpointPort);
      final result = WarpSpeedResult(
        endpointKey: key, downMbps: down, upMbps: up,
        atMs: DateTime.now().millisecondsSinceEpoch,
      );
      _warpSpeed = <String, WarpSpeedResult>{..._warpSpeed, key: result};
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kWarpSpeedCache,
          jsonEncode(_warpSpeed.values.map((e) => e.toJson()).toList()));
      if (mounted) {
        setState(() =>
            _warpProbes = warpDisplayOrder(_warpProbes, _warpCountry));
      }
      if (_warpBuff.throughputAutoTune) {
        final want = warpAutoTuneConnections(
            current: _warpBuff.masqueConnections, totalMbps: result.totalMbps);
        if (want != _warpBuff.masqueConnections && mounted) {
          _applyWarpBuff(_warpBuff.copyWith(masqueConnections: want));
          await _applyThroughputBuff();
        }
      }
      _setNotice('实测吞吐（${_warpBuff.standalone ? 'WARP 四国出口' : '当前隧道出口'}'
          ' · $streams 并行流）：${result.label}。已记入节点排名（延迟+吞吐综合）。'
          '上限受宽带/线路/服务器决定。');
    } on Object catch (e) {
      _setNotice('测速失败：$e（隧道或测速服务器问题，不显示假数值）');
    } finally {
      if (mounted) setState(() { _speedTesting = false; _speedLive = null; });
    }
  }

  Future<double> _measureDown(int streams) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    var total = 0;
    final sw = Stopwatch()..start();
    try {
      await Future.wait(List<Future<void>>.generate(streams, (_) async {
        final req = await client.getUrl(Uri.parse(
            'https://speed.cloudflare.com/__down?bytes=50000000'));
        final resp = await req.close().timeout(const Duration(seconds: 30));
        await for (final chunk in resp) {
          total += chunk.length;
          if (sw.elapsed > const Duration(seconds: 12)) break;
        }
      }));
    } finally {
      client.close(force: true);
    }
    final secs = sw.elapsedMilliseconds / 1000;
    if (total == 0 || secs <= 0) throw StateError('下载无数据');
    return total * 8 / secs / 1000000;
  }

  Future<double> _measureUp(int streams) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    var total = 0;
    final sw = Stopwatch()..start();
    var sendMs = 0;
    final payload = List<int>.filled(262144, 0x61);
    try {
      await Future.wait(List<Future<void>>.generate(streams, (_) async {
        final req = await client.postUrl(
            Uri.parse('https://speed.cloudflare.com/__up'));
        req.headers.contentType = ContentType.binary;
        for (var i = 0;
            i < 40 && sw.elapsed <= const Duration(seconds: 12);
            i++) {
          req.add(payload);
          total += payload.length;
          await req.flush();
        }
        // Stop the clock when sending finishes: waiting for the server
        // response (up to 30s) is not upload time and would crush the
        // measured rate.
        if (sw.elapsedMilliseconds > sendMs) {
          sendMs = sw.elapsedMilliseconds;
        }
        final resp = await req.close().timeout(const Duration(seconds: 30));
        await resp.drain<void>();
      }));
    } finally {
      client.close(force: true);
    }
    final secs = sendMs / 1000;
    if (total == 0 || secs <= 0) throw StateError('上传无数据');
    return total * 8 / secs / 1000000;
  }

  /// 看门狗（本页开启期间）：10 秒健康检查，当前节点顺序采样 3 次
  /// （并行采样自造排队、抖动失真）。意外断开自动重连；连续 2 轮
  /// 劣化切备用——备用切换前逐个复测（精测+trace 机房复核，trace
  /// 失败失效旧 colo），复测不过换下一个，全不过重连当前。每次
  /// 动作后冷却退避 30→300s 防来回跳；健康一轮清零退避。
  /// 粘性：只是有更好节点不切，持续猎取负责优化。
  void _startWatchdog() {
    _watchdogTimer?.cancel();
    if (!_warpBuff.watchdog) return;
    _watchdogTimer =
        Timer.periodic(const Duration(seconds: 10), (_) => _watchdogTick());
  }

  void _watchdogCooldown() {
    _watchdogActions++;
    _watchdogCooldownUntil = DateTime.now().add(
        Duration(seconds: warpWatchdogCooldownSeconds(_watchdogActions)));
  }

  Future<void> _watchdogTick() async {
    if (_watchdogBusy || !mounted || _autoTry.running) return;
    _watchdogBusy = true;
    try {
      final snap = widget.controller.snapshot;
      final profile = widget.controller.activeProfile;
      final inCooldown = _watchdogCooldownUntil != null &&
          DateTime.now().isBefore(_watchdogCooldownUntil!);
      int? avg;
      var jitter = 0;
      var loss = 0;
      if (snap.isConnected && !inCooldown) {
        final current = _currentProbe();
        final host = current?.candidate.probeHost ??
            warpProbeHostForProfile(
                ipv4: profile.endpointIpv4, ipv6: profile.endpointIpv6);
        final samples = <int>[];
        for (var i = 0; i < 3; i++) {
          final ms = await _tcpOnce(
              host, profile.endpointPort, const Duration(seconds: 1));
          if (ms != null) samples.add(ms);
        }
        loss = (3 - samples.length) * 100 ~/ 3;
        if (samples.isNotEmpty) {
          avg = samples.reduce((a, b) => a + b) ~/ samples.length;
          if (samples.length > 1) {
            var diff = 0;
            for (var i = 1; i < samples.length; i++) {
              diff += (samples[i] - samples[i - 1]).abs();
            }
            jitter = diff ~/ (samples.length - 1);
          }
        }
        final degraded = warpCurrentDegraded(avg, jitter, loss, _warpBuff);
        _watchdogLastAvgMs = avg;
        _watchdogLastJitterMs = jitter;
        _watchdogLastLossPercent = loss;
        _watchdogBad = degraded ? _watchdogBad + 1 : 0;
        if (!degraded) _watchdogActions = 0; // 健康：退避清零
      }
      final action = warpWatchdogDecide(
        expectConnected: _expectConnected,
        isConnected: snap.isConnected,
        isError: snap.phase == ConnectionPhase.error,
        settings: _warpBuff,
        currentAvgMs: avg,
        jitterMs: jitter,
        lossPercent: loss,
        consecutiveBad: _watchdogBad,
        inCooldown: inCooldown,
      );
      switch (action) {
        case WarpWatchdogAction.none:
          break;
        case WarpWatchdogAction.reconnect:
          _watchdogCooldown();
          _setNotice('看门狗：连接意外中断，自动重连中…'
              '（冷却 ${warpWatchdogCooldownSeconds(_watchdogActions)}s 防重连风暴）');
          await _reconnect();
        case WarpWatchdogAction.failover:
          _watchdogBad = 0;
          _watchdogCooldown();
          final ranked = warpAutoRanked(_warpProbes, _warpCountry, _warpBuff);
          final currentKey = _currentProbe()?.candidate.key ??
              warpEndpointKeyForProfile(
                  ipv4: profile.endpointIpv4,
                  ipv6: profile.endpointIpv6,
                  port: profile.endpointPort);
          final backups = warpFailoverBackups(ranked, currentKey).take(3);
          WarpEndpointProbe? chosen;
          for (final backup in backups) {
            if (!mounted) return;
            // 切换前复测备用：精测可达+丢包可控，trace 复核机房；
            // trace 失败失效旧 colo，该备用本轮不选。
            final traceFuture = _traceColo(backup.candidate);
            final fresh = await _preciseWarp(backup.candidate);
            final co = await traceFuture;
            if (!mounted) return;
            if (co != null) {
              _warpCountry[backup.candidate.key] = co;
            } else {
              _warpCountry.remove(backup.candidate.key);
            }
            _warpProbes = warpDisplayOrder(
              <WarpEndpointProbe>[
                for (final p in _warpProbes)
                  if (p.candidate.key != fresh.candidate.key) p,
                fresh,
              ],
              _warpCountry,
            );
            if (fresh.avgMs != null &&
                fresh.lossPercent <= 40 &&
                warpIsTargetColo(co) &&
                (_warpBuff.sameCountry.isEmpty ||
                    warpCountryOfColo(co) == _warpBuff.sameCountry)) {
              chosen = fresh;
              break;
            }
          }
          if (chosen == null) {
            _setNotice('看门狗：当前节点劣化，备用复测均未通过'
                '（不可达/机房未确认），自动重连当前节点');
            await _reconnect();
          } else {
            await _applyWarpCandidate(chosen);
            _setNotice('看门狗：当前节点劣化，备用已复测通过，自动切'
                '${warpColoLabel(_warpCountry[chosen.candidate.key])} '
                '${chosen.candidate.key}（平均 ${chosen.avgMs}ms）并重连'
                '（冷却 ${warpWatchdogCooldownSeconds(_watchdogActions)}s）');
            await _reconnect();
          }
      }
    } on Object {
      // Timer-driven: never let a failed reconnect escape unhandled.
    } finally {
      _watchdogBusy = false;
    }
  }

  void _setWarpAuto(bool v) {
    if (!mounted) return;
    setState(() => _warpAuto = v);
    _warpWatch?.cancel();
    if (v) {
      _expectConnected = widget.controller.snapshot.isConnected;
      _startWatchdog();
    } else {
      // 自动关 = 看门狗停：不留后台重连/故障转移偷偷动作。
      _watchdogTimer?.cancel();
      _expectConnected = false;
      _watchdogBad = 0;
    }
    if (v) {
      unawaited(_applyWarpBest());
      // 每 2 分钟复测：当前端点劣化（粘性防抖大胜）自动切换。
      _warpWatch = Timer.periodic(_warpWatchInterval, (_) async {
        try {
          final ranked = await _probeWarp();
          if (!mounted) return;
          final auto = warpAutoRanked(ranked, _warpCountry, _warpBuff);
          if (auto.isEmpty || auto.first.avgMs == null) return;
          final current = _currentProbe(ranked);
          if (current == null) {
            await _applyWarpBest(silent: true);
            return;
          }
          // 粘性防抖：同一挑战者连续 2 次复测都大胜才换，避免反复重连。
          final bestKey = auto.first.candidate.key;
          _warpBestStreak = bestKey == _warpStreakKey ? _warpBestStreak + 1 : 1;
          _warpStreakKey = bestKey;
          if (warpShouldSwitch(
            current: current,
            best: auto.first,
            ovpnMs: _ovpnBestMs,
            china: _china,
            consecutiveWins: _warpBestStreak,
          )) {
            _warpBestStreak = 0;
            await _applyWarpBest(silent: true);
          }
        } on Object {
          // Periodic retest failures are retried next interval.
        }
      });
    }
  }

  /// 大陆专项 WARP 侧：QUIC/HTTP3 常被封 → MASQUE 切 HTTP/2（TCP 443），
  /// 并自动分配最优端点（避开被封端口，探测选可达的 443/8443/4443）。
  /// 与速度优先冲突：HTTP/2 延迟略高但连接率优先；恢复在高级设置改回自动。
  Future<void> _applyChinaWarp() async {
    // WARP 侧同步抗封锁偏好 H2：否则 _applyWarpBest 按选中节点
    // QUIC 通写回自动竞速，把刚强制的 H2 覆盖掉。
    if (!_warpBuff.preferH2 || _warpBuff.preferH3) {
      _applyWarpBuff(
          _warpBuff.copyWith(preferH2: true, preferH3: false));
    }
    final profile = widget.controller.activeProfile;
    if (profile.transport != TransportPolicy.http2) {
      await widget.controller.saveNetwork(
        profile.copyWith(transport: TransportPolicy.http2),
        changedFields: const <String>['transport'],
      );
    }
    await _applyWarpBest(silent: true);
    _setNotice('抗封锁已生效：WARP 切 HTTP/2/TCP443+端点自动分配'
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
    await _applyWakeLock();
    _setNotice('速度已生效：4M缓冲+DCO+最快加密+探测竞速+WARP H3/H2竞速'
        '+端点优选+DNS竞速+即时重连+WakeLock。费电发热，服务器带宽是上限。');
  }

  /// WakeLock / battery-exemption side effects (Android channel; a no-op
  /// on desktop/old engines via the catch).
  Future<void> _applyWakeLock() async {
    if (!Platform.isAndroid) return;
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
      if (!mounted) return;
      setState(() {
        _ovpn.text = picked.configuration!;
        _probes = const <RemoteProbe>[];
      });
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

  /// 一键拨号（v2.5.0 自动尝试）：只用已公开 remote/TCP/UDP，
  /// 探测对冲竞速选最快 remote，引擎真连（链式出口 stage=connected）
  /// 失败自动换 remote 族/预设/WARP 传输（有界），胜出按网络+服务器记忆。
  Future<void> _dial() async {
    final raw = _ovpn.text.trim();
    if (raw.isEmpty) {
      _setNotice('先粘贴或导入 .ovpn');
      return;
    }
    if (_autoTry.running) return;
    final analysis = _analysis;
    if (analysis == null || analysis.remotes.isEmpty) {
      _setNotice('先粘贴或导入含 remote 的 .ovpn');
      return;
    }
    final token = AutoTryCancelToken();
    _autoTryToken = token;
    setState(() => _busy = true);
    _setAutoTry(const AutoTryState(
        phase: AutoTryPhase.probing, detail: '准备自动尝试计划'));
    try {
      // 已有探测结果供计划排名；新鲜可达性由对冲竞速测，不重复全量探测。
      final ranked = _probes;
      if (token.cancelled || !mounted) return;
      await _refreshNetworkFingerprint();
      final winnerKey = AutoTryWinnerStore.keyFor(
        networkFingerprint: _networkFingerprint,
        serverHost: analysis.remotes.first.host,
      );
      final plan = planOpenVpnAutoTry(
        analysis: analysis,
        probes: ranked,
        currentPreset: _buff.preset,
        mode: _buff.mode,
        currentTransport:
            widget.controller.activeProfile.transport.name,
        winnerId: _autoTryWinners.winnerFor(winnerKey)?.method.id,
      );
      if (plan.isEmpty) {
        _setNotice('无已公开 remote 可拨号（不猜未公开协议/端口）');
        return;
      }
      // 对冲探测：每个 remote 取首个方法竞速（已公开协议真探测），
      // 错峰 250–800ms、并发 ≤3；tls-crypt 不确定不算胜出也不判死，
      // 全不确定/失败仍按计划真连。
      final seenRemotes = <String>{};
      final probeMethods = <AutoTryMethod>[
        for (final m in plan)
          if (seenRemotes
              .add('${m.remoteHost}:${m.remotePort}/${m.remoteProto}'))
            m,
      ].take(6).toList();
      _setAutoTry(AutoTryState(
        phase: AutoTryPhase.probing,
        methods: plan,
        inFlight: probeMethods.take(1).toList(),
        detail: '只用已公开 TCP/UDP，未写明不猜',
      ));
      final hedge = !_buff.probeFirst
          ? null
          : await runHedgedProbe(
        methods: probeMethods,
        token: token,
        perAttemptTimeout: const Duration(seconds: 6),
        onUpdate: (inFlight, started) {
          if (!token.cancelled) {
            _setAutoTry(AutoTryState(
              phase: AutoTryPhase.probing,
              methods: plan,
              currentIndex: (started - 1).clamp(0, plan.length - 1),
              inFlight: inFlight,
              detail: '只用已公开 TCP/UDP，未写明不猜',
            ));
          }
        },
        probe: (method, probeToken) async {
          if (probeToken.cancelled) return null;
          final remote = analysis.remotes.firstWhere(
            (r) =>
                r.host == method.remoteHost &&
                r.port == method.remotePort &&
                effectiveProto(r, analysis) == method.remoteProto,
            orElse: () => analysis.remotes.first,
          );
          final result = await _probeOne(remote, analysis);
          if (result.reachable != true || probeToken.cancelled) return null;
          return AutoTryProbeResult(
            method: method,
            latencyMs: result.latencyMs ?? method.latencyMs ?? 0,
          );
        },
      );
      if (token.cancelled || !mounted) {
        _setAutoTry(AutoTryState(
            phase: AutoTryPhase.cancelled, methods: plan, detail: '用户断开/取消'));
        return;
      }
      final ordered = <AutoTryMethod>[
        if (hedge != null)
          ...plan.where((m) =>
              m.remoteHost == hedge.method.remoteHost &&
              m.remotePort == hedge.method.remotePort &&
              m.remoteProto == hedge.method.remoteProto),
        ...plan.where((m) =>
            hedge == null ||
            m.remoteHost != hedge.method.remoteHost ||
            m.remotePort != hedge.method.remotePort ||
            m.remoteProto != hedge.method.remoteProto),
      ].take(autoTryMaxEngineAttempts).toList();
      final dualPublished = analysis.publishedProtos.length > 1;
      for (var i = 0; i < ordered.length; i++) {
        if (token.cancelled || !mounted) break;
        final method = ordered[i];
        _setAutoTry(AutoTryState(
          phase: AutoTryPhase.connecting,
          methods: ordered,
          currentIndex: i,
          detail: hedge == null
              ? '探测未确认可达，仍按计划真连'
              : '对冲胜出 ${hedge.method.remoteHost}:${hedge.method.remotePort} '
                  '探测 ${hedge.latencyMs}ms',
        ));
        // 预设真参数随方法走；custom 当前档保留用户设置。
        var settings = (_buff.preset == 'custom' &&
                method.presetId == autoTryNormalizePreset(_buff.preset))
            ? _buff
            : ovpnBuffPreset(method.presetId, _buff);
        if (dualPublished && method.remoteProto.isNotEmpty) {
          settings = settings.copyWith(preferProto: method.remoteProto);
        }
        // 排名：胜出 remote 第一，其后同族探测名次（只重排已公开）。
        final chosen = analysis.remotes.where((r) =>
            r.host == method.remoteHost &&
            r.port == method.remotePort &&
            effectiveProto(r, analysis) == method.remoteProto);
        final seenRemoteKeys = <String>{};
        bool freshRemote(OvpnRemote r) => seenRemoteKeys
            .add('${r.host}:${r.port}/${effectiveProto(r, analysis)}');
        final rankedRemotes = <OvpnRemote>[
          for (final r in chosen)
            if (freshRemote(r)) r,
          for (final p in ranked)
            if (freshRemote(p.remote)) p.remote,
          for (final r in analysis.remotes)
            if (freshRemote(r)) r,
        ];
        // 链引擎白名单导入：必须用链专用生成，外部客户端版整份导入
        // 会因 sndbuf/hand-window/dhcp-option 等未知指令被拒。
        final (config, dropped) =
            buildChainOvpn(raw, settings, rankedRemotes: rankedRemotes);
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
          _autoTryWinners.recordFailure(winnerKey, method.id);
          _setNotice('方法 ${i + 1}/${ordered.length} 导入失败：'
              '${result.error ?? '无预览'}（需账号密码请到链式出口页补凭据），'
              '自动换下一个方法');
          continue;
        }
        final profile = widget.controller.activeProfile;
        final saved = await widget.controller.saveNetwork(
          profile.copyWith(
            killSwitch: settings.killSwitch,
            chainExit: ChainExitSettings(
              enabled: true,
              source: ChainSource.openvpnCustom,
              profileId: preview.id,
              revision: preview.revision,
            ),
            vpnGate: profile.vpnGate.copyWith(enabled: false),
            transport: method.mode == 'warp' && method.transport.isNotEmpty
                ? _transportPolicyOf(method.transport)
                : profile.transport,
          ),
          changedFields: <String>[
            'chain_exit', 'vpn_gate', 'kill_switch',
            if (method.mode == 'warp' && method.transport.isNotEmpty)
              'transport',
          ],
        );
        if (!saved) {
          _autoTryWinners.recordFailure(winnerKey, method.id);
          continue;
        }
        await _autoTryDisconnect();
        if (token.cancelled || !mounted) break;
        await widget.controller.connectOrDisconnect();
        final outcome = await _waitAutoTryConnected(
          requireChain: true,
          token: token,
          timeout: const Duration(seconds: 35),
        );
        if (outcome == 'connected') {
          if (mounted) setState(() => _buff = settings);
          await _save();
          _autoTryWinners.recordSuccess(
            winnerKey,
            method,
            latencyMs: (hedge != null &&
                    hedge.method.remoteHost == method.remoteHost &&
                    hedge.method.remotePort == method.remotePort)
                ? hedge.latencyMs
                : method.latencyMs,
            nowMs: DateTime.now().millisecondsSinceEpoch,
          );
          await _persistAutoTryWinners();
          _setAutoTry(AutoTryState(
            phase: AutoTryPhase.succeeded,
            methods: ordered,
            currentIndex: i,
            winner: _autoTryWinners.winnerFor(winnerKey),
          ));
          if (dropped.isNotEmpty) {
            _setNotice('${_autoTry.statusLine}；链内调整 ${dropped.length} 项：'
                '${dropped.first}');
          }
          unawaited(_quickThroughputCheck(winnerKey, method));
          return;
        }
        if (outcome == 'cancelled') {
          _setAutoTry(AutoTryState(
              phase: AutoTryPhase.cancelled,
              methods: ordered,
              currentIndex: i,
              detail: '用户断开/取消，未再自动重连'));
          return;
        }
        _autoTryWinners.recordFailure(winnerKey, method.id);
        await _persistAutoTryWinners();
        await _autoTryDisconnect();
        if (i + 1 < ordered.length) {
          await Future<void>.delayed(autoTryBackoff(i));
        }
      }
      if (token.cancelled) {
        _setAutoTry(AutoTryState(
            phase: AutoTryPhase.cancelled, methods: ordered, detail: '用户断开/取消'));
      } else {
        _setAutoTry(AutoTryState(
          phase: AutoTryPhase.failed,
          methods: ordered,
          detail: '已自动试完 ${ordered.length} 个方法'
              '（remote 族/预设/传输轮换，只用已公开协议）；'
              '看日志诊断或换配置/网络再试',
        ));
      }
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

  void _setWarpSort(WarpDisplaySort sort) {
    if (sort == _warpSort) return;
    setState(() => _warpSort = sort);
    unawaited(
      SharedPreferences.getInstance().then(
        (prefs) => prefs.setString(_kWarpDisplaySort, sort.name),
      ),
    );
  }

  void _toggleWarpGroup(String key) {
    setState(() {
      if (!_warpExpandedGroups.remove(key)) _warpExpandedGroups.add(key);
    });
  }

  Widget _group(String title, List<Widget> children) {
    return ExpansionTile(
      // Sections are lazy slivers now: PageStorage keeps a group's
      // expansion when it scrolls out of the cache and back.
      key: PageStorageKey<String>('ovpn-buff-group-$title'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: EdgeInsets.zero,
      title: Text(title),
      children: children,
    );
  }


  /// 节点列表本体：配置页内嵌与 Buff WARP调试共用同一组件。
  Widget _warpNodeList({required bool showWhenEmpty}) {
    final profile = widget.controller.activeProfile;
    return WarpNodeListSection(
      probes: _warpProbes,
      coloByKey: _warpCountry,
      speedByKey: _warpSpeed,
      settings: _warpBuff,
      sort: _warpSort,
      currentEndpointKey: warpEndpointKeyForProfile(
        ipv4: profile.endpointIpv4,
        ipv6: profile.endpointIpv6,
        port: profile.endpointPort,
      ),
      expandedGroups: _warpExpandedGroups,
      visiblePerGroup: _warpVisiblePerGroup,
      showOthers: _warpShowOthers,
      showWhenEmpty: showWhenEmpty,
      onSort: _setWarpSort,
      onCountryFilter: (v) =>
          _applyWarpBuff(_warpBuff.copyWith(sameCountry: v)),
      onToggleGroup: _toggleWarpGroup,
      onSelect: (probe) => unawaited(_applyWarpCandidate(probe)),
      onShowMore: () => setState(() => _warpVisiblePerGroup += 24),
      onShowLess: () => setState(() => _warpVisiblePerGroup = 12),
      onToggleOthers: () =>
          setState(() => _warpShowOthers = !_warpShowOthers),
    );
  }

  Future<void> _clearWarpProbeCache() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kWarpProbeCache);
    await prefs.remove(_kWarpSpeedCache);
    if (!mounted) return;
    setState(() {
      _warpProbes = const <WarpEndpointProbe>[];
      _warpCountry = <String, String>{};
      _warpSpeed = <String, WarpSpeedResult>{};
    });
    _setNotice('探测缓存已清除，下次探测强制重猎四国节点。');
  }

  /// 配置页内嵌段（预览顺序）：自动尝试 → 国家筛选/排列/达标四国
  /// 分组（节点列表本体）→ 端点卡。按钮真跑本状态机的自动尝试与
  /// 极速探测，状态行显示真实进度/通知，不用示意值。
  Widget _embeddedConfigSection(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    if (!_loaded) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 32),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final profile = widget.controller.activeProfile;
    final transportLabel = switch (profile.transport) {
      TransportPolicy.automatic => '自动（H3/H2 竞速）',
      TransportPolicy.http3 => 'H3/QUIC',
      TransportPolicy.http2 => 'H2/TCP',
    };
    void openBuff() => Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (_) => OpenVpnBuffScreen(controller: widget.controller),
          ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Panel(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                '自动尝试',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              ValueListenableBuilder<String?>(
                valueListenable: _notice,
                builder: (context, notice, _) => Text(
                  _autoTry.phase != AutoTryPhase.idle
                      ? _autoTry.statusLine
                      : notice ??
                          '并行竞速尝试方法 / 传输 / 端点，≤50ms 优先，'
                              '最快成功者胜出并记住赢家，不用手动来回切换。',
                  style: theme.textTheme.bodySmall?.copyWith(color: muted),
                ),
              ),
              const SizedBox(height: 12),
              FilledButton(
                key: const ValueKey('profiles-auto-try'),
                onPressed: (_standaloneBusy || _warpProbing)
                    ? null
                    : _connectStandalone,
                child: Text(
                  _standaloneBusy
                      ? '自动尝试连接中…'
                      : '⚡ 一键四国节点直连（自动尝试 · ≤50ms 优先）',
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton(
                key: const ValueKey('profiles-warp-probe'),
                onPressed: _warpProbing
                    ? (_warpHuntSilent || _warpHuntCancel
                        ? null
                        : _cancelWarpHunt)
                    : () => unawaited(_probeWarp()),
                child: Text(
                  _warpProbing
                      ? (_warpHuntCancel ? '取消中…' : '取消探测')
                      : '极速探测（四国）',
                ),
              ),
              if (_autoTry.running) ...<Widget>[
                const SizedBox(height: 10),
                OutlinedButton(
                  onPressed: _cancelAutoTry,
                  child: const Text('取消自动尝试'),
                ),
              ],
              if (_huntProgress != null) ...<Widget>[
                const SizedBox(height: 10),
                LinearProgressIndicator(
                  value: _warpProbing
                      ? _huntProgress!.fraction
                      : (_huntProgress!.stage == WarpHuntStage.done
                          ? 1
                          : _huntProgress!.fraction),
                  minHeight: 4,
                ),
                const SizedBox(height: 4),
                Text(
                  _huntProgress!.summaryZh(
                    scope: _warpBuff.sameCountry.isEmpty
                        ? '四国'
                        : _warpBuff.sameCountry,
                    targetMs: _warpBuff.targetMs,
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(color: muted),
                ),
              ],
              const SizedBox(height: 10),
              Text(
                '探测为实测：最低 / 中位 / 平均 / p95 / 抖动 / 丢包 + QUIC 可达 + IPv6。'
                '达标 ≤50ms 置顶，未达标如实分开，其他机房折叠。',
                style: theme.textTheme.bodySmall?.copyWith(color: muted),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        _warpNodeList(showWhenEmpty: true),
        const SizedBox(height: 14),
        ContentGroup(
          title: '端点',
          children: <Widget>[
            LinkRow(
              icon: LucideIcons.waypoints,
              title: '端点选择',
              subtitle: '自动选择 / 自定义 / 手动',
              value: profile.endpointSelection ==
                      EndpointSelection.automatic
                  ? '自动选择'
                  : '${profile.endpointIpv4}:${profile.endpointPort}',
              onTap: openBuff,
            ),
            LinkRow(
              icon: LucideIcons.waypoints,
              title: '传输协议',
              value: transportLabel,
              onTap: openBuff,
            ),
            LinkRow(
              icon: LucideIcons.waypoints,
              title: '端点 IP 偏好',
              value: _warpBuff.ipv6Prefer ? 'IPv6 优先' : '自动',
              onTap: openBuff,
            ),
            LinkRow(
              key: const ValueKey('profiles-clear-probe-cache'),
              icon: LucideIcons.trash2,
              title: '清除探测缓存',
              subtitle: '强制重新猎取四国节点',
              onTap: () => unawaited(_clearWarpProbeCache()),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.embeddedConfig) return _embeddedConfigSection(context);
    final theme = Theme.of(context);
    final analysis = _analysis;
    final conflicts = ovpnBuffConflicts(_buff, analysis);
    // Sections feed a lazy SliverList below: this page is very long, so
    // off-screen groups must not build/layout/paint on every rebuild
    // (a shrink-wrapped PanelStack inside the page column built them all).
    final sections = !_loaded
        ? const <Widget>[]
        : <Widget>[
            ValueListenableBuilder<String?>(
              valueListenable: _notice,
              builder: (context, notice, _) => notice == null
                  ? const SizedBox.shrink()
                  : Padding(
                      // Owns the gap below it; the sliver separator after
                      // this section is zero-height (see itemBuilder).
                      padding: const EdgeInsets.only(bottom: 16),
                      child: ContentGroup(
                        title: '状态',
                        children: <Widget>[
                          ContentSection(
                            padding: RowInsets.row,
                            child: Text(notice),
                          ),
                        ],
                      ),
                    ),
            ),
            if (_autoTry.phase != AutoTryPhase.idle)
              ContentGroup(
                title: '自动尝试',
                hint: '探测并行对冲竞速（错峰250–800ms、并发≤3、先成功者胜出并取消败者）；'
                    '引擎真连失败自动换端点/传输/预设/remote族，有界次数，胜出按网络+服务器记忆。',
                children: <Widget>[
                  ContentSection(
                    padding: RowInsets.row,
                    children: <Widget>[
                      Text(_autoTry.statusLine),
                      if (_autoTry.running) ...<Widget>[
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          onPressed: _cancelAutoTry,
                          icon: const Icon(LucideIcons.x, size: 16),
                          label: const Text('取消自动尝试'),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ContentGroup(
              title: '调试分类',
              children: <Widget>[
                ContentSection(
                  padding: RowInsets.row,
                  children: <Widget>[
                    SegmentedButton<int>(
                      segments: const <ButtonSegment<int>>[
                        ButtonSegment<int>(value: 0, label: Text('WARP调试')),
                        ButtonSegment<int>(value: 1, label: Text('Open调试')),
                      ],
                      selected: <int>{_tab},
                      onSelectionChanged: (v) =>
                          setState(() => _tab = v.first),
                    ),
                  ],
                ),
              ],
            ),
            if (_tab == 1)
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

            if (_tab == 0)
            ContentGroup(
              title: 'WARP 端点专项（链式 OpenVPN 命脉）',
              hint: '硬条件：日韩台港节点+≤50ms+高吞吐+高稳定。真穷举 4098 组合（排除 .0/.255）缓存优先+端口/网段/IPv6 交错流水线快筛，trace 验四国机房，国家分组延迟排行，手动选择；达标=最低/平均/丢包三项过；持续猎取猎到达标自动切换。anycast 落点由线路路由决定，猎不到如实显示最优，不假标。'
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
                    _chips<String>(
                      '使用模式',
                      '前置：WARP→OpenVPN 链式；单独节点：WARP 四国节点本身就是出口，不用链式也能连。',
                      const <(String, String)>[
                        ('front', '前置模式（链式）'),
                        ('standalone', '单独节点模式'),
                      ],
                      _warpBuff.useMode,
                      (v) => _applyWarpBuff(_warpBuff.copyWith(useMode: v)),
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        FilledButton.icon(
                          onPressed: (_standaloneBusy || _warpProbing)
                              ? null
                              : _connectStandalone,
                          icon: const Icon(LucideIcons.zap, size: 16),
                          label: Text(_standaloneBusy
                              ? '自动尝试连接中…'
                              : '⚡ 一键四国节点直连（自动尝试·≤50ms优先）'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _speedTesting ? null : _speedTest,
                          icon: const Icon(LucideIcons.gauge, size: 16),
                          label: Text(_speedTesting
                              ? (_speedLive ?? '测速中…')
                              : '测速上下行（隧道内实测）'),
                        ),
                        OutlinedButton.icon(
                          onPressed: () async {
                            final ok = await _applyThroughputBuff();
                            _setNotice(ok
                                ? '吞吐 Buff 已写入引擎：MASQUE ${_warpBuff.masqueConnections} 并行 · '
                                    'MTU $_effectiveMtu · ${_congestionAlgo.label}'
                                    '${widget.controller.snapshot.isConnected ? '，重连后生效' : '，连接即生效'}'
                                : '保存失败：${widget.controller.lastError ?? ''}');
                          },
                          icon: const Icon(LucideIcons.gauge, size: 16),
                          label: const Text('应用吞吐 Buff'),
                        ),
                      ],
                    ),
                    _switch('自动分配+劣化切换',
                        '开：立即选最优，每 5 分钟复测，粘性防抖（连续 2 次大胜才换），当前不可达立即转移；连接中切换需重连。',
                        _warpAuto, _setWarpAuto),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        OutlinedButton.icon(
                          onPressed: _warpProbing
                              ? (_warpHuntSilent || _warpHuntCancel
                                  ? null
                                  : _cancelWarpHunt)
                              : _probeWarp,
                          icon: Icon(
                              _warpProbing
                                  ? LucideIcons.x
                                  : LucideIcons.radar,
                              size: 16),
                          label: Text(_warpProbing
                              ? (_warpHuntCancel
                                  ? '取消中…'
                                  : _warpHuntSilent
                                      ? '后台探测中…'
                                      : '取消探测')
                              : '探测 WARP 节点'),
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
                    if (_huntProgress != null) ...<Widget>[
                      const SizedBox(height: 8),
                      LinearProgressIndicator(
                        value: _warpProbing
                            ? _huntProgress!.fraction
                            : (_huntProgress!.stage == WarpHuntStage.done
                                ? 1
                                : _huntProgress!.fraction),
                        minHeight: 4,
                      ),
                      Text(
                        _huntProgress!.summaryZh(
                          scope: _warpBuff.sameCountry.isEmpty
                              ? '四国'
                              : _warpBuff.sameCountry,
                          targetMs: _warpBuff.targetMs,
                        ),
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                    Builder(builder: (context) {
                      final cooldownUntil = _watchdogCooldownUntil;
                      final cooldownLeft = cooldownUntil == null
                          ? 0
                          : cooldownUntil
                              .difference(DateTime.now())
                              .inSeconds
                              .clamp(0, 3600);
                      final health = warpSessionHealth(
                        expectConnected: _expectConnected ||
                            widget.controller.snapshot.isConnected,
                        isConnected:
                            widget.controller.snapshot.isConnected,
                        isError: widget.controller.snapshot.phase ==
                            ConnectionPhase.error,
                        settings: _warpBuff,
                        currentAvgMs: _watchdogLastAvgMs,
                        jitterMs: _watchdogLastJitterMs,
                        lossPercent: _watchdogLastLossPercent,
                        consecutiveBad: _watchdogBad,
                        cooldownSecondsRemaining: cooldownLeft,
                      );
                      return Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          '会话健康：${health.labelZh} · ${health.detailZh}',
                          style: theme.textTheme.bodySmall,
                        ),
                      );
                    }),
                    if (_warpProbes.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 8),
                      Text(
                        '故障转移名单（当前劣化/断开时按序复测顶上，理由=实测排名）：\n'
                        '${warpFailoverList(_warpProbes.where((p) => warpIsTargetColo(_warpCountry[p.candidate.key]) && (_warpBuff.sameCountry.isEmpty || warpCountryOfColo(_warpCountry[p.candidate.key]) == _warpBuff.sameCountry)).toList()).asMap().entries.map((e) {
                          final p = e.value;
                          return '${e.key + 1}. ${p.candidate.key} · '
                              '${warpColoLabel(_warpCountry[p.candidate.key])} · '
                              '${p.quicOk ? 'H3' : 'H2'} · 最低 ${p.minMs ?? '-'}ms/中位 ${p.medianMs ?? '-'}ms · '
                              '抖动 ${p.jitterMs}ms · 丢包 ${p.lossPercent}%'
                              '${warpIsQualified(p, _warpBuff.targetMs) ? ' · ⚡达标' : ' · 未达标'}';
                        }).join('\n')}',
                        style: theme.textTheme.bodySmall,
                      ),
                      if (_currentProbe() case final current?)
                        Text(
                          '当前节点实测：${current.candidate.key} · '
                          '${warpColoLabel(_warpCountry[current.candidate.key])} · '
                          '${current.quicOk ? 'H3/QUIC实测通' : 'H2/TCP'} · '
                          '最低 ${current.minMs ?? '-'}ms · 中位 ${current.medianMs ?? '-'}ms · '
                          '平均 ${current.avgMs ?? '-'}ms · p95 ${current.p95Ms ?? '-'}ms · '
                          '抖动 ${current.jitterMs}ms · 丢包 ${current.lossPercent}% · '
                          '吞吐 ${_warpSpeed[current.candidate.key] != null && warpSpeedFresh(_warpSpeed[current.candidate.key]!, DateTime.now().millisecondsSinceEpoch) ? '实测 ${_warpSpeed[current.candidate.key]!.label}' : '未测速（不估算）'}'
                          ' · ${current.verificationBadge}',
                          style: theme.textTheme.bodySmall,
                        ),
                      const SizedBox(height: 10),
                      // 节点列表本体与配置页共用同一组件
                      // （筛选/9 种排列/达标四国分组/手动选择）。
                      _warpNodeList(showWhenEmpty: false),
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
            if (_tab == 0)
            ContentGroup(
              title: 'WARP 真优化（与 TCP/UDP 同时生效）',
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
                            onSelected: (_) => _applyWarpBuff(
                                warpBuffPreset(preset.$1, _warpBuff),
                                preset: true),
                          ),
                      ],
                    ),
                    _switch('50ms 狩猎（穷举扩候选）',
                        '真穷举：全段×7端口+IPv6 共 4098 组合，交错流水线快筛+trace 验四国机房+精测；达不到如实显示最优。',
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
                    _chips<String>('机房筛选（trace 实测）',
                        '只认日韩台港；选单国只看该国。',
                        const <(String, String)>[('', '四国'), ('日本', '日本'), ('韩国', '韩国'), ('台湾', '台湾'), ('香港', '香港')],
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
                    _chips<int>('并行探测', '快筛并发严格按此项（流水线分块+入围即精测）；并发越高快筛越快但自造排队延迟，达标只认精测+机房实测。',
                        const <(int, String)>[(8, '8'), (16, '16'), (24, '24'), (32, '32')],
                        _warpBuff.parallel,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(parallel: v))),
                    _chips<int>('MASQUE 并行连接',
                        '引擎真参数：并行连接越多吞吐越高（上限 8），也更耗电；日常 4，极速 6-8。点「应用吞吐 Buff」或一键连接生效。',
                        const <(int, String)>[(1, '1'), (2, '2'), (4, '4'), (6, '6'), (8, '8')],
                        _warpBuff.masqueConnections,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(masqueConnections: v))),
                    _chips<int>('隧道 MTU',
                        '越大协议开销越小；过大线路分片/黑洞。1400 吞吐档，1360 稳定档，1280 保命档。',
                        const <(int, String)>[(1280, '1280'), (1360, '1360'), (1400, '1400'), (1420, '1420')],
                        _warpBuff.mtu,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(mtu: v))),
                    _chips<String>('拥塞控制',
                        'QUIC/H3 拥塞算法：BBRv3 抢带宽强、丢包网吞吐高；Cubic 稳。H2 走 TCP 自身算法。',
                        const <(String, String)>[('bbr3', 'BBRv3'), ('bbr', 'BBRv2'), ('cubic', 'Cubic'), ('reno', 'Reno')],
                        _warpBuff.congestion,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(congestion: v))),
                    _chips<int>('测速并行流',
                        '测速时并行流数，越多越能跑满上下行（实测不估算）。',
                        const <(int, String)>[(1, '1'), (2, '2'), (4, '4'), (8, '8')],
                        _warpBuff.speedStreams,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(speedStreams: v))),
                    _switch('看门狗（高稳定）',
                        '10 秒健康检查（顺序采样）：意外断开自动重连，当前节点连续劣化时备用先复测再切，动作后冷却退避防来回跳。本页开启期间工作。',
                        _warpBuff.watchdog,
                        (v) {
                          _applyWarpBuff(_warpBuff.copyWith(watchdog: v));
                          if (v) {
                            _expectConnected =
                                widget.controller.snapshot.isConnected;
                            _startWatchdog();
                          } else {
                            _watchdogTimer?.cancel();
                          }
                        }),
                    _switch('自动故障转移（四国备用）',
                        '当前节点不可达/丢包/抖动爆表时切排名下一个四国节点，不切其他机房。',
                        _warpBuff.autoFailover,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(autoFailover: v))),
                    _switch('自动重连',
                        '连接意外中断/报错时看门狗自动重连。',
                        _warpBuff.autoReconnect,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(autoReconnect: v))),
                    _switch('后台持续猎四国 ≤50ms',
                        '本页开启期间每 2 分钟后台穷举复扫，不打扰当前连接；猎到更优才动。',
                        _warpBuff.continuousHunt,
                        (v) {
                          _applyWarpBuff(_warpBuff.copyWith(continuousHunt: v));
                          _startContinuousHunt();
                        }),
                    _switch('猎到 ≤50ms 自动切换',
                        '四国节点达标且优于当前时自动切换（连接中重连），不切其他机房。',
                        _warpBuff.autoSwitchTarget,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(autoSwitchTarget: v))),
                    _switch('MTU 自动选',
                        '按实测丢包/抖动选 1420/1400/1360/1280（Dart 层测不了 PMTU，不假装实测）。',
                        _warpBuff.mtuAuto,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(mtuAuto: v))),
                    _switch('吞吐自动调',
                        '测速 8 流跑满；总吞吐低自动升 MASQUE 并行至 8。',
                        _warpBuff.throughputAutoTune,
                        (v) => _applyWarpBuff(_warpBuff.copyWith(throughputAutoTune: v))),
                    for (final c in warpBuffConflicts(_warpBuff))
                      Text('⚠ $c', style: theme.textTheme.bodySmall),
                  ],
                ),
              ],
            ),
            if (_tab == 1)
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
                        // Probe results belong to the previous config:
                        // keeping them would rank/dial the new config
                        // by a stale remote list.
                        setState(() => _probes = const <RemoteProbe>[]);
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
                          label: Text(_busy ? '自动尝试拨号中…' : '一键拨号（自动尝试）'),
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
            if (_tab == 1)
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
                          ' · ${_probes[i].detail}'
                          '\n   为什么排这里：${remoteProbeExplanation(_probes[i], china: _china, chainViaWarp: _buff.mode == 'warp')}',
                          style: theme.textTheme.bodySmall,
                        ),
                      Text(
                        '实测最优 remote：${_probes.first.label} · '
                        '${_probes.first.reachable == true ? '直连 ${_probes.first.latencyMs}ms' : _probes.first.reachable == null ? '不确定（不判死）' : '直连不可达'}'
                        '${_probes.first.dnsMs != null ? ' · DNS ${_probes.first.dnsMs}ms' : ''}'
                        '（仅配置已公开协议/端口，未公开不猜）',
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
            if (_tab == 1)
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
            if (_tab == 1)
            ContentGroup(
              title: 'OpenVPN 真优化（TCP/UDP）',
              hint: '不是模式：优化默认全开并真写进生成配置；开关可关，冲突自动跳过。',
              children: <Widget>[
                ContentSection(
                  padding: RowInsets.row,
                  children: <Widget>[
                      Wrap(
                        spacing: 6, runSpacing: 6,
                        children: <Widget>[
                          for (final preset in ovpnBuffPresets)
                            ChoiceChip(
                              visualDensity: VisualDensity.compact,
                              label: Text(preset.$2),
                              selected: _buff.preset == preset.$1,
                              onSelected: (_) => _apply(
                                  ovpnBuffPreset(preset.$1, _buff),
                                  preset: true),
                            ),
                        ],
                      ),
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
                          (15, '15s'),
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
                          const <(int, String)>[(0, '不写'), (64, '64'), (256, '256'), (512, '512'), (1024, '1024')],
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
        ];
    return SubPage(
      title: 'OpenVPN 优化 · ゼロ',
      backLabel: widget.controller.strings.get('back'),
      subtitle: 'WARP 日韩台港节点：前置链式 / 单独节点直连 · 真优化',
      slivers: !_loaded
          ? const <Widget>[
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(child: CircularProgressIndicator()),
                ),
              ),
            ]
          : <Widget>[
              SliverList.builder(
                // Sections interleaved with the 16dp gap PanelStack used;
                // the first gap lives inside the notice section, so a
                // missing notice leaves no stray space at the top.
                itemCount: sections.length * 2 - 1,
                itemBuilder: (context, index) => index.isOdd
                    ? SizedBox(height: index == 1 ? 0 : 14)
                    : sections[index ~/ 2],
              ),
            ],
    );
  }
}
