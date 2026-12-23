import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/chain_exit_models.dart';
import '../models/front_proxy.dart';
import '../state/app_controller.dart';
import '../widgets/common.dart';

/// 前置代理（机场订阅）：本地 → 机场节点 → WARP → 出口。
///
/// 前置核心（sing-box / Xray 双核心，按协议路由）在本机开 SOCKS 入口
/// 127.0.0.1:2080；WARP 出站先经机场节点，可绕过本地 UDP/端点封锁。
/// 订阅 URL 与节点凭据只存本机 SharedPreferences，不上传。
/// 状态行如实显示核心进程状态：未启动就说未启动，不假装已连接。
class FrontProxyScreen extends StatefulWidget {
  const FrontProxyScreen({required this.controller, super.key});

  final AppController controller;

  @override
  State<FrontProxyScreen> createState() => _FrontProxyScreenState();
}

// 持久化键（订阅 URL 含凭据，只存本地）。
const String _kEnabled = 'mono_front_enabled';
const String _kTopology = 'mono_front_topology';
const String _kSubscriptionUrl = 'mono_front_subscription_url';
const String _kNodes = 'mono_front_nodes';
const String _kSelectedId = 'mono_front_selected_id';
const String _kDefaultCore = 'mono_front_default_core';
const String _kDnsPreset = 'mono_front_dns_preset';
const String _kFavorites = 'mono_front_favorites';
const String _kLatencyHistory = 'mono_front_latency_history';
const String _kAutoUpdateHours = 'mono_front_auto_update_hours';
const String _kLastSubUpdate = 'mono_front_last_sub_update';
const String _kAutoFailover = 'mono_front_auto_failover';
const String _kSessionLog = 'mono_front_session_log';
const String _kBuff = 'mono_front_buff';

/// 前置核心进程持有者（静态，离开页面再回来仍能看到真实状态）。
abstract final class _FrontCoreProcess {
  static Process? process;
  static CoreKind? core;
  static String? nodeId;
  static String message = '核心未启动';

  /// 安卓核心进程在 Kotlin 侧（FrontCoreProcess），Dart 只记状态。
  static bool _androidRunning = false;
  static const MethodChannel _androidChannel = MethodChannel(
    'com.roi.mono/front_core',
  );

  static bool get running => process != null || _androidRunning;

  static Future<String> start(FrontNode node, CoreKind kind, DnsPreset dns, [BuffSettings buff = const BuffSettings()]) async {
    await stop(silent: true);
    if (Platform.isAndroid) {
      // 安卓：核心以 jniLibs 可执行文件打包（libsingbox.so / libxray.so），
      // Kotlin 侧从 nativeLibraryDir 拉起，配置写应用私有目录。
      try {
        final outcome = await _androidChannel
            .invokeMapMethod<String, Object?>('start', <String, Object?>{
              'core': kind.name,
              'config': frontCoreConfigJson(node, kind, dns: dns, buff: buff),
            });
        _androidRunning = outcome?['running'] == true;
        message = '${outcome?['message'] ?? '核心未启动：安卓通道无返回'}';
        if (!_androidRunning) {
          // 容错：剥可选字段的极简配置重试一次。
          final retry = await _androidChannel
              .invokeMapMethod<String, Object?>('start', <String, Object?>{
                'core': kind.name,
                'config': frontCoreConfigJsonMinimal(node, kind, dns: dns, buff: buff),
              });
          if (retry?['running'] == true) {
            _androidRunning = true;
            message = '核心运行中（极简配置容错启动），本地 SOCKS 127.0.0.1:2080';
          } else {
            message = '$message；极简重试也失败：${retry?['message'] ?? ''}';
          }
        }
        if (_androidRunning) {
          core = kind;
          nodeId = node.id;
        }
      } on Object catch (error) {
        _androidRunning = false;
        message = '核心未启动：安卓启动通道失败（$error）';
      }
      return message;
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final binaryName = switch (kind) {
      CoreKind.singBox => Platform.isWindows ? 'sing-box.exe' : 'sing-box',
      CoreKind.xray => Platform.isWindows ? 'xray.exe' : 'xray',
    };
    final binaryPath =
        '$exeDir${Platform.pathSeparator}cores${Platform.pathSeparator}$binaryName';
    if (!File(binaryPath).existsSync()) {
      message = '核心未启动：找不到核心文件 $binaryPath（安装包可能不完整）';
      return message;
    }
    final configFile = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}mono_front_core.json',
    );
    try {
      await configFile.writeAsString(frontCoreConfigJson(node, kind, dns: dns, buff: buff));
    } on Object catch (error) {
      message = '核心未启动：写临时配置失败（$error）';
      return message;
    }
    final Process started;
    try {
      started = await Process.start(binaryPath, <String>[
        'run',
        if (kind == CoreKind.singBox) '-c' else '-config',
        configFile.path,
      ]);
    } on Object catch (error) {
      message = '核心未启动：${kind.label} 进程拉起失败（$error）';
      return message;
    }
    process = started;
    core = kind;
    nodeId = node.id;
    var stderrTail = '';
    started.stderr.transform(utf8.decoder).listen((chunk) {
      stderrTail = (stderrTail + chunk);
      if (stderrTail.length > 2000) {
        stderrTail = stderrTail.substring(stderrTail.length - 2000);
      }
    });
    unawaited(started.stdout.drain<void>());
    var exited = false;
    unawaited(
      started.exitCode.then((code) {
        exited = true;
        if (identical(process, started)) {
          process = null;
          core = null;
          nodeId = null;
          message =
              '核心已退出（退出码 $code）'
              '${stderrTail.trim().isEmpty ? '' : '：${stderrTail.trim().split('\n').reversed.take(3).toList().reversed.join(' | ')}'}';
        }
      }),
    );
    // 给核心一点时间绑端口/校验配置，秒退就能当场报出来。
    await Future<void>.delayed(const Duration(milliseconds: 700));
    if (exited || process == null) return message;
    message =
        '核心运行中：${kind.label}（PID ${started.pid}），'
        '本地 SOCKS $frontCoreListenAddress:$frontCoreListenPort（UDP 开）';
    return message;
  }

  /// 以任意 sing-box 配置启动（OpenVPN UDP 本地中继用）。
  static Future<String> startCustomSingBox(String configJson) async {
    await stop(silent: true);
    if (Platform.isAndroid) {
      try {
        final outcome = await _androidChannel
            .invokeMapMethod<String, Object?>('start', <String, Object?>{
              'core': CoreKind.singBox.name,
              'config': configJson,
            });
        _androidRunning = outcome?['running'] == true;
        message = '${outcome?['message'] ?? '中继未启动'}';
        if (_androidRunning) core = CoreKind.singBox;
      } on Object catch (error) {
        _androidRunning = false;
        message = 'UDP 中继未启动：$error';
      }
      return message;
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final binaryPath = '$exeDir${Platform.pathSeparator}cores${Platform.pathSeparator}'
        '${Platform.isWindows ? 'sing-box.exe' : 'sing-box'}';
    if (!File(binaryPath).existsSync()) {
      message = 'UDP 中继未启动：找不到 sing-box 核心';
      return message;
    }
    final configFile = File('${Directory.systemTemp.path}${Platform.pathSeparator}mono_front_core.json');
    await configFile.writeAsString(configJson);
    process = await Process.start(binaryPath, <String>['run', '-c', configFile.path]);
    core = CoreKind.singBox;
    unawaited(process!.stdout.drain<void>());
    unawaited(process!.stderr.drain<void>());
    await Future<void>.delayed(const Duration(milliseconds: 700));
    message = process == null ? 'UDP 中继已退出' : 'UDP 中继运行中：127.0.0.1:11940 → 机场节点 → OpenVPN';
    return message;
  }

  static Future<String> stop({bool silent = false}) async {
    final current = process;
    process = null;
    core = null;
    nodeId = null;
    if (Platform.isAndroid) {
      final wasRunning = _androidRunning;
      _androidRunning = false;
      try {
        final outcome = await _androidChannel
            .invokeMapMethod<String, Object?>('stop');
        if (!silent) {
          message =
              '${outcome?['message'] ?? (wasRunning ? '核心已停止' : '核心未启动')}';
        }
      } on Object {
        if (!silent) message = wasRunning ? '核心已停止' : '核心未启动';
      }
      return message;
    }
    if (current != null) {
      current.kill();
      if (!silent) message = '核心已停止';
    } else if (!silent) {
      message = '核心未启动';
    }
    return message;
  }
}

class _FrontProxyScreenState extends State<FrontProxyScreen> {
  final TextEditingController _urlController = TextEditingController();
  final TextEditingController _pasteController = TextEditingController();
  final TextEditingController _ovpnController = TextEditingController();

  bool _loaded = false;
  bool _enabled = false;

  /// 'direct' 直连 WARP；'front' 前置 → WARP。
  String _topology = 'direct';
  List<FrontNode> _nodes = const <FrontNode>[];
  String? _selectedId;
  CoreKind _defaultCore = CoreKind.singBox;
  DnsPreset _dnsPreset = dnsPresets.first;
  bool _busy = false;
  bool _testingAll = false;
  String? _notice;
  final Map<String, String> _latency = <String, String>{};
  final Set<String> _testing = <String>{};
  final Set<String> _favorites = <String>{};
  final Map<String, List<int>> _history = <String, List<int>>{};
  int _autoUpdateHours = 0;
  bool _autoFailover = false;
  List<String> _sessionLog = <String>[];
  BuffSettings _buff = const BuffSettings();
  String _transportFilter = 'all'; // all/tcp/ws/grpc/httpupgrade/xhttp/h2/kcp/quic/udp
  Timer? _failoverTimer;

  List<FrontNode> get _visibleNodes => _transportFilter == 'all'
      ? _nodes
      : _nodes.where((n) => _transportFilter == 'udp'
          ? n.udpCapability == '原生UDP'
          : n.transport == _transportFilter).toList();

  FrontNode? get _selected {
    for (final node in _nodes) {
      if (node.id == _selectedId) return node;
    }
    return _nodes.isEmpty ? null : _nodes.first;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _urlController.dispose();
    _pasteController.dispose();
    _ovpnController.dispose();
    _failoverTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final nodes = <FrontNode>[];
    final rawNodes = prefs.getString(_kNodes);
    if (rawNodes != null) {
      try {
        final decoded = jsonDecode(rawNodes);
        if (decoded is List) {
          for (final item in decoded) {
            final node = FrontNode.fromJson(item);
            if (node != null) nodes.add(node);
          }
        }
      } on Object {
        // 本地节点 JSON 损坏时按空列表处理，重新拉取订阅即可。
      }
    }
    if (!mounted) return;
    setState(() {
      _enabled = prefs.getBool(_kEnabled) ?? false;
      _topology = prefs.getString(_kTopology) ?? 'direct';
      _urlController.text = prefs.getString(_kSubscriptionUrl) ?? '';
      _nodes = nodes;
      _selectedId = prefs.getString(_kSelectedId);
      if (!nodes.any((node) => node.id == _selectedId)) {
        _selectedId = nodes.isEmpty ? null : nodes.first.id;
      }
      _defaultCore =
          CoreKind.fromName(prefs.getString(_kDefaultCore)) ?? CoreKind.singBox;
      _dnsPreset = dnsPresetById(prefs.getString(_kDnsPreset));
      try {
        _buff = BuffSettings.fromJson(jsonDecode(prefs.getString(_kBuff) ?? 'null'));
      } on Object { _buff = const BuffSettings(); }
      if (_buff.coreChoice == 'xray') _defaultCore = CoreKind.xray;
      if (_buff.coreChoice == 'singBox') _defaultCore = CoreKind.singBox;
      _loaded = true;
      _favorites.addAll(prefs.getStringList(_kFavorites) ?? const <String>[]);
      _autoUpdateHours = prefs.getInt(_kAutoUpdateHours) ?? 0;
      _autoFailover = prefs.getBool(_kAutoFailover) ?? false;
      _sessionLog = prefs.getStringList(_kSessionLog) ?? <String>[];
      try {
        final hist = jsonDecode(prefs.getString(_kLatencyHistory) ?? '{}');
        if (hist is Map) {
          hist.forEach((k, v) {
            if (v is List) {
              _history['$k'] = <int>[for (final e in v) if (e is num) e.toInt()];
            }
          });
        }
      } on Object { /* 历史损坏忽略 */ }
    });
    _armFailover();
    // 订阅自动更新：到期且有链接时静默拉取。
    final prefs2 = await SharedPreferences.getInstance();
    final last = prefs2.getInt(_kLastSubUpdate) ?? 0;
    if (_autoUpdateHours > 0 &&
        _urlController.text.trim().isNotEmpty &&
        DateTime.now().millisecondsSinceEpoch - last >
            _autoUpdateHours * 3600 * 1000) {
      unawaited(_fetchSubscription());
    }
  }

  /// 保存设置。节点列表只在导入/改核心指定时重写，避免大订阅下
  /// 每次点选节点都全量 JSON 编码几千个节点。
  Future<void> _save({bool nodesChanged = false}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kEnabled, _enabled);
    await prefs.setString(_kTopology, _topology);
    await prefs.setString(_kSubscriptionUrl, _urlController.text.trim());
    if (nodesChanged) {
      await prefs.setString(
        _kNodes,
        jsonEncode(<Object?>[for (final node in _nodes) node.toJson()]),
      );
    }
    final selected = _selected;
    if (selected != null) {
      await prefs.setString(_kSelectedId, selected.id);
    } else {
      await prefs.remove(_kSelectedId);
    }
    await prefs.setString(_kDefaultCore, _defaultCore.name);
    await prefs.setString(_kDnsPreset, _dnsPreset.id);
    await prefs.setStringList(_kFavorites, _favorites.toList());
    await prefs.setInt(_kAutoUpdateHours, _autoUpdateHours);
    await prefs.setBool(_kAutoFailover, _autoFailover);
    await prefs.setStringList(_kSessionLog, _sessionLog);
    await prefs.setString(_kLatencyHistory, jsonEncode(_history));
    await prefs.setString(_kBuff, jsonEncode(_buff.toJson()));
  }

  void _setNotice(String? notice) {
    if (mounted) setState(() => _notice = notice);
  }

  /// 导入一批新节点：保留同 id 节点的核心指定，选中项尽量对齐。
  void _importNodes(List<FrontNode> incoming, String source) {
    if (incoming.isEmpty) {
      _setNotice('$source：没有解析出可用节点（支持 ss/vmess/vless/trojan/hy2/tuic/socks5/http、base64 与 Clash YAML）');
      return;
    }
    final overrides = <String, CoreKind?>{
      for (final node in _nodes) node.id: node.coreOverride,
    };
    final merged = <FrontNode>[
      for (final node in incoming)
        overrides[node.id] == null
            ? node
            : node.copyWith(coreOverride: overrides[node.id]),
    ];
    setState(() {
      _nodes = merged;
      if (!merged.any((node) => node.id == _selectedId)) {
        _selectedId = merged.first.id;
      }
      _latency.clear();
      _notice = '$source：已导入 ${merged.length} 个节点';
    });
    unawaited(_save(nodesChanged: true));
  }

  Future<void> _fetchSubscription() async {
    final urlText = _urlController.text.trim();
    final uri = Uri.tryParse(urlText);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      _setNotice('订阅链接无效：需要完整的 http(s):// 地址');
      return;
    }
    setState(() => _busy = true);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.userAgentHeader, 'Zero/0.6 front-proxy');
      request.headers.set(HttpHeaders.acceptHeader, '*/*');
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 20));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        _setNotice('拉取订阅失败：服务器返回 HTTP ${response.statusCode}（链接可能已失效）');
        return;
      }
      _importNodes(parseSubscriptionBody(body), '订阅拉取');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_kLastSubUpdate, DateTime.now().millisecondsSinceEpoch);
    } on Object catch (error) {
      _setNotice('拉取订阅失败：$error');
    } finally {
      client.close(force: true);
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      _setNotice('剪贴板是空的');
      return;
    }
    if (text.startsWith('http://') || text.startsWith('https://')) {
      // 剪贴板里是 http(s) 单行链接时按订阅链接处理，填入链接框；
      // http 节点链接请用下方文本框导入，避免与订阅链接混淆。
      if (!text.contains('\n')) {
        setState(() => _urlController.text = text);
        _setNotice('已把剪贴板里的订阅链接填入上方，点「拉取订阅」导入');
        unawaited(_save());
        return;
      }
    }
    _importNodes(parseSubscriptionBody(text), '剪贴板导入');
  }

  /// [batch] 为全部测速时只改数据不逐个 setState，由 _testAll 分批刷新，
  /// 避免几千节点时每次测速都重建整个列表。
  Future<void> _testNode(FrontNode node, {bool batch = false}) async {
    if (node.protocol.isUdpNative) {
      if (batch) {
        _latency[node.id] = '${node.transportLabel} · 原生UDP，不做 TCP 测速';
      } else {
        setState(() => _latency[node.id] = '${node.transportLabel} · 原生UDP，不做 TCP 测速');
      }
      return;
    }
    if (_testing.contains(node.id)) return;
    if (batch) {
      _testing.add(node.id);
      _latency[node.id] = '测速中…';
    } else {
      setState(() {
        _testing.add(node.id);
        _latency[node.id] = '测速中…';
      });
    }
    final watch = Stopwatch()..start();
    String result;
    try {
      final socket = await Socket.connect(
        node.server,
        node.port,
        timeout: const Duration(milliseconds: 1200),
      );
      if (node.tls) {
        try {
          final secure = await SecureSocket.secure(socket,
              host: node.sni.isNotEmpty ? node.sni : node.server,
              onBadCertificate: (_) => true)
              .timeout(const Duration(milliseconds: 1500));
          watch.stop();
          secure.destroy();
          result = '${watch.elapsedMilliseconds} ms（TCP+TLS）';
        } on Object {
          watch.stop();
          socket.destroy();
          result = '${watch.elapsedMilliseconds} ms（TCP，TLS 未完成）';
        }
      } else {
        watch.stop();
        socket.destroy();
        result = '${watch.elapsedMilliseconds} ms（TCP 连接）';
      }
    } on TimeoutException {
      result = '超时';
    } on Object {
      result = '连接失败';
    }
    _testing.remove(node.id);
    _latency[node.id] = result;
    final msValue = int.tryParse(result.split(' ').first);
    if (msValue != null) {
      final list = _history.putIfAbsent(node.id, () => <int>[]);
      list.add(msValue);
      if (list.length > 20) list.removeRange(0, list.length - 20);
      unawaited(_save());
    }
    if (!batch && mounted) setState(() {});
  }

  Future<void> _testAll() async {
    if (_testingAll || _nodes.isEmpty) return;
    setState(() => _testingAll = true);
    // 16 路并发分批：串行测几千节点（单个最长 3 秒超时）要等几小时。
    const batchSize = 48;
    for (var start = 0; start < _nodes.length; start += batchSize) {
      if (!mounted) break;
      final end = start + batchSize > _nodes.length
          ? _nodes.length
          : start + batchSize;
      await Future.wait(<Future<void>>[
        for (var index = start; index < end; index++)
          _testNode(_nodes[index], batch: true),
      ]);
      if (mounted) setState(() {});
    }
    if (mounted) {
      setState(() {
        _testingAll = false;
        int ms(FrontNode n) => int.tryParse((_latency[n.id] ?? '').split(' ').first) ?? 1 << 30;
        _nodes = <FrontNode>[..._nodes]..sort((a, b) {
          final fa = _favorites.contains(a.id) ? 0 : 1;
          final fb = _favorites.contains(b.id) ? 0 : 1;
          return fa != fb ? fa.compareTo(fb) : ms(a).compareTo(ms(b));
        });
      });
      unawaited(_save(nodesChanged: true));
    }
  }

  Future<void> _setEnabled(bool value) async {
    if (!value) {
      setState(() {
        _enabled = false;
        _topology = 'direct';
      });
      await _FrontCoreProcess.stop();
      _setNotice(_FrontCoreProcess.message);
      await _save();
      return;
    }
    final node = _selected;
    if (node == null) {
      _setNotice('先导入并选中一个机场节点，再启用前置代理');
      return;
    }
    setState(() {
      _enabled = true;
      if (_topology == 'direct') _topology = 'front';
      _busy = true;
    });
    final kind = routeCore(node, _defaultCore);
    final invalid = validateTransport(node, kind);
    if (invalid != null) {
      setState(() { _busy = false; _enabled = false; _notice = '传输组合无效：$invalid'; });
      return;
    }
    final message = await _FrontCoreProcess.start(node, kind, _dnsPreset, _buff);
    if (mounted) {
      setState(() {
        _busy = false;
        // 核心没起来就如实关掉开关，状态行说明原因。
        if (!_FrontCoreProcess.running) {
          _enabled = false;
          _topology = 'direct';
        }
        _notice = message;
      });
    }
    await _save();
  }

  Future<void> _restartIfRunning() async {
    if (!_enabled || _topology == 'direct') return;
    final node = _selected;
    if (node == null) return;
    final message = await _FrontCoreProcess.start(
      node,
      routeCore(node, _defaultCore),
      _dnsPreset,
      _buff,
    );
    _setNotice(message);
  }


  void _logSession(String event) {
    final now = DateTime.now();
    final stamp = '${now.month}/${now.day} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    _sessionLog = <String>['$stamp $event', ..._sessionLog].take(30).toList();
    unawaited(_save());
  }

  void _armFailover() {
    _failoverTimer?.cancel();
    if (!_autoFailover) return;
    _failoverTimer = Timer.periodic(Duration(seconds: _buff.reconnect == 'aggressive' ? 20 : _buff.reconnect == 'off' ? 300 : 60), (_) async {
      if (!_enabled || _topology == 'direct' || _busy) return;
      final node = _selected;
      if (node == null || node.protocol.isUdpNative) return;
      await _testNode(node, batch: true);
      final result = _latency[node.id] ?? '';
      if (int.tryParse(result.split(' ').first) != null) return;
      // 当前节点不通：切到收藏优先、历史延迟最低的其它节点。
      final candidates = _nodes.where((n) => n.id != node.id && !n.protocol.isUdpNative).toList()
        ..sort((a, b) {
          final fa = _favorites.contains(a.id) ? 0 : 1;
          final fb = _favorites.contains(b.id) ? 0 : 1;
          if (fa != fb) return fa.compareTo(fb);
          int avg(FrontNode n) {
            final h = _history[n.id];
            return (h == null || h.isEmpty) ? 1 << 30 : h.reduce((x, y) => x + y) ~/ h.length;
          }
          return avg(a).compareTo(avg(b));
        });
      if (candidates.isEmpty) return;
      setState(() => _selectedId = candidates.first.id);
      _logSession('故障转移 ${node.displayName} → ${candidates.first.displayName}');
      await _save();
      await _restartIfRunning();
      _setNotice('故障转移：已切到 ${candidates.first.displayName}');
    });
  }

  /// 一键链路向导：选最优节点 → 按拓扑启动前置 → OpenVPN 出口应用内导入拨号 → 连接。
  Future<void> _oneTapChain() async {
    if (_busy) return;
    if (_topology != 'warp_open' && _topology != 'direct' && _selected == null) {
      _setNotice('先导入订阅节点，再一键连接');
      return;
    }
    setState(() => _busy = true);
    try {
      // 1) 自动选最优（收藏优先，其次历史延迟）。
      if (_nodes.isNotEmpty && _topology != 'direct') {
        final sorted = <FrontNode>[..._nodes]..sort((a, b) {
            final fa = _favorites.contains(a.id) ? 0 : 1;
            final fb = _favorites.contains(b.id) ? 0 : 1;
            if (fa != fb) return fa.compareTo(fb);
            int avg(FrontNode n) {
              final h = _history[n.id];
              return (h == null || h.isEmpty) ? 1 << 30 : h.reduce((x, y) => x + y) ~/ h.length;
            }
            return avg(a).compareTo(avg(b));
          });
        setState(() => _selectedId = sorted.first.id);
      }
      // 2) OpenVPN 出口：生成前置配置并应用内导入为链式出口（真拨号，非复制）。
      if (_topology == 'front_open' || _topology == 'warp_open') {
        final raw = _ovpnController.text.trim();
        if (raw.isEmpty) {
          _setNotice('先粘贴或从文件导入 .ovpn，再一键连接');
          return;
        }
        await _dialOpenVpn(raw);
        if (_notice != null && _notice!.contains('失败')) return;
      } else if (_topology == 'front') {
        await _setEnabled(true);
      }
      // 3) 连接 WARP（已连接则不动）。
      if (!widget.controller.snapshot.isConnected) {
        await widget.controller.connectOrDisconnect();
      }
      _logSession('一键连接 $_topology ${_selected?.displayName ?? ''}');
      _setNotice('一键链路已启动：$_topology${_selected == null ? '' : ' · ${_selected!.displayName}'}');
    } on Object catch (error) {
      _setNotice('一键连接失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
      await _save();
    }
  }

  /// OpenVPN 应用内拨号：TCP 经 socks-proxy 前置；UDP 经本地中继（机场）或 WARP 链式。
  Future<void> _dialOpenVpn(String raw) async {
    final isTcp = openVpnIsTcp(raw);
    String config;
    if (_topology == 'front_open' && !isTcp) {
      final node = _selected;
      if (node == null) { _setNotice('先选机场节点'); return; }
      final relay = buildOpenVpnUdpRelay(node, raw, dohUrl: _dnsPreset.dohUrl, buff: _buff);
      if (relay == null) {
        _setNotice('UDP 中继生成失败：配置缺 remote 或节点为 WireGuard');
        return;
      }
      final msg = await _FrontCoreProcess.startCustomSingBox(jsonEncode(relay.singBox));
      if (!_FrontCoreProcess.running) { _setNotice('失败：$msg'); return; }
      config = relay.ovpn;
      setState(() { _enabled = true; });
    } else {
      if (_topology == 'front_open') await _setEnabled(true);
      final port = _topology == 'warp_open' ? 1080 : frontCoreListenPort;
      config = buildOpenVpnFrontConfig(raw, proxyPort: port, buff: _buff);
    }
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
      _setNotice('OpenVPN 导入失败：${result.error ?? '无预览'}（需账号密码的配置请到链式出口页补凭据）');
      return;
    }
    final profile = widget.controller.activeProfile;
    final saved = await widget.controller.saveNetwork(
      profile.copyWith(
        chainExit: ChainExitSettings(
          enabled: true,
          source: ChainSource.openvpnCustom,
          profileId: preview.id,
          revision: preview.revision,
        ),
        vpnGate: profile.vpnGate.copyWith(enabled: false),
      ),
      changedFields: <String>['chain_exit', 'vpn_gate'],
    );
    _setNotice(saved
        ? 'OpenVPN 出口已应用内导入并启用（${isTcp ? 'TCP 经前置 SOCKS' : 'UDP 经本地中继/WARP 链式'}），连接即拨号'
        : 'OpenVPN 出口保存失败：${widget.controller.lastError ?? ''}');
    _logSession('OpenVPN 出口导入 ${preview.host}:${preview.port}');
  }

  Future<void> _importOvpnFile() async {
    try {
      final files = await widget.controller.pickChainConfigurations();
      if (files.isEmpty) return;
      final picked = files.first;
      if (picked.errorCode != null || picked.configuration == null) {
        _setNotice('文件读取失败：${picked.errorCode ?? ''}');
        return;
      }
      setState(() => _ovpnController.text = picked.configuration!);
      _setNotice('已导入文件 ${picked.name}，点「一键连接」或「应用内拨号」');
    } on Object catch (error) {
      _setNotice('文件导入失败：$error（可改粘贴内容）');
    }
  }

  Future<void> _exportBackup() async {
    final data = <String, Object?>{
      'zero_backup': 1,
      'subscription_url': _urlController.text.trim(),
      'topology': _topology,
      'dns': _dnsPreset.id,
      'default_core': _defaultCore.name,
      'favorites': _favorites.toList(),
      'buff': _buff.toJson(),
      'nodes': <Object?>[for (final n in _nodes) n.toJson()],
    };
    await Clipboard.setData(ClipboardData(text: jsonEncode(data)));
    _setNotice('备份已复制到剪贴板（含节点凭据，只发给自己）');
  }

  Future<void> _importBackup() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    try {
      final decoded = jsonDecode(clip?.text ?? '');
      if (decoded is! Map || decoded['zero_backup'] != 1) {
        _setNotice('剪贴板里不是 ゼロ 备份');
        return;
      }
      final nodes = <FrontNode>[];
      final rawNodes = decoded['nodes'];
      if (rawNodes is List) {
        for (final item in rawNodes) {
          final node = FrontNode.fromJson(item);
          if (node != null) nodes.add(node);
        }
      }
      setState(() {
        _urlController.text = '${decoded['subscription_url'] ?? ''}';
        _topology = '${decoded['topology'] ?? 'direct'}';
        _dnsPreset = dnsPresetById(decoded['dns'] as String?);
        _defaultCore = CoreKind.fromName(decoded['default_core'] as String?) ?? CoreKind.singBox;
        _buff = BuffSettings.fromJson(decoded['buff']);
        _favorites
          ..clear()
          ..addAll(<String>[for (final e in (decoded['favorites'] as List? ?? const <Object?>[])) '$e']);
        if (nodes.isNotEmpty) {
          _nodes = nodes;
          _selectedId = nodes.first.id;
        }
      });
      await _save(nodesChanged: true);
      _setNotice('备份已恢复：${nodes.length} 个节点');
    } on Object catch (error) {
      _setNotice('备份恢复失败：$error');
    }
  }

  Future<void> _diagnose() async {
    final lines = <String>['ゼロ 诊断 ${DateTime.now()}'];
    lines.add('拓扑 $_topology · 核心 ${_FrontCoreProcess.message}');
    final node = _selected;
    if (node != null) {
      await _testNode(node, batch: true);
      lines.add('节点 ${node.displayName} ${node.protocol.label} ${node.server}:${node.port} 延迟 ${_latency[node.id]}');
    } else {
      lines.add('节点 未选');
    }
    lines.add('DNS ${_dnsPreset.name} DoH ${_dnsPreset.dohUrl}');
    lines.add('Buff 预设 ${_buff.preset} 核心 ${_buff.coreChoice} 分片 ${_buff.tlsFragment} Mux ${_buff.mux}');
    lines.add('WARP ${widget.controller.snapshot.isConnected ? '已连接' : '未连接'}');
    await Clipboard.setData(ClipboardData(text: lines.join('\n')));
    _setNotice('诊断完成并已复制：\n${lines.join('\n')}');
  }

  /// Buff 变更统一入口：手动改变自定义，保存，运行中重启核心生效；
  /// Kill Switch 同步到全局 profile（与设置页同一个开关）。
  void _applyBuff(BuffSettings next,
      {bool preset = false, bool fromDialog = false}) {
    final previous = _buff;
    final selectedNode = _selected;
    final before = selectedNode == null
        ? const <String>[]
        : buffConflicts(
            selectedNode, routeCore(selectedNode, _defaultCore), previous);
    setState(() {
      _buff = preset ? next : next.copyWith(preset: 'custom');
      if (_buff.coreChoice == 'xray') _defaultCore = CoreKind.xray;
      if (_buff.coreChoice == 'singBox') _defaultCore = CoreKind.singBox;
    });
    unawaited(_save());
    _armFailover();
    unawaited(_restartIfRunning());
    if (_buff.killSwitch != widget.controller.activeProfile.killSwitch &&
        !widget.controller.networkShortcutsLocked) {
      unawaited(widget.controller.saveNetwork(
        widget.controller.activeProfile.copyWith(killSwitch: _buff.killSwitch),
        changedFields: const <String>['kill_switch'],
      ));
    }
    // 新引入的冲突弹提醒：说明不能和什么一起开，可保留（自动跳过）或撤销。
    if (!fromDialog && selectedNode != null && mounted) {
      final after = buffConflicts(
          selectedNode, routeCore(selectedNode, _defaultCore), _buff);
      final fresh = after.where((w) => !before.contains(w)).toList();
      if (fresh.isNotEmpty) {
        unawaited(showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Buff 冲突提醒'),
            content: Text(
                '${fresh.map((w) => '• $w').join('\n')}\n\n'
                '保留则冲突项自动跳过、不影响其它 Buff；撤销则恢复刚才的选择。'),
            actions: <Widget>[
              TextButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  _applyBuff(previous, preset: true, fromDialog: true);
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
  }

  Widget _buffSwitch(String title, String? subtitle, bool value,
      ValueChanged<bool>? onChanged) {
    return SwitchListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      subtitle: subtitle == null ? null : Text(subtitle),
      value: value,
      onChanged: onChanged == null
          ? null
          : (v) => onChanged(v),
    );
  }

  Widget _buffChips<T>(String title, List<(T, String)> options, T current,
      ValueChanged<T> onPick, {String? desc}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(width: 92, child: Padding(
            padding: const EdgeInsets.only(top: 8), child: Text(title))),
          Expanded(child: Wrap(spacing: 6, runSpacing: 6, children: <Widget>[
            for (final o in options)
              ChoiceChip(
                visualDensity: VisualDensity.compact,
                label: Text(o.$2),
                selected: current == o.$1,
                onSelected: (_) => onPick(o.$1),
              ),
          ])),
          ],
          ),
          if (desc != null)
            Padding(
              padding: const EdgeInsets.only(left: 92, top: 2),
              child: Text(desc,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selected = _selected;
    return SubPage(
      title: '前置代理 · ゼロ',
      backLabel: widget.controller.strings.get('back'),
      subtitle: '本地 → 机场节点 → WARP → 出口',
      child: !_loaded
          ? const Padding(
              padding: EdgeInsets.all(32),
              child: Center(child: CircularProgressIndicator()),
            )
          : PanelStack(
              spacing: 32,
              children: <Widget>[
                if (_notice != null)
                  WarningBanner(
                    title: '前置代理',
                    message: _notice!,
                    onDismiss: () => _setNotice(null),
                  ),
                ContentGroup(
                  title: '一键链路向导',
                  hint: '选最优节点（收藏优先）→ 按下方拓扑启动 → OpenVPN 出口应用内拨号 → 连接。不用一步步点。',
                  children: <Widget>[
                    ContentSection(padding: RowInsets.row, children: <Widget>[
                      FilledButton.icon(
                        onPressed: _busy ? null : () => unawaited(_oneTapChain()),
                        icon: const Icon(LucideIcons.zap, size: 18),
                        label: Text(_busy ? '连接中…' : '一键连接'),
                      ),
                      const SizedBox(height: 8),
                      Text('当前：$_topology${selected == null ? '' : ' · ${selected.displayName}'}'
                          '${_favorites.isEmpty ? '' : ' · 收藏 ${_favorites.length}'}',
                          style: theme.textTheme.bodySmall),
                    ]),
                  ],
                ),
                ContentGroup(
                  title: '拓扑',
                  hint: '前置模式下 WARP 流量先经机场节点，可绕过本地 UDP/端点封锁；'
                      '直连模式不经过机场。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        Wrap(spacing: 8, runSpacing: 8, children: <Widget>[
                          for (final mode in const <(String,String)>[
                            ('direct','直连 WARP'),('front','机场 → WARP'),
                            ('front_open','机场 → OpenVPN'),('warp_open','WARP → OpenVPN')])
                            ChoiceChip(label: Text(mode.$2), selected: _topology == mode.$1,
                              onSelected: _busy ? null : (_) {
                                if (mode.$1 == 'direct') { unawaited(_setEnabled(false)); }
                                else { setState(() => _topology = mode.$1); unawaited(_setEnabled(true)); }
                              }),
                        ]),
                        const SizedBox(height: 12),
                        Text(
                          switch (_topology) {
                            'front' => '本地 → ${selected?.displayName ?? '（未选节点）'} → WARP → 出口',
                            'front_open' => '本地 → ${selected?.displayName ?? '（未选节点）'} → OpenVPN → 出口',
                            'warp_open' => '本地 → WARP → OpenVPN → 出口（链式出口页导入 .ovpn）',
                            _ => '本地 → WARP → 出口',
                          },
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (selected != null) ...<Widget>[
                          const SizedBox(height: 8),
                          Wrap(spacing: 6, runSpacing: 6, children: <Widget>[
                            _CoreBadge(label: selected.protocol.label, forced: false),
                            _CoreBadge(label: selected.transportLabel, forced: selected.xrayOnlyTransport),
                            _CoreBadge(label: selected.securityLabel, forced: false),
                            _CoreBadge(label: selected.udpCapability, forced: false),
                            _CoreBadge(label: routeCore(selected, _defaultCore).label, forced: selected.protocol.singBoxOnly || selected.xrayOnlyTransport),
                          ]),
                        ],
                        const SizedBox(height: 4),
                        Text(
                          '状态：${_FrontCoreProcess.message}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          secondary: const Icon(LucideIcons.play),
                          title: const Text('启用前置代理'),
                          subtitle: Text(
                            selected == null
                                ? '尚未选中节点'
                                : '节点 ${selected.displayName} · '
                                      '核心 ${routeCore(selected, _defaultCore).label} · '
                                      '本地 SOCKS $frontCoreListenAddress:$frontCoreListenPort',
                          ),
                          value: _enabled && _topology != 'direct',
                          onChanged: _busy
                              ? null
                              : (value) => unawaited(_setEnabled(value)),
                        ),
                      ],
                    ),
                  ],
                ),
                ContentGroup(
                  title: '订阅导入',
                  hint: '订阅 URL 含凭据，只保存在本机，不上传。'
                      '支持 base64 / 逐行链接 / Clash YAML。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        TextField(
                          controller: _urlController,
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                          enableSuggestions: false,
                          decoration: const InputDecoration(
                            labelText: '订阅链接',
                            hintText: 'https://…',
                          ),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: <Widget>[
                            FilledButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => unawaited(_fetchSubscription()),
                              icon: const Icon(LucideIcons.download, size: 16),
                              label: Text(_busy ? '处理中…' : '拉取订阅'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => unawaited(_pasteFromClipboard()),
                              icon: const Icon(
                                LucideIcons.clipboardPaste,
                                size: 16,
                              ),
                              label: const Text('粘贴剪贴板'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        TextField(
                          controller: _pasteController,
                          minLines: 2,
                          maxLines: 5,
                          autocorrect: false,
                          enableSuggestions: false,
                          decoration: const InputDecoration(
                            labelText: '粘贴节点链接 / 订阅内容',
                            hintText: 'ss://… / vmess://… / vless://… / hy2://…',
                          ),
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: _busy
                              ? null
                              : () => _importNodes(
                                  parseSubscriptionBody(_pasteController.text),
                                  '文本导入',
                                ),
                          icon: const Icon(LucideIcons.clipboard, size: 16),
                          label: const Text('解析导入'),
                        ),
                      ],
                    ),
                  ],
                ),
                ContentGroup(
                  title: '节点（${_nodes.length}）',
                  hint: '徽标=协议·传输·安全层·UDP能力·核心。点筛选只看某传输；长按/菜单编辑传输。',
                  children: <Widget>[
                    if (_nodes.isEmpty)
                      ContentSection(
                        padding: RowInsets.row,
                        child: const Text('还没有节点，先在上方导入订阅。'),
                      )
                    else ...<Widget>[
                      ContentSection(
                        padding: RowInsets.row,
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: OutlinedButton.icon(
                            onPressed: _testingAll
                                ? null
                                : () => unawaited(_testAll()),
                            icon: const Icon(LucideIcons.timer, size: 16),
                            label: Text(_testingAll ? '测速中…' : '全部测速（TCP）'),
                          ),
                        ),
                      ),
                      ContentSection(
                        padding: RowInsets.row,
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(children: <Widget>[
                            for (final f in const <(String, String)>[
                              ('all', '全部'), ('tcp', 'TCP'), ('ws', 'WS'),
                              ('grpc', 'gRPC'), ('httpupgrade', 'HTTPUpgrade'),
                              ('xhttp', 'XHTTP'), ('h2', 'H2'), ('kcp', 'mKCP'),
                              ('quic', 'QUIC'), ('udp', '原生UDP'),
                            ])
                              Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: ChoiceChip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text(f.$2),
                                  selected: _transportFilter == f.$1,
                                  onSelected: (_) =>
                                      setState(() => _transportFilter = f.$1),
                                ),
                              ),
                          ]),
                        ),
                      ),
                      if (_visibleNodes.length > 50)
                        // 大订阅懒加载：只构建可见行，不一次性建几千个 tile。
                        SizedBox(
                          height: 520,
                          child: ListView.builder(
                            itemCount: _visibleNodes.length,
                            itemBuilder: (context, index) => _nodeTile(
                              context,
                              _visibleNodes[index],
                              isSelected: _visibleNodes[index].id == _selectedId,
                            ),
                          ),
                        )
                      else
                        for (final node in _visibleNodes)
                          _nodeTile(
                            context,
                            node,
                            isSelected: node.id == _selectedId,
                          ),
                    ],
                  ],
                ),
                ContentGroup(
                  title: 'OpenVPN 出口',
                  hint: '机场→OpenVPN：先启用机场前置，再生成带 socks-proxy 的 .ovpn 导入 OpenVPN 客户端/链式出口；'
                      '只用配置里已公开的 remote。UDP 配置走本地 UDP 中继经机场节点转发（v0.6.1），或 WARP→OpenVPN 链式出口。',
                  children: <Widget>[
                    ContentSection(padding: RowInsets.row, children: <Widget>[
                      TextField(controller: _ovpnController, minLines: 3, maxLines: 8,
                        autocorrect: false, enableSuggestions: false,
                        decoration: const InputDecoration(labelText: '粘贴 .ovpn 内容', hintText: 'client\nproto tcp\nremote …')),
                      const SizedBox(height: 12),
                      Wrap(spacing: 8, runSpacing: 8, children: <Widget>[
                        FilledButton.icon(
                          onPressed: () {
                            final raw = _ovpnController.text.trim();
                            if (raw.isEmpty) { _setNotice('先粘贴 .ovpn 内容'); return; }
                            final port = _topology == 'warp_open' ? 1080 : frontCoreListenPort;
                            final out = buildOpenVpnFrontConfig(raw, proxyPort: port, buff: _buff);
                            Clipboard.setData(ClipboardData(text: out));
                            _setNotice(openVpnIsTcp(raw)
                              ? '已生成并复制：经 127.0.0.1:$port 前置拨号（含 tcp-nodelay/缓冲/mssfix/重连优化）'
                              : '已生成并复制；UDP 已注入优化参数；经机场需本地 UDP 中继，WARP 链式出口可直接用');
                          },
                          icon: const Icon(LucideIcons.copy, size: 16),
                          label: const Text('生成前置 .ovpn 并复制')),
                        OutlinedButton.icon(
                          onPressed: _busy ? null : () => unawaited(_importOvpnFile()),
                          icon: const Icon(LucideIcons.folderOpen, size: 16),
                          label: const Text('从文件导入 .ovpn')),
                        FilledButton.icon(
                          onPressed: _busy ? null : () {
                            final raw = _ovpnController.text.trim();
                            if (raw.isEmpty) { _setNotice('先粘贴或导入 .ovpn'); return; }
                            unawaited(_dialOpenVpn(raw));
                          },
                          icon: const Icon(LucideIcons.phoneCall, size: 16),
                          label: const Text('应用内拨号（启用出口）')),
                      ]),
                    ]),
                  ],
                ),
                ContentGroup(
                  title: '便利与自动化',
                  hint: '订阅自动更新、故障转移、备份恢复、一键诊断、会话记录。',
                  children: <Widget>[
                    ContentSection(padding: RowInsets.row, children: <Widget>[
                      Text('订阅自动更新', style: theme.textTheme.titleMedium),
                      const SizedBox(height: 8),
                      Wrap(spacing: 8, children: <Widget>[
                        for (final h in const <int>[0, 6, 12, 24])
                          ChoiceChip(
                            label: Text(h == 0 ? '关闭' : '每 $h 小时'),
                            selected: _autoUpdateHours == h,
                            onSelected: (_) {
                              setState(() => _autoUpdateHours = h);
                              unawaited(_save());
                            },
                          ),
                      ]),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('节点故障自动转移'),
                        subtitle: const Text('每分钟检测当前节点，不通自动切收藏/最快节点'),
                        value: _autoFailover,
                        onChanged: (v) {
                          setState(() => _autoFailover = v);
                          unawaited(_save());
                          _armFailover();
                        },
                      ),
                      Wrap(spacing: 8, runSpacing: 8, children: <Widget>[
                        OutlinedButton.icon(
                          onPressed: () => unawaited(_exportBackup()),
                          icon: const Icon(LucideIcons.save, size: 16),
                          label: const Text('导出备份（复制）')),
                        OutlinedButton.icon(
                          onPressed: () => unawaited(_importBackup()),
                          icon: const Icon(LucideIcons.folderOpen, size: 16),
                          label: const Text('从剪贴板恢复')),
                        OutlinedButton.icon(
                          onPressed: () => unawaited(_diagnose()),
                          icon: const Icon(LucideIcons.stethoscope, size: 16),
                          label: const Text('一键诊断')),
                      ]),
                      if (_sessionLog.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 12),
                        Text('会话记录', style: theme.textTheme.titleMedium),
                        for (final line in _sessionLog.take(8))
                          Text(line, style: theme.textTheme.bodySmall),
                      ],
                    ]),
                  ],
                ),
                ContentGroup(
                  title: '保障 Buff',
                  hint: '能叠的都叠；冲突项单选互斥，不支持当前节点/核心的自动跳过并在下方提示。改动即保存，运行中自动重启核心生效。',
                  children: <Widget>[
                    ContentSection(padding: RowInsets.row, children: <Widget>[
                      Wrap(spacing: 6, runSpacing: 6, children: <Widget>[
                        for (final preset in buffPresets)
                          ChoiceChip(
                            visualDensity: VisualDensity.compact,
                            label: Text(preset.$2),
                            selected: _buff.preset == preset.$1,
                            onSelected: preset.$1 == 'custom'
                                ? null
                                : (_) => _applyBuff(
                                    buffPreset(preset.$1)
                                        .copyWith(coreChoice: _buff.coreChoice),
                                    preset: true),
                          ),
                      ]),
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          switch (_buff.preset) {
                            'allround' =>
                              '全方面综合：抗封锁（轻分片/填充/ECH/指纹）+速度（FastOpen/竞速/EarlyData/0-RTT）+稳定（保活/重连/双DNS）+防护（防泄漏/Kill Switch）均衡；Mux 关避 Vision 冲突，Hy2 带宽跟随节点防乱填反伤。',
                            'stable' =>
                              '稳定优先：激进保活/重连、MTU 1280、阻断 IPv6；关分片/EarlyData/0-RTT 换兼容性，速度略让。',
                            'speed' =>
                              '速度优先：Mux+多路径+Hy2 Brutal 200M+大缓冲；关分片/填充/嗅探，抗封锁弱一些，Mux 与 Vision 冲突时自动跳过。',
                            'antiblock' =>
                              '抗封锁优先：强 TLS 分片+噪声填充+ECH/指纹+阻断 IPv6；握手更慢，sing-box 节点分片不生效。',
                            'powersave' =>
                              '省电：关竞速/双DNS/保活/分片/填充，Mux 减少连接数；断线发现与重连更慢。',
                            _ => '自定义：你手动改过的组合，冲突项会在下方和弹窗提醒。',
                          },
                          style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant),
                        ),
                      ),
                      if (selected != null)
                        for (final warning in buffConflicts(
                            selected, routeCore(selected, _defaultCore), _buff))
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text('⚠ $warning',
                                style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.error)),
                          ),
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        title: const Text('核心 / TCP'),
                        children: <Widget>[
                          _buffChips<String>('核心', const <(String, String)>[
                            ('auto', '自动'), ('singBox', 'sing-box'),
                            ('xray', 'Xray'),
                          ], _buff.coreChoice,
                              (v) => _applyBuff(_buff.copyWith(coreChoice: v)), desc: '自动=按协议选能承载的核心；强制 Xray 时 hy2/tuic 等 sing-box 专属协议仍自动回退。'),
                          _buffSwitch('TCP NoDelay', '减小延迟不攒包；OpenVPN TCP 直写，核心默认开启，无冲突',
                              _buff.tcpNoDelay,
                              (v) => _applyBuff(_buff.copyWith(tcpNoDelay: v))),
                          _buffSwitch('TCP Fast Open', '握手少一 RTT 更快；个别网络/服务端不支持会回退普通握手',
                              _buff.tcpFastOpen,
                              (v) => _applyBuff(_buff.copyWith(tcpFastOpen: v))),
                          _buffSwitch('多路径 MPTCP', '多路径并行传输；需服务端+系统支持，不支持时无效果不报错',
                              _buff.tcpMultiPath,
                              (v) => _applyBuff(_buff.copyWith(tcpMultiPath: v))),
                          _buffChips<String>('拥塞控制', const <(String, String)>[
                            ('', '系统默认'), ('bbr', 'BBR'),
                            ('cubic', 'Cubic'), ('reno', 'Reno'),
                          ], _buff.congestion,
                              (v) => _applyBuff(_buff.copyWith(congestion: v)), desc: 'TCP 发包节奏算法，BBR 抗丢包通常更快；sing-box 无此字段，仅 Xray/TUIC/Naïve 生效。'),
                          _buffChips<int>('MTU/MSS', const <(int, String)>[
                            (0, '自动'), (1400, '1400'), (1280, '1280'),
                            (1200, '1200'),
                          ], _buff.mtu,
                              (v) => _applyBuff(_buff.copyWith(mtu: v)), desc: '包大小上限，小 MTU 抗分片更稳但吞吐略降；同时作用 OpenVPN/mKCP/Xray MSS。'),
                          _buffChips<String>('保活', const <(String, String)>[
                            ('off', '关/长'), ('normal', '正常'),
                            ('aggressive', '激进'),
                          ], _buff.keepalive,
                              (v) => _applyBuff(_buff.copyWith(keepalive: v)), desc: '心跳频率，激进早发现断线但更耗电/流量；与省电冲突。'),
                          _buffChips<String>('重连/转移', const <(String, String)>[
                            ('off', '关'), ('normal', '正常'),
                            ('aggressive', '激进'),
                          ], _buff.reconnect,
                              (v) => _applyBuff(_buff.copyWith(reconnect: v)), desc: '断线重连与故障转移检测速度，激进恢复快但更耗电。'),
                          _buffSwitch('双栈竞速 Happy Eyeballs', 'IPv4/IPv6 双栈竞速先到先用；与阻断 IPv6 同开时只竞速 v4',
                              _buff.happyEyeballs,
                              (v) => _applyBuff(_buff.copyWith(happyEyeballs: v))),
                          _buffSwitch('双 DNS 并行/备用', '两家 DoH 并行/备用防单点挂；多一点查询流量，与省电冲突',
                              _buff.dnsRace,
                              (v) => _applyBuff(_buff.copyWith(dnsRace: v))),
                          _buffSwitch('Mux 多路复用', '多流共用一连接省握手；不能和 Vision flow、XHTTP 一起开（自动跳过），单连接断则全断',
                              _buff.mux,
                              (v) => _applyBuff(_buff.copyWith(mux: v))),
                          if (_buff.mux)
                            _buffChips<String>('Mux 协议', const <(String, String)>[
                              ('h2mux', 'h2mux'), ('smux', 'smux'),
                              ('yamux', 'yamux'),
                            ], _buff.muxProtocol,
                                (v) => _applyBuff(_buff.copyWith(muxProtocol: v)), desc: 'sing-box 复用协议，h2mux 兼容性好；Xray 固定自带 Mux 不受此项。'),
                        ],
                      ),
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        title: const Text('抗封锁'),
                        children: <Widget>[
                          _buffChips<String>('TLS 分片', const <(String, String)>[
                            ('off', '关'), ('light', '轻'), ('strong', '强'),
                          ], _buff.tlsFragment,
                              (v) => _applyBuff(_buff.copyWith(tlsFragment: v)), desc: '把 ClientHello 切碎抗 SNI 识别；只有 Xray+TCP 生效，强档更慢，与速度冲突。'),
                          _buffSwitch('噪声/填充', '填充随机长度抗流量特征识别；略增流量，与速度/省电冲突',
                              _buff.noisePadding,
                              (v) => _applyBuff(_buff.copyWith(noisePadding: v))),
                          _buffChips<String>('uTLS 指纹', const <(String, String)>[
                            ('', '跟随节点'), ('chrome', 'Chrome'),
                            ('firefox', 'Firefox'), ('safari', 'Safari'),
                            ('ios', 'iOS'), ('android', 'Android'),
                            ('random', '随机'),
                          ], _buff.utls,
                              (v) => _applyBuff(_buff.copyWith(utls: v)), desc: '伪装浏览器 TLS 指纹抗识别；REALITY 必须有指纹，随机档个别节点可能不兼容。'),
                          _buffSwitch('ECH', '加密 SNI 抗识别；节点没提供 ech 配置时无内容可写，不造假',
                              _buff.ech,
                              (v) => _applyBuff(_buff.copyWith(ech: v))),
                          _buffSwitch('REALITY spiderX', '伪装真实站点爬取行为；只对 REALITY 节点生效',
                              _buff.spiderX,
                              (v) => _applyBuff(_buff.copyWith(spiderX: v))),
                          _buffSwitch('WS EarlyData', 'WS 握手带数据省一 RTT；只对 WebSocket，服务端不支持时容错重试会剥掉',
                              _buff.wsEarlyData,
                              (v) => _applyBuff(_buff.copyWith(wsEarlyData: v))),
                          _buffSwitch('gRPC multiMode', 'gRPC 多流并行；只对 gRPC 且只有 Xray 支持',
                              _buff.grpcMultiMode,
                              (v) => _applyBuff(_buff.copyWith(grpcMultiMode: v))),
                        ],
                      ),
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        title: const Text('UDP 协议'),
                        children: <Widget>[
                          _buffChips<int>('Hy2 Brutal', const <(int, String)>[
                            (0, '跟随节点'), (50, '50M'), (100, '100M'),
                            (200, '200M'), (500, '500M'),
                          ], _buff.hy2BrutalMbps,
                              (v) => _applyBuff(_buff.copyWith(hy2BrutalMbps: v)), desc: '强制带宽抢占式发包，填超过真实带宽会丢包反伤；只对 Hysteria2。'),
                          _buffChips<int>('Hy2 端口跳跃', const <(int, String)>[
                            (0, '不跳'), (10, '10秒'), (30, '30秒'),
                            (60, '60秒'),
                          ], _buff.hy2HopSec,
                              (v) => _applyBuff(_buff.copyWith(hy2HopSec: v)), desc: '在节点公开端口段内轮换端口抗封端口；节点没公开端口段时不猜、不生效。'),
                          _buffChips<String>('TUIC 拥塞', const <(String, String)>[
                            ('node', '跟随节点'), ('bbr', 'BBR'),
                            ('cubic', 'Cubic'), ('new_reno', 'NewReno'),
                          ], _buff.tuicCongestion,
                              (v) => _applyBuff(_buff.copyWith(tuicCongestion: v)), desc: 'TUIC 的 QUIC 拥塞算法，BBR 一般最快；只对 TUIC。'),
                          _buffSwitch('TUIC 0-RTT', 'TUIC 0-RTT 省握手；有重放风险取舍，稳定优先预设会关',
                              _buff.tuicZeroRtt,
                              (v) => _applyBuff(_buff.copyWith(tuicZeroRtt: v))),
                          _buffChips<int>('WG 保活', const <(int, String)>[
                            (0, '关'), (15, '15秒'), (25, '25秒'), (30, '30秒'),
                          ], _buff.wgKeepalive,
                              (v) => _applyBuff(_buff.copyWith(wgKeepalive: v)), desc: 'WireGuard 心跳防 NAT 超时，太短耗电；只对 WireGuard。'),
                          _buffChips<int>('WG MTU', const <(int, String)>[
                            (1408, '1408'), (1380, '1380'), (1280, '1280'),
                          ], _buff.wgMtu,
                              (v) => _applyBuff(_buff.copyWith(wgMtu: v)), desc: 'WireGuard 包大小，1280 最稳、1408 吞吐高；只对 WireGuard。'),
                        ],
                      ),
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        title: const Text('OpenVPN 出口'),
                        children: <Widget>[
                          _buffChips<int>('收发缓冲', const <(int, String)>[
                            (256, '256K'), (512, '512K'), (1024, '1M'),
                            (2048, '2M'),
                          ], _buff.ovpnBufKb,
                              (v) => _applyBuff(_buff.copyWith(ovpnBufKb: v)), desc: 'OpenVPN socket 缓冲，高带宽时延积减少丢包；过大占内存。'),
                          _buffSwitch('replay-window', 'OpenVPN 抗重放攻击窗口；服务端时间漂移大时可能误杀',
                              _buff.ovpnReplay,
                              (v) => _applyBuff(_buff.copyWith(ovpnReplay: v))),
                          _buffSwitch('explicit-exit-notify', 'OpenVPN UDP 断开主动通知，服务端更快释放；只对 UDP',
                              _buff.ovpnExplicitExit,
                              (v) => _applyBuff(_buff.copyWith(ovpnExplicitExit: v))),
                          _buffSwitch('persist-tun/key', 'OpenVPN 重连更快更稳；无冲突',
                              _buff.ovpnPersist,
                              (v) => _applyBuff(_buff.copyWith(ovpnPersist: v))),
                          _buffChips<int>('reneg-sec', const <(int, String)>[
                            (0, '不断'), (3600, '1小时'), (-1, '默认'),
                          ], _buff.ovpnReneg,
                              (v) => _applyBuff(_buff.copyWith(ovpnReneg: v)), desc: 'OpenVPN 密钥重协商周期，不断更稳但安全性取舍；服务端可能强制。'),
                          _buffSwitch('auth-retry', 'OpenVPN 认证失败自动重试不弹窗；密码错时会反复试',
                              _buff.ovpnAuthRetry,
                              (v) => _applyBuff(_buff.copyWith(ovpnAuthRetry: v))),
                          _buffChips<int>('server-poll', const <(int, String)>[
                            (0, '不写'), (10, '10秒'), (30, '30秒'),
                          ], _buff.ovpnServerPoll,
                              (v) => _applyBuff(_buff.copyWith(ovpnServerPoll: v)), desc: 'OpenVPN 等服务端响应超时，短了早重连、长了更容忍抖动。'),
                        ],
                      ),
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        title: const Text('防泄漏 / 保护'),
                        children: <Widget>[
                          _buffSwitch('DNS 防泄漏', 'DNS 经前置加密解析防本地泄漏/污染；关掉解析快一点但可能泄漏',
                              _buff.dnsLeakProtect,
                              (v) => _applyBuff(_buff.copyWith(dnsLeakProtect: v))),
                          _buffSwitch('Kill Switch', '隧道断开时阻断全部流量防直连泄漏；前置挂了会全网断，急用可临时关',
                              _buff.killSwitch,
                              (v) => _applyBuff(_buff.copyWith(killSwitch: v))),
                          _buffChips<String>('IPv6', const <(String, String)>[
                            ('prefer4', '优先 IPv4'), ('allow6', '允许/优先 v6'),
                            ('block6', '阻断 IPv6'),
                          ], _buff.ipv6Mode,
                              (v) => _applyBuff(_buff.copyWith(ipv6Mode: v)), desc: '优先 v4 避 v6 泄漏/慢；阻断最防泄漏但纯 v6 资源打不开；允许则双栈竞速。'),
                          _buffSwitch('流量嗅探 Sniff', '嗅探域名供分流/DNS 决策；关掉略省性能但分流可能不准',
                              _buff.sniff,
                              (v) => _applyBuff(_buff.copyWith(sniff: v))),
                        ],
                      ),
                    ]),
                  ],
                ),
                ContentGroup(
                  title: '核心与 DNS',
                  hint: '双核心：hy2/tuic 强制 sing-box，其余跟随默认或节点指定。'
                      '前置核心内 DNS 走 DoH 并经节点解析，防泄漏。',
                  children: <Widget>[
                    ContentSection(
                      padding: RowInsets.row,
                      children: <Widget>[
                        Text('默认核心', style: theme.textTheme.titleMedium),
                        const SizedBox(height: 8),
                        SegmentedButton<CoreKind>(
                          segments: const <ButtonSegment<CoreKind>>[
                            ButtonSegment<CoreKind>(
                              value: CoreKind.singBox,
                              label: Text('sing-box'),
                            ),
                            ButtonSegment<CoreKind>(
                              value: CoreKind.xray,
                              label: Text('Xray'),
                            ),
                          ],
                          selected: <CoreKind>{_defaultCore},
                          onSelectionChanged: (values) {
                            setState(() {
                              _defaultCore = values.first;
                              _buff = _buff.copyWith(coreChoice: values.first.name, preset: 'custom');
                            });
                            unawaited(_save());
                            unawaited(_restartIfRunning());
                          },
                        ),
                        const SizedBox(height: 16),
                        Text('DNS 预设（前置核心 DoH）',
                            style: theme.textTheme.titleMedium),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: <Widget>[
                            for (final preset in dnsPresets)
                              ChoiceChip(
                                label: Text(preset.name),
                                selected: _dnsPreset.id == preset.id,
                                onSelected: (_) {
                                  setState(() => _dnsPreset = preset);
                                  unawaited(_save());
                                  unawaited(_restartIfRunning());
                                },
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _dnsPreset.id == 'custom'
                              ? '自定义：当前回退 Cloudflare DoH；'
                                    '自填地址请到高级设置 DNS 区。'
                              : '${_dnsPreset.name}：明文 ${_dnsPreset.plainV4} / '
                                    '${_dnsPreset.plainV6} · DoH ${_dnsPreset.dohUrl} · '
                                    'DoT ${_dnsPreset.dotHost}。${_dnsPreset.note}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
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

  /// 节点传输编辑器：紧凑底部表，传输选择器+关键参数，保存前校验组合。
  Future<void> _editNode(FrontNode node) async {
    var transport = node.transport;
    var tls = node.tls;
    final mode = TextEditingController(text: node.extra['mode'] ?? '');
    final host = TextEditingController(text: node.host);
    final path = TextEditingController(text: node.path);
    final sni = TextEditingController(text: node.sni);
    final flow = TextEditingController(text: node.flow);
    final extraParam = TextEditingController(
      text: node.extra['seed'] ?? node.extra['x-padding-bytes'] ??
          node.extra['server_ports'] ?? '',
    );
    final editable = node.protocol == FrontProtocol.vmess ||
        node.protocol == FrontProtocol.vless ||
        node.protocol == FrontProtocol.trojan;
    final saved = await showModalBottomSheet<FrontNode>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheet) => Padding(
          padding: EdgeInsets.fromLTRB(20, 16, 20,
              16 + MediaQuery.of(sheetContext).viewInsets.bottom),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('编辑传输 · ${node.displayName}',
                    style: Theme.of(sheetContext).textTheme.titleMedium),
                const SizedBox(height: 4),
                Text('${node.protocol.label} · ${node.transportLabel} · '
                    '${node.securityLabel} · ${node.udpCapability}',
                    style: Theme.of(sheetContext).textTheme.bodySmall),
                const SizedBox(height: 12),
                if (!editable)
                  Text('${node.protocol.label} 是原生传输协议，无 TCP/WS/gRPC 等传输层可切换；'
                      '端口跳跃/拥塞等参数在下方改。')
                else
                  Wrap(spacing: 6, runSpacing: 6, children: <Widget>[
                    for (final t in allTransports)
                      ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        label: Text(switch (t) {
                          'ws' => 'WebSocket',
                          'grpc' => 'gRPC',
                          'httpupgrade' => 'HTTPUpgrade',
                          'xhttp' => 'XHTTP',
                          'h2' => 'HTTP/2',
                          'kcp' => 'mKCP',
                          'quic' => 'QUIC/H3',
                          _ => 'TCP',
                        }),
                        selected: transport == t,
                        onSelected: (_) => setSheet(() => transport = t),
                      ),
                  ]),
                const SizedBox(height: 12),
                if (transport == 'xhttp')
                  Wrap(spacing: 6, children: <Widget>[
                    for (final m in const <String>[
                      'auto', 'packet-up', 'stream-up', 'stream-one'])
                      ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        label: Text(m),
                        selected: (mode.text.isEmpty ? 'auto' : mode.text) == m,
                        onSelected: (_) => setSheet(() => mode.text = m),
                      ),
                  ]),
                if (transport == 'grpc')
                  Wrap(spacing: 6, children: <Widget>[
                    for (final m in const <String>['gun', 'multi'])
                      ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        label: Text(m == 'multi' ? 'multiMode' : 'gun'),
                        selected: (mode.text.isEmpty ? 'gun' : mode.text) == m,
                        onSelected: (_) => setSheet(() => mode.text = m),
                      ),
                  ]),
                TextField(controller: host,
                    decoration: const InputDecoration(
                        labelText: 'Host（WS/XHTTP/H2 伪装域名）', isDense: true)),
                TextField(controller: path,
                    decoration: const InputDecoration(
                        labelText: 'Path / gRPC serviceName', isDense: true)),
                TextField(controller: sni,
                    decoration: const InputDecoration(
                        labelText: 'SNI', isDense: true)),
                if (node.protocol == FrontProtocol.vless)
                  TextField(controller: flow,
                      decoration: const InputDecoration(
                          labelText: 'flow（xtls-rprx-vision，仅 TCP）',
                          isDense: true)),
                TextField(controller: extraParam,
                    decoration: InputDecoration(
                        labelText: node.protocol == FrontProtocol.hysteria2
                            ? '端口跳跃 server_ports（如 20000-30000）'
                            : '附加参数（mKCP seed / XHTTP xPaddingBytes）',
                        isDense: true)),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('TLS'),
                  value: tls,
                  onChanged: node.isReality
                      ? null
                      : (v) => setSheet(() => tls = v),
                ),
                const SizedBox(height: 8),
                Row(mainAxisAlignment: MainAxisAlignment.end, children: <Widget>[
                  TextButton(
                    onPressed: () => Navigator.pop(sheetContext),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () {
                      final extra = <String, String>{...node.extra};
                      if (mode.text.trim().isNotEmpty) {
                        extra['mode'] = mode.text.trim();
                      }
                      if (extraParam.text.trim().isNotEmpty) {
                        if (node.protocol == FrontProtocol.hysteria2) {
                          extra['server_ports'] = extraParam.text.trim();
                          extra.putIfAbsent('hop_interval', () => '30s');
                        } else if (transport == 'kcp') {
                          extra['seed'] = extraParam.text.trim();
                        } else if (transport == 'xhttp') {
                          extra['x-padding-bytes'] = extraParam.text.trim();
                        }
                      }
                      final edited = node.copyWith(
                        network: editable ? transport : node.network,
                        tls: tls,
                        host: host.text.trim(),
                        path: path.text.trim(),
                        sni: sni.text.trim(),
                        flow: flow.text.trim(),
                        extra: extra,
                      );
                      final invalid =
                          validateTransport(edited, routeCore(edited, _defaultCore));
                      if (invalid != null) {
                        ScaffoldMessenger.of(sheetContext).showSnackBar(
                          SnackBar(content: Text('无效组合：$invalid')),
                        );
                        return;
                      }
                      Navigator.pop(sheetContext, edited);
                    },
                    child: const Text('保存'),
                  ),
                ]),
              ],
            ),
          ),
        ),
      ),
    );
    for (final c in <TextEditingController>[mode, host, path, sni, flow, extraParam]) {
      c.dispose();
    }
    if (saved == null || !mounted) return;
    setState(() {
      _nodes = <FrontNode>[
        for (final n in _nodes) if (n.id == saved.id) saved else n,
      ];
      _notice = '已更新传输：${saved.displayName} → ${saved.transportLabel} · '
          '${saved.securityLabel} · ${saved.udpCapability} · '
          '${routeCore(saved, _defaultCore).label}';
    });
    await _save(nodesChanged: true);
    if (saved.id == _selectedId) await _restartIfRunning();
  }

  Widget _nodeTile(
    BuildContext context,
    FrontNode node, {
    required bool isSelected,
  }) {
    final theme = Theme.of(context);
    final kind = routeCore(node, _defaultCore);
    final latency = _latency[node.id];
    return ContentSection(
      padding: RowInsets.tile,
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(
          isSelected ? LucideIcons.circleCheck : LucideIcons.circle,
          color: isSelected
              ? theme.colorScheme.primary
              : theme.colorScheme.onSurfaceVariant,
        ),
        title: Text(
          node.displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const SizedBox(height: 4),
            Wrap(spacing: 4, runSpacing: 4, children: <Widget>[
              _CoreBadge(label: node.protocol.label, forced: false),
              _CoreBadge(label: node.transportLabel, forced: node.xrayOnlyTransport),
              _CoreBadge(label: node.securityLabel, forced: false),
              _CoreBadge(label: node.udpCapability, forced: false),
            ]),
            const SizedBox(height: 3),
            Text(
              '${node.server}:${node.port}'
              '${latency == null ? '' : ' · $latency'}'
              '${(_history[node.id]?.isNotEmpty ?? false) ? ' · 历史 ${_history[node.id]!.last}ms/均${_history[node.id]!.reduce((a, b) => a + b) ~/ _history[node.id]!.length}ms' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            IconButton(
              tooltip: _favorites.contains(node.id) ? '取消收藏' : '收藏/置顶',
              icon: Icon(_favorites.contains(node.id) ? LucideIcons.star : LucideIcons.starOff, size: 18),
              onPressed: () {
                setState(() {
                  if (!_favorites.remove(node.id)) _favorites.add(node.id);
                });
                unawaited(_save());
              },
            ),
            _CoreBadge(
              label: kind.label,
              forced: node.protocol.singBoxOnly || node.xrayOnlyTransport,
            ),
            IconButton(
              tooltip: node.protocol.isUdpNative
                  ? 'UDP 协议，不支持 TCP 测速'
                  : 'TCP 连接测速',
              icon: const Icon(LucideIcons.timer, size: 18),
              onPressed: _testing.contains(node.id)
                  ? null
                  : () => unawaited(_testNode(node)),
            ),
            PopupMenuButton<String>(
              tooltip: '编辑传输 / 节点核心',
              icon: const Icon(LucideIcons.ellipsis, size: 18),
              onSelected: (value) {
                if (value == 'edit') {
                  unawaited(_editNode(node));
                  return;
                }
                setState(() {
                  _nodes = <FrontNode>[
                    for (final item in _nodes)
                      if (item.id == node.id)
                        value == 'follow'
                            ? item.copyWith(clearCoreOverride: true)
                            : item.copyWith(
                                coreOverride: CoreKind.fromName(value),
                              )
                      else
                        item,
                  ];
                });
                unawaited(_save(nodesChanged: true));
                if (isSelected) unawaited(_restartIfRunning());
              },
              itemBuilder: (context) => <PopupMenuEntry<String>>[
                const PopupMenuItem<String>(
                  value: 'edit',
                  child: Text('编辑传输方式…'),
                ),
                PopupMenuItem<String>(
                  value: 'follow',
                  child: Text(
                    '跟随默认（${_defaultCore.label}）'
                    '${node.coreOverride == null ? ' ✓' : ''}',
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'singBox',
                  child: Text(
                    'sing-box${node.coreOverride == CoreKind.singBox ? ' ✓' : ''}',
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'xray',
                  enabled: !node.protocol.singBoxOnly,
                  child: Text(
                    node.protocol.singBoxOnly
                        ? 'Xray（不支持此协议）'
                        : 'Xray${node.coreOverride == CoreKind.xray ? ' ✓' : ''}',
                  ),
                ),
              ],
            ),
          ],
        ),
        onLongPress: () => unawaited(_editNode(node)),
        onTap: () {
          setState(() => _selectedId = node.id);
          unawaited(_save());
          unawaited(_restartIfRunning());
        },
      ),
    );
  }
}

/// 黑白核心徽标：只用主题灰阶，不引入彩色。
class _CoreBadge extends StatelessWidget {
  const _CoreBadge({required this.label, required this.forced});

  final String label;
  final bool forced;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Text(
        forced ? '$label·强制' : label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
