import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  static Future<String> start(FrontNode node, CoreKind kind, DnsPreset dns) async {
    await stop(silent: true);
    if (Platform.isAndroid) {
      // 安卓：核心以 jniLibs 可执行文件打包（libsingbox.so / libxray.so），
      // Kotlin 侧从 nativeLibraryDir 拉起，配置写应用私有目录。
      try {
        final outcome = await _androidChannel
            .invokeMapMethod<String, Object?>('start', <String, Object?>{
              'core': kind.name,
              'config': frontCoreConfigJson(node, kind, dns: dns),
            });
        _androidRunning = outcome?['running'] == true;
        message = '${outcome?['message'] ?? '核心未启动：安卓通道无返回'}';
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
      await configFile.writeAsString(frontCoreConfigJson(node, kind, dns: dns));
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
      if (stderrTail.length > 400) {
        stderrTail = stderrTail.substring(stderrTail.length - 400);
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
              '${stderrTail.trim().isEmpty ? '' : '：${stderrTail.trim().split('\n').last}'}';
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
      _loaded = true;
    });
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
        _latency[node.id] = 'UDP 协议，不支持 TCP 测速';
      } else {
        setState(() => _latency[node.id] = 'UDP 协议，不支持 TCP 测速');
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
        _nodes = <FrontNode>[..._nodes]..sort((a, b) => ms(a).compareTo(ms(b)));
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
    final message = await _FrontCoreProcess.start(node, kind, _dnsPreset);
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
    );
    _setNotice(message);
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
                  hint: '点选节点；测速为 TCP 连接计时，UDP 协议（hy2/tuic）不支持 TCP 测速。',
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
                      if (_nodes.length > 50)
                        // 大订阅懒加载：只构建可见行，不一次性建几千个 tile。
                        SizedBox(
                          height: 520,
                          child: ListView.builder(
                            itemCount: _nodes.length,
                            itemBuilder: (context, index) => _nodeTile(
                              context,
                              _nodes[index],
                              isSelected: _nodes[index].id == _selectedId,
                            ),
                          ),
                        )
                      else
                        for (final node in _nodes)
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
                            final out = buildOpenVpnFrontConfig(raw, proxyPort: port);
                            Clipboard.setData(ClipboardData(text: out));
                            _setNotice(openVpnIsTcp(raw)
                              ? '已生成并复制：经 127.0.0.1:$port 前置拨号（含 tcp-nodelay/缓冲/mssfix/重连优化）'
                              : '已生成并复制；UDP 已注入优化参数；经机场需本地 UDP 中继，WARP 链式出口可直接用');
                          },
                          icon: const Icon(LucideIcons.copy, size: 16),
                          label: const Text('生成前置 .ovpn 并复制')),
                      ]),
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
                            setState(() => _defaultCore = values.first);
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
        subtitle: Text(
          '${node.protocol.label} · ${node.server}:${node.port}'
          '${latency == null ? '' : ' · $latency'}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _CoreBadge(
              label: kind.label,
              forced: node.protocol.singBoxOnly || node.network == 'xhttp',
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
              tooltip: '节点核心',
              icon: const Icon(LucideIcons.ellipsis, size: 18),
              onSelected: (value) {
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
