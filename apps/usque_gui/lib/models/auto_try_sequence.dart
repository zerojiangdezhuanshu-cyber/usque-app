/// v2.5.0 自动尝试序列（Auto-Try）：连接失败自动换方法，不用手动切换。
///
/// 速度优先（对冲竞速，不是串行慢回退）：
/// - 探测层并行对冲：方法按计划序错峰 250–800ms 依次起跑（首个立即），
///   并发上限 3 防自拥塞；先成功者即最快可用，胜出后取消其余在飞探测
///   （协作式取消：Dart Future 不能强杀，胜出后丢弃败者结果，探测本身
///   有短超时兜底，socket 随即关闭）。
/// - 引擎层只有一个隧道，无法真并行连多个端点/remote：对冲胜出者先上
///   引擎真连；真连失败（阶段 error/超时）才按计划序换下一个方法
///   （端点/传输/预设/remote 族），有界次数 + 短退避，不无限重试。
/// - 胜出方法按「网络指纹 + 服务器」记忆，下次同网络同服务器排第一。
///
/// 铁律不破：
/// - OpenVPN 只用 .ovpn 已公开的 remote/端口/TCP/UDP，未写明协议保持
///   未知（proto=''），绝不猜另一族。
/// - WARP 只进 trace colo 实测日/韩/台/港（JP/KR/TW/HK）名单；≤50ms
///   达标档优先，未达标如实标「未达标」作诚实回退，绝不假标达标，
///   其他机房不进自动名单（手动列表仍可展开选）。
/// - 预设只用五档通用：速度/延迟/抗封锁/稳定/综合。
library;

import 'dart:async';
import 'dart:convert';

import 'openvpn_buff.dart';
import 'warp_endpoint_auto.dart';

/// 五档通用预设 id（与 ovpnBuffPresets / warpBuffPresets 同一套）。
const List<String> autoTryPresetIds = <String>[
  'speed', 'latency', 'antiblock', 'stable', 'allround',
];

String autoTryPresetLabel(String id) => switch (id) {
      'speed' => '速度',
      'latency' => '延迟',
      'antiblock' => '抗封锁',
      'stable' => '稳定',
      _ => '综合',
    };

/// 当前预设归一：custom/未知 → 综合（自动尝试只在五档里换）。
String autoTryNormalizePreset(String? id) =>
    autoTryPresetIds.contains(id) ? id! : 'allround';

/// 预设回退序：当前档第一，其后按「先保连接率再保速度」轮换。
List<String> autoTryPresetRotation(String current) {
  final first = autoTryNormalizePreset(current);
  const fallback = <String>[
    'allround', 'antiblock', 'stable', 'latency', 'speed',
  ];
  return <String>[first, ...fallback.where((p) => p != first)];
}

enum AutoTryKind { warpStandalone, openVpnDial }

/// 一个可尝试的方法：预设 × 传输 ×（WARP 端点 | OpenVPN remote）。
class AutoTryMethod {
  const AutoTryMethod({
    required this.kind,
    required this.presetId,
    this.transport = '',
    this.endpointKey = '',
    this.colo = '',
    this.qualified = false,
    this.latencyMs,
    this.throughputMbps,
    this.remoteHost = '',
    this.remotePort = 0,
    this.remoteProto = '',
    this.mode = '',
  });

  final AutoTryKind kind;

  /// 五档之一（speed/latency/antiblock/stable/allround）。
  final String presetId;

  /// WARP 传输：'automatic' / 'http3' / 'http2'；直连 OpenVPN 为 ''。
  final String transport;

  /// WARP 端点 key（ipv4:port 或 [ipv6]:port）；OpenVPN 方法为 ''。
  final String endpointKey;

  /// trace 实测 colo（NRT/ICN/TPE/HKG…）；未确认不进自动名单。
  final String colo;

  /// WARP 是否 ≤目标 ms 达标（最低/中位/平均/丢包全过）；未达标如实 false。
  final bool qualified;

  /// 已知实测延迟（探测中位/平均）；没有就是 null，不估算。
  final int? latencyMs;

  /// 已测吞吐（Mbps，隧道内实测缓存）；没测过 null，绝不估算冒充。
  final double? throughputMbps;

  /// OpenVPN remote（已公开）；WARP 方法为 ''。
  final String remoteHost;
  final int remotePort;

  /// 已公开协议 'tcp' / 'udp' / ''（未写明保持未知，不猜）。
  final String remoteProto;

  /// OpenVPN 走法 'warp' / 'direct'；WARP 方法为 ''。
  final String mode;

  /// 稳定 id：胜出记忆/去重都认它。
  String get id => kind == AutoTryKind.warpStandalone
      ? 'warp|$presetId|$transport|$endpointKey'
      : 'ovpn|$mode|$presetId|$transport|$remoteHost:$remotePort/$remoteProto';

  String get transportLabel => switch (transport) {
        'http3' => 'HTTP/3',
        'http2' => 'HTTP/2',
        'automatic' => 'H3/H2竞速',
        _ => '',
      };

  String get label {
    final preset = autoTryPresetLabel(presetId);
    if (kind == AutoTryKind.warpStandalone) {
      final country = warpCountryOfColo(colo) ?? '机房未确认';
      final tier = qualified ? '达标' : '未达标';
      final ms = latencyMs == null ? '' : ' ${latencyMs}ms';
      return '$country $colo $endpointKey · $transportLabel · $preset预设 · $tier$ms';
    }
    final proto = remoteProto.isEmpty ? '协议未写明' : remoteProto.toUpperCase();
    final via = mode == 'warp' ? 'WARP→OpenVPN' : '直连OpenVPN';
    final tp = transportLabel.isEmpty ? '' : ' · WARP $transportLabel';
    return '$via $remoteHost:$remotePort $proto · $preset预设$tp';
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'kind': kind.name,
        'preset': presetId,
        'transport': transport,
        'endpointKey': endpointKey,
        'colo': colo,
        'qualified': qualified,
        'latencyMs': latencyMs,
        'throughputMbps': throughputMbps,
        'remoteHost': remoteHost,
        'remotePort': remotePort,
        'remoteProto': remoteProto,
        'mode': mode,
      };

  static AutoTryMethod? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final kind = switch (raw['kind']) {
      'warpStandalone' => AutoTryKind.warpStandalone,
      'openVpnDial' => AutoTryKind.openVpnDial,
      _ => null,
    };
    if (kind == null) return null;
    final preset = raw['preset'];
    if (preset is! String || !autoTryPresetIds.contains(preset)) return null;
    final transport = raw['transport'];
    if (transport is! String ||
        !const <String>{'', 'automatic', 'http3', 'http2'}
            .contains(transport)) {
      return null;
    }
    final proto = raw['remoteProto'];
    if (proto is! String ||
        !const <String>{'', 'tcp', 'udp'}.contains(proto)) {
      return null;
    }
    String s(Object? v) => v is String ? v : '';
    final port = raw['remotePort'];
    final latency = raw['latencyMs'];
    final throughput = raw['throughputMbps'];
    final method = AutoTryMethod(
      kind: kind,
      presetId: preset,
      transport: transport,
      endpointKey: s(raw['endpointKey']),
      colo: s(raw['colo']),
      qualified: raw['qualified'] == true,
      latencyMs: latency is num && latency >= 0 && latency <= 10000
          ? latency.toInt()
          : null,
      throughputMbps:
          throughput is num && throughput > 0 && throughput <= 100000
              ? throughput.toDouble()
              : null,
      remoteHost: s(raw['remoteHost']),
      remotePort: port is num && port > 0 && port <= 65535 ? port.toInt() : 0,
      remoteProto: proto,
      mode: s(raw['mode']) == 'warp' ? 'warp' : (s(raw['mode']) == 'direct' ? 'direct' : ''),
    );
    // 结构完整性：WARP 方法必须有端点+四国 colo，OpenVPN 必须有 remote。
    if (kind == AutoTryKind.warpStandalone &&
        (method.endpointKey.isEmpty || !warpIsTargetColo(method.colo))) {
      return null;
    }
    if (kind == AutoTryKind.openVpnDial &&
        (method.remoteHost.isEmpty || method.remotePort == 0)) {
      return null;
    }
    return method;
  }
}

/// 有界：引擎真连最多试几个方法（探测对冲可覆盖更多，见计划上限）。
const int autoTryMaxEngineAttempts = 6;

/// 对冲错峰：第 0 个立即，其后 250ms 起递增、封顶 800ms。
/// 先成功者胜出，后面的还没起跑就不用起跑——保速度又不自拥塞。
Duration autoTryHedgeDelay(int index) {
  if (index <= 0) return Duration.zero;
  final ms = 250 + (index - 1) * 150;
  return Duration(milliseconds: ms > 800 ? 800 : ms);
}

/// 对冲并发上限：同时在飞探测不超过 3 个，避免自造排队延迟。
const int autoTryMaxConcurrentProbes = 3;

/// 引擎真连失败后的短退避（探测已对冲，这里只防重连风暴，不拖速度）。
Duration autoTryBackoff(int failedAttempts) {
  const steps = <int>[300, 600, 1200, 2000, 3000];
  final i = failedAttempts < 0
      ? 0
      : (failedAttempts >= steps.length ? steps.length - 1 : failedAttempts);
  return Duration(milliseconds: steps[i]);
}

List<AutoTryMethod> _finishPlan(
  List<AutoTryMethod> methods, {
  required int maxAttempts,
  String? winnerId,
}) {
  final seen = <String>{};
  final out = <AutoTryMethod>[];
  for (final m in methods) {
    if (seen.add(m.id)) out.add(m);
    if (out.length >= maxAttempts) break;
  }
  // 记忆胜出者排第一（同网络同服务器上次最快可用，先试它）。
  if (winnerId != null) {
    final i = out.indexWhere((m) => m.id == winnerId);
    if (i > 0) out.insert(0, out.removeAt(i));
  }
  return out;
}

/// WARP 单独节点计划：只收 trace 实测日/韩/台/港 + 可达 + 可选端点；
/// ≤目标 ms 达标档整档在前，未达标四国档在后如实标未达标。
/// 轮次（对冲起跑序）：①各端点主传输×当前预设 ②各端点备传输×
/// （H2 配抗封锁、其余当前预设）③前两端点主传输×下一预设。
/// 传输合法性：http3 只给 QUIC 实测通的端点；.1 只走 http3。
List<AutoTryMethod> planWarpAutoTry({
  required List<WarpEndpointProbe> ranked,
  required Map<String, String> coloByKey,
  required WarpBuffSettings settings,
  required String currentPreset,
  Map<String, double> throughputByKey = const <String, double>{},
  int maxAttempts = 8,
  int maxEndpoints = 4,
  String? winnerId,
}) {
  final eligible = <WarpEndpointProbe>[];
  for (final p in ranked) {
    if (!p.endpointSelectable || p.avgMs == null) continue;
    if (!warpIsTargetColo(coloByKey[p.candidate.key])) continue;
    eligible.add(p);
  }
  // 达标档优先，档内保持 ranked 序（已按延迟+Buff 排好）。
  final qualified = eligible
      .where((p) => warpIsQualified(p, settings.targetMs))
      .toList();
  final rest = eligible
      .where((p) => !warpIsQualified(p, settings.targetMs))
      .toList();
  final endpoints = <WarpEndpointProbe>[...qualified, ...rest]
      .take(maxEndpoints)
      .toList();
  final rotation = autoTryPresetRotation(currentPreset);
  final china = rotation.first == 'antiblock';

  List<String> transportsFor(WarpEndpointProbe p) {
    final primary =
        warpTransportAdvice(p, china: china, settings: settings);
    final out = <String>[primary];
    // 备传输：QUIC 通才许竞速/http3；.1 只有 H3 一条活路不给 H2。
    if (p.quicOk && primary != 'automatic') out.add('automatic');
    if (!p.candidate.isDotOne && primary != 'http2') out.add('http2');
    return out;
  }

  AutoTryMethod method(WarpEndpointProbe p, String transport, String preset) =>
      AutoTryMethod(
        kind: AutoTryKind.warpStandalone,
        presetId: preset,
        transport: transport,
        endpointKey: p.candidate.key,
        colo: (coloByKey[p.candidate.key] ?? '').toUpperCase(),
        qualified: warpIsQualified(p, settings.targetMs),
        latencyMs: p.medianMs ?? p.avgMs,
        throughputMbps: throughputByKey[p.candidate.key],
      );

  final methods = <AutoTryMethod>[];
  for (final p in endpoints) {
    methods.add(method(p, transportsFor(p).first, rotation.first));
  }
  for (final p in endpoints) {
    for (final t in transportsFor(p).skip(1)) {
      methods.add(method(p, t, t == 'http2' ? 'antiblock' : rotation.first));
    }
  }
  if (rotation.length > 1) {
    for (final p in endpoints.take(2)) {
      methods.add(method(p, transportsFor(p).first, rotation[1]));
    }
  }
  return _finishPlan(methods, maxAttempts: maxAttempts, winnerId: winnerId);
}

/// OpenVPN 拨号计划：只用已公开 remote/协议；双公开时 TCP/UDP 两族都
/// 进计划（链引擎单族，方法里写明选哪族），单公开只有那一族，未写明
/// 保持未知不猜。排序：探测可达 > 不确定 > 不可达，族内按探测名次。
/// 轮次：①各族最优 remote×当前预设 ②各族最优×下一预设
/// ③各族次优 remote×抗封锁/稳定 ④各族最优×再下一预设。
/// WARP 模式带 WARP 传输轮换（当前传输 → H2 → 竞速），直连不带。
List<AutoTryMethod> planOpenVpnAutoTry({
  required OvpnAnalysis analysis,
  required List<RemoteProbe> probes,
  required String currentPreset,
  required String mode,
  String currentTransport = 'automatic',
  int maxAttempts = 8,
  String? winnerId,
}) {
  if (analysis.remotes.isEmpty) return const <AutoTryMethod>[];
  final probeByKey = <String, RemoteProbe>{
    for (final p in probes) '${p.remote.host}:${p.remote.port}/${p.proto}': p,
  };
  int rankOf(OvpnRemote r) {
    final p = probeByKey['${r.host}:${r.port}/${effectiveProto(r, analysis)}'];
    if (p == null) return 1; // 没探测：中档，不误判死
    return switch (p.reachable) { true => 0, null => 1, false => 2 };
  }

  int latencyOf(OvpnRemote r) =>
      probeByKey['${r.host}:${r.port}/${effectiveProto(r, analysis)}']
          ?.latencyMs ??
      1 << 30;

  // 按已公开协议族分组（''=未写明，单独一族如实保留）。
  final families = <String, List<OvpnRemote>>{};
  for (final r in analysis.remotes) {
    families.putIfAbsent(effectiveProto(r, analysis), () => []).add(r);
  }
  for (final list in families.values) {
    list.sort((a, b) {
      final rank = rankOf(a).compareTo(rankOf(b));
      return rank != 0 ? rank : latencyOf(a).compareTo(latencyOf(b));
    });
  }
  // 族序：抗封锁 TCP 优先；否则可达族在前，UDP 同等条件略前（延迟低）。
  final rotation = autoTryPresetRotation(currentPreset);
  final familyOrder = families.keys.toList()
    ..sort((a, b) {
      int score(String f) {
        final best = families[f]!.first;
        var s = rankOf(best) * 10;
        if (rotation.first == 'antiblock' && f == 'tcp') s -= 5;
        if (f == 'udp') s -= 1;
        if (f.isEmpty) s += 3; // 未写明排后：先试协议明确的
        return s;
      }

      return score(a).compareTo(score(b));
    });

  final transports = mode == 'warp'
      ? <String>[
          if (const <String>{'automatic', 'http3', 'http2'}
              .contains(currentTransport))
            currentTransport
          else
            'automatic',
          'http2',
          'automatic',
        ]
      : const <String>[''];

  AutoTryMethod method(OvpnRemote r, String preset, int transportIndex) =>
      AutoTryMethod(
        kind: AutoTryKind.openVpnDial,
        presetId: preset,
        transport: transports[transportIndex.clamp(0, transports.length - 1)],
        latencyMs: latencyOf(r) >= (1 << 30) ? null : latencyOf(r),
        remoteHost: r.host,
        remotePort: r.port,
        remoteProto: effectiveProto(r, analysis),
        mode: mode == 'warp' ? 'warp' : 'direct',
      );

  final methods = <AutoTryMethod>[];
  // ① 各族最优 × 当前预设 × 当前传输
  for (final f in familyOrder) {
    methods.add(method(families[f]!.first, rotation.first, 0));
  }
  // ② 各族最优 × 下一预设 × 备传输（H2 抗封锁）
  if (rotation.length > 1) {
    for (final f in familyOrder) {
      methods.add(method(families[f]!.first, rotation[1], 1));
    }
  }
  // ③ 各族次优 remote × 抗封锁（TCP 族）/稳定（其余）× 备传输
  for (final f in familyOrder) {
    final list = families[f]!;
    if (list.length > 1) {
      methods.add(method(list[1], f == 'tcp' ? 'antiblock' : 'stable', 1));
    }
  }
  // ④ 各族最优 × 再下一预设 × 竞速传输
  if (rotation.length > 2) {
    for (final f in familyOrder) {
      methods.add(method(families[f]!.first, rotation[2], 2));
    }
  }
  return _finishPlan(methods, maxAttempts: maxAttempts, winnerId: winnerId);
}

/// 网络指纹：接口名+地址等部件排序后 FNV-1a 哈希，只存哈希不存原始 IP。
/// 部件为空（拿不到接口信息）→ 'unknown-network'，仍可按服务器记忆。
String autoTryNetworkFingerprint(List<String> parts) {
  final cleaned = parts.map((p) => p.trim()).where((p) => p.isNotEmpty).toList()
    ..sort();
  if (cleaned.isEmpty) return 'unknown-network';
  var hash = 0x811c9dc5;
  for (final unit in cleaned.join('|').codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return 'net-${hash.toRadixString(16).padLeft(8, '0')}';
}

/// 胜出记忆一条：方法 + 实测延迟/吞吐 + 成败计数。
class AutoTryWinner {
  const AutoTryWinner({
    required this.method,
    required this.atMs,
    this.latencyMs,
    this.throughputMbps,
    this.successes = 1,
    this.failures = 0,
  });
  final AutoTryMethod method;
  final int atMs;
  final int? latencyMs;
  final double? throughputMbps;
  final int successes;
  final int failures;

  String get line =>
      '已选最快可用：${method.label}'
      '${latencyMs == null ? '' : ' · 延迟 ${latencyMs}ms'}'
      '${throughputMbps == null ? ' · 吞吐未测' : ' · 吞吐实测 ${throughputMbps!.toStringAsFixed(1)} Mbps'}';

  Map<String, Object?> toJson() => <String, Object?>{
        'method': method.toJson(),
        'atMs': atMs,
        'latencyMs': latencyMs,
        'throughputMbps': throughputMbps,
        'successes': successes,
        'failures': failures,
      };

  static AutoTryWinner? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final method = AutoTryMethod.fromJson(raw['method']);
    final atMs = raw['atMs'];
    if (method == null || atMs is! num) return null;
    final latency = raw['latencyMs'];
    final throughput = raw['throughputMbps'];
    int count(Object? v) => v is num && v >= 0 && v <= 100000 ? v.toInt() : 0;
    return AutoTryWinner(
      method: method,
      atMs: atMs.toInt(),
      latencyMs:
          latency is num && latency >= 0 && latency <= 10000 ? latency.toInt() : null,
      throughputMbps:
          throughput is num && throughput > 0 && throughput <= 100000
              ? throughput.toDouble()
              : null,
      successes: count(raw['successes']),
      failures: count(raw['failures']),
    );
  }
}

/// 胜出记忆库（纯逻辑，持久化由界面走既有 SharedPreferences 模式）：
/// key = 网络指纹|服务器 host（WARP 单独节点服务器记 'warp-standalone'）。
class AutoTryWinnerStore {
  AutoTryWinnerStore([Map<String, AutoTryWinner>? entries])
      : entries = entries ?? <String, AutoTryWinner>{};

  final Map<String, AutoTryWinner> entries;

  static const int maxEntries = 32;

  static String keyFor({
    required String networkFingerprint,
    required String serverHost,
  }) =>
      '$networkFingerprint|${serverHost.trim().toLowerCase()}';

  AutoTryWinner? winnerFor(String key) => entries[key];

  void recordSuccess(
    String key,
    AutoTryMethod method, {
    int? latencyMs,
    double? throughputMbps,
    required int nowMs,
  }) {
    final prev = entries[key];
    final same = prev != null && prev.method.id == method.id;
    entries[key] = AutoTryWinner(
      method: method,
      atMs: nowMs,
      latencyMs: latencyMs ?? method.latencyMs ?? (same ? prev.latencyMs : null),
      throughputMbps: throughputMbps ??
          method.throughputMbps ??
          (same ? prev.throughputMbps : null),
      successes: same ? prev.successes + 1 : 1,
      failures: 0,
    );
    _trim();
  }

  /// 补记实测吞吐（连接成功后快速测速回填，不改胜出方法本身）。
  void recordThroughput(String key, String methodId, double mbps) {
    final prev = entries[key];
    if (prev == null || prev.method.id != methodId || mbps <= 0) return;
    entries[key] = AutoTryWinner(
      method: prev.method,
      atMs: prev.atMs,
      latencyMs: prev.latencyMs,
      throughputMbps: mbps,
      successes: prev.successes,
      failures: prev.failures,
    );
  }

  /// 记忆方法真连失败：计数，连续失败 2 次淘汰（网络/服务器已变，
  /// 不再让它占第一位拖速度）。
  void recordFailure(String key, String methodId) {
    final prev = entries[key];
    if (prev == null || prev.method.id != methodId) return;
    if (prev.failures + 1 >= 2) {
      entries.remove(key);
      return;
    }
    entries[key] = AutoTryWinner(
      method: prev.method,
      atMs: prev.atMs,
      latencyMs: prev.latencyMs,
      throughputMbps: prev.throughputMbps,
      successes: prev.successes,
      failures: prev.failures + 1,
    );
  }

  void _trim() {
    if (entries.length <= maxEntries) return;
    final sorted = entries.entries.toList()
      ..sort((a, b) => a.value.atMs.compareTo(b.value.atMs));
    for (final e in sorted.take(entries.length - maxEntries)) {
      entries.remove(e.key);
    }
  }

  String encode() => jsonEncode(<String, Object?>{
        for (final e in entries.entries) e.key: e.value.toJson(),
      });

  static AutoTryWinnerStore decode(String? raw) {
    if (raw == null || raw.isEmpty) return AutoTryWinnerStore();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return AutoTryWinnerStore();
      final entries = <String, AutoTryWinner>{};
      for (final e in decoded.entries) {
        final winner = AutoTryWinner.fromJson(e.value);
        if (winner != null && e.key is String) {
          entries[e.key as String] = winner;
        }
      }
      return AutoTryWinnerStore(entries).._trim();
    } on Object {
      return AutoTryWinnerStore();
    }
  }
}

enum AutoTryPhase { idle, probing, connecting, succeeded, failed, cancelled }

/// 自动尝试状态（界面状态行直接用 [statusLine] / [winnerLine]）。
class AutoTryState {
  const AutoTryState({
    this.phase = AutoTryPhase.idle,
    this.methods = const <AutoTryMethod>[],
    this.currentIndex = 0,
    this.inFlight = const <AutoTryMethod>[],
    this.winner,
    this.detail = '',
  });

  final AutoTryPhase phase;
  final List<AutoTryMethod> methods;

  /// 当前引擎尝试序号（0 起）；展示用 +1。
  final int currentIndex;

  /// 对冲探测中同时在飞的方法。
  final List<AutoTryMethod> inFlight;
  final AutoTryWinner? winner;
  final String detail;

  bool get running =>
      phase == AutoTryPhase.probing || phase == AutoTryPhase.connecting;

  String get statusLine {
    final total = methods.length;
    return switch (phase) {
      AutoTryPhase.idle => '',
      AutoTryPhase.probing => total == 0
          ? '正在尝试：探测中…${detail.isEmpty ? '' : ' · $detail'}'
          : '正在尝试：方法 ${currentIndex + 1}/$total 并行对冲探测'
            '（在飞 ${inFlight.length} 个：${inFlight.map((m) => m.label).join('；')}）'
            '${detail.isEmpty ? '' : ' · $detail'}',
      AutoTryPhase.connecting =>
        '正在尝试：方法 ${currentIndex + 1}/$total '
            '${methods.isEmpty ? '' : methods[currentIndex.clamp(0, total - 1)].label}'
            '${detail.isEmpty ? '' : ' · $detail'}',
      AutoTryPhase.succeeded => winner?.line ?? '已连接',
      AutoTryPhase.failed =>
        '自动尝试 $total 个方法均未连上${detail.isEmpty ? '' : '：$detail'}',
      AutoTryPhase.cancelled => '已取消自动尝试${detail.isEmpty ? '' : '：$detail'}',
    };
  }

  String get winnerLine => winner?.line ?? '';
}

/// 协作式取消令牌：用户断开/点取消/离开页面时 cancel()，
/// 序列在每个等待点检查并停下，绝不背后重连。
class AutoTryCancelToken {
  AutoTryCancelToken([this._parent]);
  final AutoTryCancelToken? _parent;
  bool _cancelled = false;

  /// 父令牌取消（用户断开）或自身取消（对冲败者）都算取消；
  /// 子令牌取消不污染父令牌，胜出后序列还能继续真连。
  bool get cancelled => _cancelled || (_parent?.cancelled ?? false);
  void cancel() => _cancelled = true;
}

class AutoTryProbeResult {
  const AutoTryProbeResult({
    required this.method,
    required this.latencyMs,
    this.throughputMbps,
  });
  final AutoTryMethod method;

  /// 本次探测实测延迟（ms）。
  final int latencyMs;

  /// 已测吞吐缓存（有才带，没有 null 不估算）。
  final double? throughputMbps;
}

/// 探测函数：成功返回结果，失败/不确定返回 null；应尽快响应 token
/// （短超时兜底），胜出后败者结果被丢弃。
typedef AutoTryProbe = Future<AutoTryProbeResult?> Function(
  AutoTryMethod method,
  AutoTryCancelToken token,
);

/// 对冲竞速：方法按计划序错峰起跑（首个立即，其后 250–800ms），
/// 并发 ≤[maxConcurrent]；某个失败腾出名额时下一个立即补位不等错峰；
/// 第一个成功即胜出（最快可用），取消其余在飞并返回。
/// 全部失败/取消返回 null。吞吐只带已测缓存，不为测速拖慢胜出。
Future<AutoTryProbeResult?> runHedgedProbe({
  required List<AutoTryMethod> methods,
  required AutoTryProbe probe,
  required AutoTryCancelToken token,
  int maxConcurrent = autoTryMaxConcurrentProbes,
  Duration Function(int index) hedgeDelay = autoTryHedgeDelay,
  Duration perAttemptTimeout = const Duration(seconds: 4),
  void Function(List<AutoTryMethod> inFlight, int started)? onUpdate,
}) async {
  if (methods.isEmpty || token.cancelled) return null;
  // 败者取消只取消子令牌，不污染调用方的序列令牌。
  final loserToken = AutoTryCancelToken(token);
  final completer = Completer<AutoTryProbeResult?>();
  var nextIndex = 0;
  var inFlight = 0;
  var settled = false;
  final inFlightMethods = <AutoTryMethod>[];
  Timer? staggerTimer;
  late final Timer cancelPoll;

  void finish(AutoTryProbeResult? result) {
    if (settled) return;
    settled = true;
    staggerTimer?.cancel();
    cancelPoll.cancel();
    if (result != null) loserToken.cancel(); // 取消败者（协作式）
    if (!completer.isCompleted) completer.complete(result);
  }

  // 用户取消不等待在飞探测超时：200ms 轮询令牌立即收尾。
  cancelPoll = Timer.periodic(const Duration(milliseconds: 200), (_) {
    if (token.cancelled) finish(null);
  });

  void maybeFinishExhausted() {
    if (!settled && nextIndex >= methods.length && inFlight == 0) {
      finish(null);
    }
  }

  void startNext() {
    if (settled || token.cancelled) {
      if (token.cancelled) finish(null);
      return;
    }
    if (nextIndex >= methods.length || inFlight >= maxConcurrent) {
      maybeFinishExhausted();
      return;
    }
    final index = nextIndex++;
    final method = methods[index];
    inFlight++;
    inFlightMethods.add(method);
    onUpdate?.call(List<AutoTryMethod>.of(inFlightMethods), nextIndex);
    // 下一个错峰起跑（名额允许时）；失败补位走完成回调立即起。
    if (nextIndex < methods.length) {
      staggerTimer?.cancel();
      staggerTimer = Timer(hedgeDelay(nextIndex), startNext);
    }
    unawaited(() async {
      AutoTryProbeResult? result;
      try {
        result = await probe(method, loserToken).timeout(perAttemptTimeout);
      } on Object {
        result = null;
      }
      inFlight--;
      inFlightMethods.remove(method);
      if (settled) return;
      if (token.cancelled) {
        finish(null);
        return;
      }
      if (result != null) {
        finish(result);
        return;
      }
      onUpdate?.call(List<AutoTryMethod>.of(inFlightMethods), nextIndex);
      // 失败腾位：立即补下一个，不等错峰（保速度）。
      if (nextIndex < methods.length && inFlight < maxConcurrent) {
        staggerTimer?.cancel();
        startNext();
      } else {
        maybeFinishExhausted();
      }
    }());
  }

  startNext();
  return completer.future;
}
