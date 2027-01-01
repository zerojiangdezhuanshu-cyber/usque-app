import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_models.dart';
import '../models/chain_exit_reputation.dart';
import '../models/openvpn_buff.dart';
import '../models/professional_center.dart';
import '../models/warp_endpoint_auto.dart';
import '../services/chain_exit_reputation_store.dart';
import '../state/app_controller.dart';
import '../widgets/common.dart';
import '../widgets/zero_tools_section.dart';
import 'advanced_settings_screen.dart';
import 'chain_proxy_screen.dart';
import 'diagnostics_screen.dart';
import 'geo_direct_settings_screen.dart';
import 'network_quality_screen.dart';
import 'openvpn_buff_screen.dart';
import 'per_app_proxy_screen.dart';

/// Professional Center (v2.5.0): one visible page for the measured
/// core values — transport RTT/jitter/loss, live rates, WARP probe +
/// speed-test results, OpenVPN/chain stage — plus health, failover
/// policy, reputation, routing tester, DNS posture and entries to
/// the existing managers. OLED pure black, white micro-glow only.
/// Every number is real snapshot/cache data; unmeasured = "未测".
class ProfessionalCenterScreen extends StatefulWidget {
  const ProfessionalCenterScreen({required this.controller, super.key});

  final AppController controller;

  @override
  State<ProfessionalCenterScreen> createState() =>
      _ProfessionalCenterScreenState();
}

class _ProfessionalCenterScreenState extends State<ProfessionalCenterScreen> {
  AppController get controller => widget.controller;

  FailoverPolicy _policy = FailoverPolicy.balanced;
  WarpProbeSummary _probes = const WarpProbeSummary(
    probes: [],
    coloByKey: {},
    freshestAtMs: null,
  );
  List<WarpSpeedResult> _speedHistory = const [];
  ChainExitReputationBook _reputation = ChainExitReputationBook();
  OvpnBuffSettings _ovpnBuff = const OvpnBuffSettings();
  WarpBuffSettings _warpBuff = const WarpBuffSettings();
  bool _loaded = false;
  final TextEditingController _routeInput = TextEditingController();
  RoutingVerdict? _verdict;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _routeInput.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final SharedPreferences prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } on Object {
      if (mounted) setState(() => _loaded = true);
      return;
    }
    String? safeGet(String key) {
      try {
        return prefs.getString(key);
      } on Object {
        return null;
      }
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var warpBuff = const WarpBuffSettings();
    var ovpnBuff = const OvpnBuffSettings();
    try {
      final raw = safeGet(kWarpBuffKey);
      if (raw != null) warpBuff = WarpBuffSettings.fromJson(jsonDecode(raw));
    } on Object {
      // Corrupt save: defaults, same as the Buff page.
    }
    try {
      final raw = safeGet('zero_ovpn_buff');
      if (raw != null) ovpnBuff = OvpnBuffSettings.fromJson(jsonDecode(raw));
    } on Object {
      // Corrupt save: defaults, same as the Buff page.
    }
    final storedPolicy = safeGet(kProfessionalFailoverPolicyKey);
    final reputation = await ChainExitReputationStore.load();
    if (!mounted) return;
    setState(() {
      _warpBuff = warpBuff;
      _ovpnBuff = ovpnBuff;
      _policy = storedPolicy == null
          ? FailoverPolicy.inferFromWarpBuff(warpBuff)
          : FailoverPolicy.parse(storedPolicy);
      _probes = parseWarpProbeCache(safeGet(kWarpProbeCacheKey), nowMs);
      _speedHistory = parseSpeedHistory(safeGet(kWarpSpeedCacheKey), nowMs);
      _reputation = reputation;
      _loaded = true;
    });
  }

  Future<void> _refresh() async {
    await controller.refreshSnapshot(silent: true);
    await _load();
  }

  Future<void> _setPolicy(FailoverPolicy policy) async {
    if (!_loaded) return;
    setState(() => _policy = policy);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kProfessionalFailoverPolicyKey, policy.name);
    // Mirror into the existing WARP Buff switches the watchdog reads,
    // preserving every other Buff value exactly as saved.
    final switches = policy.warpBuffSwitches;
    final next = _warpBuff.copyWith(
      failover: switches['failover'],
      watchdog: switches['watchdog'],
      autoFailover: switches['autoFailover'],
      autoReconnect: switches['autoReconnect'],
      sticky: switches['sticky'],
    );
    await prefs.setString(kWarpBuffKey, jsonEncode(next.toJson()));
    if (mounted && _policy == policy) {
      setState(() => _warpBuff = next);
      _snack('自动故障转移策略已保存：${policy.label}（已同步 WARP Buff 开关）');
    }
  }

  void _snack(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _copyDiagnostics() async {
    final text = buildSanitizedDiagnostics(
      snapshot: controller.snapshot,
      profile: controller.activeProfile,
      perApp: controller.perAppProxy,
      failoverPolicy: _policy,
      now: DateTime.now(),
    );
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) _snack('脱敏诊断摘要已复制（不含密钥/配置原文）');
  }

  void _open(Widget page) => Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: AnimatedBuilder(
          animation: controller,
          builder: (context, _) {
            final snapshot = controller.snapshot;
            final profile = controller.activeProfile;
            return ListView(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 26),
              children: [
                _header(),
                const SizedBox(height: 18),
                _hero(snapshot),
                const SizedBox(height: 14),
                _transportCard(snapshot),
                const SizedBox(height: 14),
                _warpCard(),
                const SizedBox(height: 14),
                _openVpnCard(snapshot, profile),
                const SizedBox(height: 14),
                _reputationCard(),
                const SizedBox(height: 14),
                _failoverCard(),
                const SizedBox(height: 14),
                _healthCard(snapshot, profile),
                const SizedBox(height: 14),
                _routingCard(profile),
                const SizedBox(height: 14),
                _dnsCard(profile),
                const SizedBox(height: 14),
                _entriesCard(profile),
                const SizedBox(height: 14),
                _diagnosticsCard(),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _header() => Row(
    children: [
      IconButton(
        onPressed: () => Navigator.of(context).maybePop(),
        icon: const Icon(LucideIcons.arrowLeft, color: Colors.white),
        tooltip: '返回',
      ),
      const Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '专业中心',
              style: TextStyle(
                color: Colors.white,
                fontSize: 26,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.2,
              ),
            ),
            Text(
              'PROFESSIONAL CENTER · v5.2.0 · 实测值优先，未测不估算',
              style: TextStyle(color: Colors.white54, fontSize: 11),
            ),
          ],
        ),
      ),
      IconButton(
        onPressed: () => unawaited(_refresh()),
        icon: const Icon(LucideIcons.refreshCw, color: Colors.white),
        tooltip: '刷新实测值',
      ),
    ],
  );

  // -- Hero: grade + live rates + session, all from the snapshot. --
  Widget _hero(EngineSnapshot snapshot) {
    final quality = assessConnectionQuality(snapshot);
    final exit = snapshot.exit;
    return _Card(
      glow: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Preview score dial: 104px ring, score/100 inside.
              // No samples = no score, ring stays empty (not estimated).
              SizedBox(
                width: 104,
                height: 104,
                child: CustomPaint(
                  painter: _ScoreDialPainter(quality.score),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          quality.score?.toString() ?? '—',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 30,
                            fontWeight: FontWeight.w800,
                            height: 1,
                          ),
                        ),
                        const Text(
                          '/ 100',
                          style: TextStyle(color: Colors.white54, fontSize: 11),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '健康仪表盘',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      quality.score == null
                          ? '连接质量评级 · 无样本不打分'
                          : '连接质量 ${quality.score}/100 · ${quality.grade.label}',
                      style: const TextStyle(
                        color: Colors.white60,
                        fontSize: 12.5,
                        height: 1.65,
                      ),
                    ),
                    Text(
                      '连接质量评级 · 引擎网络质量样本 · 不是估算',
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 12.5,
                        height: 1.65,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            quality.reasons.join(' · '),
            style: const TextStyle(color: Colors.white54, fontSize: 12),
          ),
          const SizedBox(height: 16),
          _metricGrid([
            ('下载速率', formatProfessionalRate(snapshot.downloadBytesPerSecond)),
            ('上传速率', formatProfessionalRate(snapshot.uploadBytesPerSecond)),
            ('会话时长', formatSessionDuration(snapshot.connectedAt, DateTime.now())),
            ('重连次数', '${snapshot.reconnectCount}'),
            (
              '出口',
              [
                if (exit.country?.isNotEmpty ?? false) exit.country!,
                if (exit.city?.isNotEmpty ?? false) exit.city!,
                if ((exit.ipv4?.isNotEmpty ?? false) ||
                    (exit.ipv6?.isNotEmpty ?? false))
                  (exit.ipv4?.isNotEmpty ?? false) ? exit.ipv4! : exit.ipv6!,
              ].join(' · ').ifEmpty('未上报'),
            ),
            (
              '传输',
              [
                if (snapshot.transport != null) snapshot.transport!,
                if (snapshot.addressFamily != null) snapshot.addressFamily!,
                if (snapshot.dataPlane != null) snapshot.dataPlane!.wireName,
              ].join(' · ').ifEmpty('未连接'),
            ),
            ('会话下载', formatBytes(snapshot.downloadedBytes)),
            ('会话上传', formatBytes(snapshot.uploadedBytes)),
          ]),
        ],
      ),
    );
  }

  // -- Core measured transport values (network-quality + L4). --
  Widget _transportCard(EngineSnapshot snapshot) {
    final metrics = snapshot.networkQuality?.metrics;
    final l4 = snapshot.l4;
    String ms(int? value) => value == null ? '未测' : '$value ms';
    return _Card(
      title: '传输实测',
      subtitle: '引擎网络质量样本 · 不是估算',
      icon: LucideIcons.activity,
      child: _metricGrid([
        ('RTT（平滑）', ms(metrics?.smoothedRttMilliseconds)),
        ('RTT（最新）', ms(metrics?.latestRttMilliseconds)),
        ('RTT（最小）', ms(metrics?.minimumRttMilliseconds)),
        ('抖动', ms(metrics?.rttVarianceMilliseconds)),
        (
          '丢包',
          metrics?.intervalLossBasisPoints == null
              ? '未测'
              : '${(metrics!.intervalLossBasisPoints! / 100).toStringAsFixed(1)}%',
        ),
        ('实测 PMTU', metrics?.currentPmtuBytes == null ? '未测' : '${metrics!.currentPmtuBytes} B'),
        (
          '发送速率',
          metrics?.sendRateBitsPerSecond == null
              ? '未测'
              : '${(metrics!.sendRateBitsPerSecond! / 1000000).toStringAsFixed(1)} Mbps',
        ),
        (
          '拥塞窗口',
          metrics?.congestionWindowBytes == null
              ? '未测'
              : formatBytes(metrics!.congestionWindowBytes!),
        ),
        ('在途字节', metrics?.bytesInFlight == null ? '未测' : formatBytes(metrics!.bytesInFlight!)),
        ('丢包数', '${metrics?.packetsLost ?? 0}'),
        ('L4 会话 / 活跃流', l4 == null ? '未上报' : '${l4.sessions} / ${l4.activeFlows}'),
        (
          'L4 连接成功/失败',
          l4 == null ? '未上报' : '${l4.connectSuccesses} / ${l4.connectFailures}',
        ),
        (
          'L4 连接延迟',
          l4 == null || l4.connectLatencyUs <= 0
              ? '未测'
              : '${(l4.connectLatencyUs / 1000).toStringAsFixed(1)} ms',
        ),
        (
          'DNS 成功/失败',
          l4 == null ? '未上报' : '${l4.dnsSuccesses} / ${l4.dnsFailures}',
        ),
      ]),
    );
  }

  // -- WARP probe + speed-test measured values from persisted caches. --
  Widget _warpCard() {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final best = _probes.best;
    final latestSpeed = _speedHistory.firstOrNull;
    return _Card(
      title: 'WARP 节点实测',
      subtitle: _loaded
          ? '探测缓存 ${_probes.reachable}/${_probes.probes.length} 可达 · '
                '最新探测 ${formatAge(_probes.freshestAtMs, nowMs)}'
          : '读取探测缓存…',
      icon: LucideIcons.radar,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (best == null)
            const _EmptyLine('暂无新鲜探测结果。去 Buff 页探测一次，这里会显示实测延迟/落点/测速。')
          else ...[
            _metricGrid([
              ('最佳端点', best.candidate.key),
              ('落点 colo', _probes.coloByKey[best.candidate.key] ?? '未测'),
              ('平均延迟', '${best.avgMs} ms'),
              ('中位 / P95', '${best.medianMs} / ${best.p95Ms} ms'),
              ('抖动', '${best.jitterMs} ms'),
              ('探测丢包', '${best.lossPercent}%'),
              (
                'UDP/QUIC',
                switch (best.udpResponded) {
                  true => '有响应',
                  false => '无响应',
                  null => '未测',
                },
              ),
              ('IPv6 延迟', best.ipv6Ms == null ? '未测/不可达' : '${best.ipv6Ms} ms'),
            ]),
            const SizedBox(height: 10),
            for (final probe in _probes.probes.take(5))
              _row(
                probe.candidate.key,
                probe.avgMs == null
                    ? '不可达'
                    : '${probe.avgMs} ms · 抖动 ${probe.jitterMs} · 丢包 ${probe.lossPercent}%'
                          '${_probes.coloByKey[probe.candidate.key] == null ? '' : ' · ${_probes.coloByKey[probe.candidate.key]}'}'
                          '${probe.probedViaTunnel ? ' · 隧道内探测' : ''}',
              ),
          ],
          const Divider(color: Colors.white12, height: 24),
          const Text(
            '测速历史（隧道内实测）',
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          if (latestSpeed == null)
            const _EmptyLine('暂无测速记录。Buff 页测速后按时间列在这里，不估算吞吐。')
          else
            for (final speed in _speedHistory.take(5))
              _row(
                speed.endpointKey,
                '${speed.label} · ${formatAge(speed.atMs, nowMs)}',
              ),
          const SizedBox(height: 10),
          _entryButton(
            LucideIcons.gauge,
            '去 Buff 页探测 / 测速',
            () => _open(OpenVpnBuffScreen(controller: controller)),
          ),
        ],
      ),
    );
  }

  // -- OpenVPN / chain measured stage + saved Buff values (labelled). --
  Widget _openVpnCard(EngineSnapshot snapshot, UsqueProfile profile) {
    final chain = snapshot.chainExit;
    final gate = snapshot.vpnGate;
    final server = gate.server;
    return _Card(
      title: 'OpenVPN / 链式出口',
      subtitle: profile.chainEnabled
          ? '链式已启用 · 阶段 ${chain.stage}'
          : '链式未启用（WARP 直出）· 下方为已保存 Buff 设置值',
      icon: LucideIcons.waypoints,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _metricGrid([
            ('链式阶段', chain.stage),
            ('WARP 前置阶段', chain.warpStage ?? gate.warpStage ?? '未上报'),
            ('TCP 已验证', chain.tcpConnectVerified ? '是' : '否/未测'),
            ('当前出口端点', chain.activeEndpoint ?? '未上报'),
            ('尝试 / 候选', '${chain.attemptCount} / ${chain.candidateCount}'),
            (
              'VPN Gate 节点',
              server == null
                  ? '未选择'
                  : '${server.countryCode ?? ''} ${server.ip}'
                        '${server.protocol == null ? '' : ' · ${server.protocol!.toUpperCase()}'}',
            ),
            ('节点 Ping（源数据）', server?.pingMs == null ? '未上报' : '${server!.pingMs} ms'),
            (
              '节点速率（源数据）',
              server?.speedBps == null
                  ? '未上报'
                  : '${(server!.speedBps! / 1000000).toStringAsFixed(1)} Mbps',
            ),
          ]),
          const Divider(color: Colors.white12, height: 24),
          const Text(
            'OpenVPN Buff（已保存设置值）',
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          _metricGrid([
            ('预设 / 模式', '${_ovpnBuff.preset} / ${_ovpnBuff.mode}'),
            ('协议偏好', _ovpnBuff.preferProto),
            ('缓冲', '${_ovpnBuff.bufKb} KB'),
            ('MTU', _ovpnBuff.mtu == 0 ? '不写' : '${_ovpnBuff.mtu}'),
            ('Keepalive', _ovpnBuff.keepalive),
            ('断线恢复', _ovpnBuff.reconnect),
            ('DCO', _ovpnBuff.dco),
            ('拨号策略', _ovpnBuff.dialStrategy),
          ]),
          const SizedBox(height: 8),
          const Text(
            'WARP Buff（已保存设置值）',
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          _metricGrid([
            ('预设', _warpBuff.preset),
            ('目标延迟', '${_warpBuff.targetMs} ms'),
            ('并行连接', '${_warpBuff.masqueConnections}'),
            ('MTU / 拥塞', '${_warpBuff.mtu} / ${_warpBuff.congestion}'),
            ('测速并行流', '${_warpBuff.speedStreams}'),
            ('看门狗', _warpBuff.watchdog ? '开' : '关'),
          ]),
        ],
      ),
    );
  }

  Widget _healthCard(EngineSnapshot snapshot, UsqueProfile profile) {
    final items = buildHealthItems(snapshot, profile);
    return _Card(
      title: '健康仪表盘',
      subtitle: '每项都对应真实状态字段',
      icon: LucideIcons.stethoscope,
      child: Column(
        children: [
          for (final item in items)
            _row(
              item.title,
              item.detail,
              leading: Icon(
                switch (item.status) {
                  HealthStatus.ok => LucideIcons.circleCheck,
                  HealthStatus.warn => LucideIcons.triangleAlert,
                  HealthStatus.bad => LucideIcons.circleX,
                  HealthStatus.unknown => LucideIcons.circleDashed,
                },
                size: 18,
                color: switch (item.status) {
                  HealthStatus.ok => Colors.white,
                  HealthStatus.warn => Colors.white70,
                  HealthStatus.bad => Colors.white,
                  HealthStatus.unknown => Colors.white38,
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _failoverCard() => _Card(
    title: '自动故障转移策略',
    subtitle: '已持久化，并同步到 WARP Buff 的故障转移/看门狗开关',
    icon: LucideIcons.arrowLeftRight,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final policy in FailoverPolicy.values)
              ChoiceChip(
                label: Text(policy.label),
                selected: _policy == policy,
                onSelected:
                    _loaded ? (_) => unawaited(_setPolicy(policy)) : null,
                backgroundColor: const Color(0xFF141416),
                selectedColor: Colors.white,
                labelStyle: TextStyle(
                  color: _policy == policy ? Colors.black : Colors.white,
                  fontWeight: FontWeight.w600,
                ),
                side: const BorderSide(color: Colors.white24),
              ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          _policy.description,
          style: const TextStyle(color: Colors.white60, fontSize: 13),
        ),
      ],
    ),
  );

  Widget _reputationCard() {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final summary = summarizeReputation(_reputation, nowMs);
    return _Card(
      title: '节点信誉 / 历史',
      subtitle: '本机学习记录：共 ${summary.total} 个 · 已验证 ${summary.proven} · '
          '冷却中 ${summary.coolingDown}',
      icon: LucideIcons.history,
      child: summary.top.isEmpty
          ? const _EmptyLine('暂无记录。链式连接成功/失败后会在本机积累，不上传。')
          : Column(
              children: [
                for (final (key, rep) in summary.top)
                  _row(
                    key,
                    '信誉 ${(rep.decayedScore(nowMs) * 100).round()} · '
                    '成功 ${rep.successes} / 失败 ${rep.failures}'
                    '${rep.inCooldown(nowMs) ? ' · 冷却中' : ''} · '
                    '${formatAge(rep.lastAtMs, nowMs)}',
                  ),
              ],
            ),
    );
  }

  Widget _routingCard(UsqueProfile profile) => _Card(
    title: '路由规则测试器',
    subtitle: '对已保存规则做本地匹配预览（${profile.routing.rules.length} 条规则 · '
        '直连域名 ${profile.bypassDomains.length} · 直连网段 ${profile.bypassCidrs.length}），'
        '实际以引擎运行时为准',
    icon: LucideIcons.route,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _routeInput,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                  hintText: '输入域名或 IP，如 example.com',
                  hintStyle: TextStyle(color: Colors.white38),
                  enabledBorder: OutlineInputBorder(
                    borderSide: BorderSide(color: Colors.white24),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderSide: BorderSide(color: Colors.white),
                  ),
                ),
                onSubmitted: (_) => _testRoute(profile),
              ),
            ),
            const SizedBox(width: 10),
            FilledButton(
              onPressed: () => _testRoute(profile),
              style: FilledButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: Colors.black,
              ),
              child: const Text('测试'),
            ),
          ],
        ),
        if (_verdict != null) ...[
          const SizedBox(height: 12),
          Text(
            _verdict!.actionLabel,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          Text(
            _verdict!.explanation,
            style: const TextStyle(color: Colors.white60, fontSize: 13),
          ),
        ],
      ],
    ),
  );

  void _testRoute(UsqueProfile profile) =>
      setState(() => _verdict = evaluateRouting(_routeInput.text, profile));

  Widget _dnsCard(UsqueProfile profile) {
    final dns = assessDnsProtection(profile);
    return _Card(
      title: 'DNS 保护',
      subtitle: '按已保存的真实 DNS 设置判断',
      icon: LucideIcons.shieldCheck,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            dns.label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(dns.detail, style: const TextStyle(color: Colors.white60)),
          const SizedBox(height: 10),
          _metricGrid([
            ('DNS 模式', profile.dnsMode.name),
            ('隧道 DNS', profile.warpDns.mode.name),
            ('直连 DNS', profile.directDns.mode.name),
            ('广告拦截', profile.routing.adsEnabled ? '开' : '关'),
          ]),
        ],
      ),
    );
  }

  Widget _entriesCard(UsqueProfile profile) {
    final android = defaultTargetPlatform == TargetPlatform.android;
    final perApp = controller.perAppProxy;
    return _Card(
      title: '管理入口',
      subtitle: '直达已有页面，不重复造功能',
      icon: LucideIcons.slidersHorizontal,
      child: Column(
        children: [
          if (android)
            _entryRow(
              LucideIcons.layers3,
              '分应用代理',
              switch (perApp.mode) {
                PerAppMode.off => '全部应用走 VPN',
                PerAppMode.include => '${perApp.packageNames.length} 个应用走代理',
                PerAppMode.exclude => '${perApp.bypassPackageNames.length} 个应用直连',
              },
              () => _open(PerAppProxyScreen(controller: controller)),
            ),
          _entryRow(
            LucideIcons.server,
            '端点管理',
            '端点选择 ${profile.endpointSelection.name} · '
                '${profile.endpointIpv4}:${profile.endpointPort} · 高级设置',
            () => _open(AdvancedSettingsScreen(controller: controller)),
          ),
          _entryRow(
            LucideIcons.waypoints,
            '链式出口管理',
            profile.chainEnabled ? '已启用，点击调整出口' : '未启用，点击配置 OpenVPN/VPN Gate 出口',
            () => _open(ChainProxyScreen(controller: controller)),
          ),
          _entryRow(
            LucideIcons.globe,
            '地区直连 / 路由',
            '直连地区 ${profile.geoDirectCountries.length} 个 · 规则与直连目标',
            () => _open(GeoDirectSettingsScreen(controller: controller)),
          ),
          _entryRow(
            LucideIcons.gauge,
            '网络质量详情',
            '引擎质量样本、队列与迁移详情',
            () => _open(NetworkQualityScreen(controller: controller)),
          ),
          _entryRow(
            LucideIcons.logs,
            '日志与诊断',
            '诊断检查、日志与导出包',
            () => _open(DiagnosticsScreen(controller: controller)),
          ),
          _entryRow(
            LucideIcons.archive,
            '备份 / 恢复',
            '复用 ZERO 工具：设置备份到剪贴板（不含密钥）',
            () => _open(
              SubPage(
                title: '备份 / 恢复',
                backLabel: '返回',
                child: ZeroToolsSection(controller: controller),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _diagnosticsCard() => _Card(
    title: '诊断导出',
    subtitle: '白名单字段脱敏摘要：不含密钥、.ovpn 原文、账号标识、自定义 DNS 服务器名',
    icon: LucideIcons.clipboardCopy,
    child: _entryButton(
      LucideIcons.clipboardCopy,
      '复制脱敏诊断摘要',
      () => unawaited(_copyDiagnostics()),
    ),
  );

  // -- Small building blocks (OLED black / white micro-glow). --
  Widget _metricGrid(List<(String, String)> metrics) => LayoutBuilder(
    builder: (context, constraints) {
      final columns = constraints.maxWidth >= 560 ? 4 : 2;
      final width = (constraints.maxWidth - (columns - 1) * 10) / columns;
      return Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          for (final (label, value) in metrics)
            SizedBox(
              width: width,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
                decoration: BoxDecoration(
                  color: const Color(0xFF101013),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: Colors.white12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: const TextStyle(color: Colors.white54, fontSize: 11.5),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      value,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    },
  );

  Widget _row(String title, String detail, {Widget? leading}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 7),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (leading != null) ...[leading, const SizedBox(width: 10)],
        Expanded(
          child: Text(
            title,
            style: const TextStyle(color: Colors.white, fontSize: 14),
          ),
        ),
        const SizedBox(width: 12),
        Flexible(
          child: Text(
            detail,
            textAlign: TextAlign.end,
            style: const TextStyle(color: Colors.white60, fontSize: 13),
          ),
        ),
      ],
    ),
  );

  Widget _entryRow(
    IconData icon,
    String title,
    String subtitle,
    VoidCallback onTap,
  ) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(16),
    child: Padding(
      // Preview linkrow: 14px vertical, plain text, chevron end.
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 12.5,
                    height: 1.55,
                  ),
                ),
              ],
            ),
          ),
          const Icon(LucideIcons.chevronRight, color: Colors.white38, size: 18),
        ],
      ),
    ),
  );

  Widget _entryButton(IconData icon, String label, VoidCallback onTap) =>
      OutlinedButton.icon(
        onPressed: onTap,
        icon: Icon(icon, size: 18),
        label: Text(label),
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.white,
          side: const BorderSide(color: Colors.white38),
        ),
      );
}

extension on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}

class _EmptyLine extends StatelessWidget {
  const _EmptyLine(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: const TextStyle(color: Colors.white54, fontSize: 13, height: 1.5),
  );
}

class _Card extends StatelessWidget {
  const _Card({
    required this.child,
    this.title,
    this.subtitle,
    this.icon,
    this.glow = false,
  });

  final Widget child;
  final String? title;
  final String? subtitle;
  final IconData? icon;
  final bool glow;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      gradient: const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF17171B), Color(0xFF0C0C0E)],
      ),
      borderRadius: BorderRadius.circular(28),
      border: Border.all(color: Colors.white12),
      boxShadow: [
        BoxShadow(
          color: Colors.white.withValues(alpha: glow ? 0.10 : 0.04),
          blurRadius: glow ? 32 : 18,
          spreadRadius: -8,
        ),
      ],
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (title != null) ...[
          Text(
            title!,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 15,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 4),
            Text(
              subtitle!,
              style: const TextStyle(
                color: Colors.white54,
                fontSize: 12.5,
                height: 1.65,
              ),
            ),
          ],
          const SizedBox(height: 12),
        ],
        child,
      ],
    ),
  );
}

/// Preview score dial ring: white arc over a dark track, proportion =
/// real score/100; null score draws the empty track only.
class _ScoreDialPainter extends CustomPainter {
  const _ScoreDialPainter(this.score);

  final int? score;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.shortestSide / 2 - 5;
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 9
      ..color = const Color(0xFF2A2A2E);
    canvas.drawCircle(center, radius, track);
    final value = score;
    if (value == null) return;
    final arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 9
      ..strokeCap = StrokeCap.round
      ..color = const Color(0xFFF5F5F7);
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      -math.pi / 2,
      math.pi * 2 * (value.clamp(0, 100) / 100),
      false,
      arc,
    );
  }

  @override
  bool shouldRepaint(_ScoreDialPainter old) => old.score != score;
}
