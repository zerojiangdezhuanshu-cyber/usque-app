import 'dart:convert';

// 解析热路径的正则只编译一次（大订阅几千节点逐行解析时避免重复编译）。
final RegExp _whitespace = RegExp(r'\s+');
final RegExp _trailingSlash = RegExp(r'/$');
final RegExp _proxiesKey = RegExp(r'^proxies\s*:', multiLine: true);
final RegExp _lineBreaks = RegExp(r'[\r\n]+');
final RegExp _brackets = RegExp(r'[\[\]]');
final RegExp _leadingIntPattern = RegExp(r'^\s*(\d+)');

/// URI 节点链接里已被结构化字段消费的查询参数，其余进 extra。
const Set<String> _knownUriParams = <String>{
  'security', 'type', 'host', 'path', 'sni', 'peer', 'fp', 'pbk', 'sid',
  'flow', 'alpn', 'allowInsecure', 'insecure', 'allow_insecure', 'obfs',
  'obfs-password', 'encryption', 'serviceName', 'headerType', 'auth',
  'auth_str', 'upmbps', 'downmbps', 'up', 'down', 'version', 'method',
  'password', 'inner-password', 'publickey', 'public-key', 'address',
  'presharedkey', 'reserved', 'mtu', 'keepalive', 'allowedips',
  'allowed-ips', 'quic', 'fingerprint',
};

/// 前置代理（机场订阅）模型与解析。
///
/// 拓扑：本地 → 机场节点（前置核心 sing-box / Xray）→ WARP → 出口。
/// 前置核心在本机开一个 SOCKS 入口（默认 127.0.0.1:2080），WARP 引擎把
/// 出站流量先交给这个入口，再由机场节点转发出去。
///
/// 本文件是纯 Dart（只依赖 dart:convert），不引入任何新依赖；
/// 解析规格：ss（含 2022 方法与 shadow-tls 插件）/
/// vmess / vless / trojan / hysteria2(hy2) / hysteria(v1) / tuic /
/// anytls / shadowtls / wireguard / naive / ssh / socks5 / http
/// 分享链接，订阅体支持 base64、逐行链接、Clash YAML 子集。

/// 前置核心种类。两个核心都集成，按协议路由：
/// hy2 / tuic / hysteria / anytls / shadowtls / naive / ssh 只有
/// sing-box 支持，强制走 sing-box；XHTTP 传输只有 Xray 支持；
/// 其余协议（含 wireguard）跟随用户默认核心或节点级指定。
enum CoreKind {
  singBox('sing-box'),
  xray('Xray');

  const CoreKind(this.label);

  final String label;

  static CoreKind? fromName(String? name) => switch (name) {
    'singBox' || 'sing-box' || 'singbox' => CoreKind.singBox,
    'xray' => CoreKind.xray,
    _ => null,
  };
}

/// 前置节点协议。
enum FrontProtocol {
  shadowsocks('ss', 'Shadowsocks'),
  vmess('vmess', 'VMess'),
  vless('vless', 'VLESS'),
  trojan('trojan', 'Trojan'),
  hysteria2('hysteria2', 'Hysteria2'),
  tuic('tuic', 'TUIC'),
  anytls('anytls', 'AnyTLS'),
  shadowtls('shadowtls', 'ShadowTLS'),
  wireguard('wireguard', 'WireGuard'),
  hysteria('hysteria', 'Hysteria'),
  naive('naive', 'NaïveProxy'),
  ssh('ssh', 'SSH'),
  socks5('socks5', 'SOCKS5'),
  http('http', 'HTTP');

  const FrontProtocol(this.scheme, this.label);

  /// 分享链接的 scheme（hy2 是 hysteria2 的别名，解析时归一）。
  final String scheme;
  final String label;

  /// UDP 原生协议：TCP 连接测速对它们没有意义，UI 必须如实标注。
  bool get isUdpNative =>
      this == FrontProtocol.hysteria2 ||
      this == FrontProtocol.tuic ||
      this == FrontProtocol.hysteria ||
      this == FrontProtocol.wireguard;

  /// 只有 sing-box 能承载的协议（Xray 无对应 outbound）。
  /// wireguard 两个核心都支持，不在此列。
  bool get singBoxOnly => switch (this) {
    FrontProtocol.hysteria2 ||
    FrontProtocol.tuic ||
    FrontProtocol.hysteria ||
    FrontProtocol.anytls ||
    FrontProtocol.shadowtls ||
    FrontProtocol.naive ||
    FrontProtocol.ssh => true,
    _ => false,
  };

  static FrontProtocol? fromScheme(String scheme) => switch (scheme
      .toLowerCase()) {
    'ss' => FrontProtocol.shadowsocks,
    'vmess' => FrontProtocol.vmess,
    'vless' => FrontProtocol.vless,
    'trojan' => FrontProtocol.trojan,
    'hysteria2' || 'hy2' => FrontProtocol.hysteria2,
    // hysteria:// 是 v1 官方 scheme；v2 用 hysteria2:// / hy2://。
    'hysteria' || 'hy' => FrontProtocol.hysteria,
    'tuic' => FrontProtocol.tuic,
    'anytls' => FrontProtocol.anytls,
    'shadowtls' || 'shadow-tls' => FrontProtocol.shadowtls,
    'wireguard' || 'wg' => FrontProtocol.wireguard,
    'naive' || 'naive+https' || 'naive+quic' => FrontProtocol.naive,
    'ssh' => FrontProtocol.ssh,
    'socks5' || 'socks' => FrontProtocol.socks5,
    'http' || 'https' => FrontProtocol.http,
    _ => null,
  };
}

/// 一个机场节点。字段尽量与分享链接 / Clash 条目一一对应，
/// 未识别的查询参数保留在 [extra] 里，生成配置时按需取用。
class FrontNode {
  const FrontNode({
    required this.id,
    required this.name,
    required this.protocol,
    required this.server,
    required this.port,
    this.credential = '',
    this.username = '',
    this.method = '',
    this.alterId = 0,
    this.flow = '',
    this.network = 'tcp',
    this.tls = false,
    this.sni = '',
    this.host = '',
    this.path = '',
    this.alpn = const <String>[],
    this.fingerprint = '',
    this.publicKey = '',
    this.shortId = '',
    this.insecure = false,
    this.obfs = '',
    this.obfsPassword = '',
    this.coreOverride,
    this.extra = const <String, String>{},
    this.rawLink = '',
  });

  /// 稳定 id：由协议/服务器/端口/凭据哈希生成，订阅刷新后可对齐选中项。
  final String id;
  final String name;
  final FrontProtocol protocol;
  final String server;
  final int port;

  /// 密码（ss/trojan/hy2/socks/http）或 UUID（vmess/vless/tuic）。
  final String credential;

  /// tuic 的密码、socks/http 的用户名等第二凭据分开存：
  /// tuic 链接是 uuid:password，[credential] 存 uuid、[username] 存密码；
  /// socks/http 链接是 user:pass，[username] 存 user、[credential] 存 pass。
  final String username;

  /// ss 加密方式 / vmess security。
  final String method;
  final int alterId;

  /// vless flow（如 xtls-rprx-vision）。
  final String flow;

  /// 传输层：tcp / ws / grpc / httpupgrade / h2。
  final String network;
  final bool tls;
  final String sni;

  /// ws Host 头 / 伪装域名。
  final String host;

  /// ws path / grpc serviceName。
  final String path;
  final List<String> alpn;

  /// TLS 指纹（fp，如 chrome）。
  final String fingerprint;

  /// REALITY public key（pbk）与 short id（sid）；非空即 REALITY。
  final String publicKey;
  final String shortId;

  /// 跳过证书校验（allowInsecure / insecure / skip-cert-verify）。
  final bool insecure;

  /// hy2 obfs 类型（如 salamander）与密码。
  final String obfs;
  final String obfsPassword;

  /// 节点级核心指定；null 表示跟随默认核心。
  final CoreKind? coreOverride;

  /// 其余查询参数（congestion_control、udp_relay_mode、plugin 等）。
  final Map<String, String> extra;

  /// 原始分享链接（Clash 导入时为空）。含凭据，只存本地。
  final String rawLink;

  bool get isReality => publicKey.isNotEmpty;

  /// 规范化传输名（别名归一，UI 徽标/筛选/配置生成共用）。
  String get transport => normalizeTransport(network, protocol);
  String get transportLabel => transportLabelOf(this);
  String get securityLabel => isReality
      ? 'REALITY${flow.isNotEmpty ? ' + Vision' : ''}'
      : (tls ? 'TLS' : '无 TLS');
  /// UDP 能力：原生UDP / UDP over TCP / 无UDP（如实标注，不夸大）。
  String get udpCapability {
    if (protocol.isUdpNative) return '原生UDP';
    if (protocol == FrontProtocol.naive) {
      return extra['quic'] == 'true' ? '原生UDP' : 'UDP over TCP';
    }
    if (protocol == FrontProtocol.anytls) return 'UDP over TCP';
    if (protocol == FrontProtocol.ssh || protocol == FrontProtocol.http) {
      return '无UDP';
    }
    if (extra['udp'] == 'false') return '无UDP';
    // vmess/vless/trojan/ss/socks5/shadowtls 均可经核心封装 UDP；
    // ws/grpc/httpupgrade/xhttp/h2/kcp/quic 传输上为 UDP over TCP/QUIC 流。
    return transport == 'tcp' ? '原生UDP' : 'UDP over TCP';
  }
  bool get xrayOnlyTransport =>
      transport == 'xhttp' || transport == 'kcp' || transport == 'quic';

  String get displayName => name.isNotEmpty ? name : '$server:$port';

  FrontNode copyWith({
    String? name, String? server, int? port, String? credential,
    String? username, String? method, String? flow, String? network,
    bool? tls, String? sni, String? host, String? path,
    List<String>? alpn, String? fingerprint, String? publicKey,
    String? shortId, bool? insecure, String? obfs, String? obfsPassword,
    Map<String, String>? extra,
    CoreKind? coreOverride, bool clearCoreOverride = false,
  }) {
    return FrontNode(
      id: id,
      name: name ?? this.name,
      protocol: protocol,
      server: server ?? this.server,
      port: port ?? this.port,
      credential: credential ?? this.credential,
      username: username ?? this.username,
      method: method ?? this.method,
      alterId: alterId,
      flow: flow ?? this.flow,
      network: network ?? this.network,
      tls: tls ?? this.tls,
      sni: sni ?? this.sni,
      host: host ?? this.host,
      path: path ?? this.path,
      alpn: alpn ?? this.alpn,
      fingerprint: fingerprint ?? this.fingerprint,
      publicKey: publicKey ?? this.publicKey,
      shortId: shortId ?? this.shortId,
      insecure: insecure ?? this.insecure,
      obfs: obfs ?? this.obfs,
      obfsPassword: obfsPassword ?? this.obfsPassword,
      coreOverride: clearCoreOverride
          ? null
          : (coreOverride ?? this.coreOverride),
      extra: extra ?? this.extra,
      rawLink: rawLink,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'protocol': protocol.scheme,
    'server': server,
    'port': port,
    'credential': credential,
    'username': username,
    'method': method,
    'alterId': alterId,
    'flow': flow,
    'network': network,
    'tls': tls,
    'sni': sni,
    'host': host,
    'path': path,
    'alpn': alpn,
    'fingerprint': fingerprint,
    'publicKey': publicKey,
    'shortId': shortId,
    'insecure': insecure,
    'obfs': obfs,
    'obfsPassword': obfsPassword,
    'coreOverride': coreOverride?.name,
    'extra': extra,
    'rawLink': rawLink,
  };

  static FrontNode? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final protocol = FrontProtocol.fromScheme('${raw['protocol'] ?? ''}');
    final server = '${raw['server'] ?? ''}';
    final port = (raw['port'] as num?)?.toInt() ?? 0;
    if (protocol == null || server.isEmpty || port <= 0) return null;
    String str(String key) => '${raw[key] ?? ''}';
    final extraRaw = raw['extra'];
    return FrontNode(
      id: str('id').isNotEmpty
          ? str('id')
          : frontNodeId(protocol, server, port, str('credential')),
      name: str('name'),
      protocol: protocol,
      server: server,
      port: port,
      credential: str('credential'),
      username: str('username'),
      method: str('method'),
      alterId: (raw['alterId'] as num?)?.toInt() ?? 0,
      flow: str('flow'),
      network: str('network').isEmpty ? 'tcp' : str('network'),
      tls: raw['tls'] == true,
      sni: str('sni'),
      host: str('host'),
      path: str('path'),
      alpn: <String>[
        if (raw['alpn'] is List)
          for (final item in raw['alpn'] as List) '$item',
      ],
      fingerprint: str('fingerprint'),
      publicKey: str('publicKey'),
      shortId: str('shortId'),
      insecure: raw['insecure'] == true,
      obfs: str('obfs'),
      obfsPassword: str('obfsPassword'),
      coreOverride: CoreKind.fromName(raw['coreOverride'] as String?),
      extra: <String, String>{
        if (extraRaw is Map)
          for (final entry in extraRaw.entries)
            '${entry.key}': '${entry.value}',
      },
      rawLink: str('rawLink'),
    );
  }
}

/// FNV-1a 哈希做稳定 id，不引入 crypto 依赖。
String frontNodeId(
  FrontProtocol protocol,
  String server,
  int port,
  String credential,
) {
  var hash = 0x811c9dc5;
  final seed = '${protocol.scheme}|$server|$port|$credential';
  for (final unit in seed.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

/// 传输别名归一：splithttp→xhttp、websocket→ws、mkcp→kcp、h2/http 同义等。
String normalizeTransport(String raw, [FrontProtocol? protocol]) {
  final n = raw.trim().toLowerCase();
  return switch (n) {
    '' || 'tcp' || 'raw' => 'tcp',
    'ws' || 'websocket' => 'ws',
    'grpc' || 'gun' => 'grpc',
    'httpupgrade' || 'http-upgrade' => 'httpupgrade',
    'xhttp' || 'splithttp' || 'split-http' => 'xhttp',
    'h2' || 'http' => 'h2',
    'kcp' || 'mkcp' => 'kcp',
    'quic' => 'quic',
    _ => n,
  };
}

/// UI 可见的传输标签（含模式/安全层关键参数）。
String transportLabelOf(FrontNode node) {
  final mode = node.extra['mode'] ?? '';
  return switch (node.transport) {
    'tcp' => node.isReality
        ? 'TCP+REALITY${node.flow.isNotEmpty ? '/Vision' : ''}'
        : (node.tls ? 'TCP+TLS' : 'TCP'),
    'ws' => 'WebSocket${(node.extra['ed'] ?? node.extra['max_early_data'] ?? '').isNotEmpty ? '+EarlyData' : ''}',
    'grpc' => 'gRPC${mode == 'multi' ? ' multiMode' : ''}',
    'httpupgrade' => 'HTTPUpgrade',
    'xhttp' => 'XHTTP${mode.isNotEmpty ? ' $mode' : ''}',
    'h2' => 'HTTP/2',
    'kcp' => 'mKCP',
    'quic' => 'QUIC/H3',
    _ => node.transport.toUpperCase(),
  };
}

/// 节点可编辑的全部传输（协议相关在 UI 层过滤）。
const List<String> allTransports = <String>[
  'tcp', 'ws', 'grpc', 'httpupgrade', 'xhttp', 'h2', 'kcp', 'quic',
];

/// 无效组合如实报错（返回 null 表示可用）。
String? validateTransport(FrontNode node, CoreKind core) {
  if (node.protocol.singBoxOnly && core == CoreKind.xray) {
    return '${node.protocol.label} 只有 sing-box 支持';
  }
  if (node.xrayOnlyTransport && core == CoreKind.singBox) {
    return '${node.transportLabel} 传输只有 Xray 支持（sing-box 无此传输）';
  }
  if (node.flow.isNotEmpty && node.protocol != FrontProtocol.vless) {
    return 'Vision flow 只适用于 VLESS';
  }
  if (node.flow.isNotEmpty && node.transport != 'tcp') {
    return 'xtls-rprx-vision 只能配 TCP 传输，当前是 ${node.transportLabel}';
  }
  if (node.isReality && node.protocol != FrontProtocol.vless &&
      node.protocol != FrontProtocol.trojan) {
    return 'REALITY 只适用于 VLESS/Trojan';
  }
  if (node.isReality && node.transport == 'ws') {
    return 'REALITY 不能配 WebSocket 传输';
  }
  if (node.transport == 'xhttp') {
    const modes = <String>{'', 'auto', 'packet-up', 'stream-up', 'stream-one'};
    if (!modes.contains(node.extra['mode'] ?? '')) {
      return 'XHTTP mode 无效：${node.extra['mode']}（应为 packet-up/stream-up/stream-one/auto）';
    }
  }
  if (!allTransports.contains(node.transport) &&
      (node.protocol == FrontProtocol.vmess ||
          node.protocol == FrontProtocol.vless ||
          node.protocol == FrontProtocol.trojan)) {
    return '未知传输 ${node.network}，核心无法生成配置';
  }
  return null;
}

/// 该协议能否由 [core] 承载。Xray 不支持 hy2 / tuic / hysteria /
/// anytls / shadowtls / naive / ssh；wireguard 双核心都支持。
bool coreSupports(CoreKind core, FrontProtocol protocol) =>
    core == CoreKind.singBox || !protocol.singBoxOnly;

/// 决定节点实际用哪个核心：
/// sing-box 专属协议强制 sing-box；XHTTP 传输只有 Xray 支持
/// （sing-box 主线无 xhttp transport），强制 Xray；
/// 节点级指定优先（但不支持时回退到能承载的核心）；
/// 否则跟随默认核心。
CoreKind routeCore(FrontNode node, CoreKind defaultCore) {
  if (node.protocol.singBoxOnly) return CoreKind.singBox;
  if (node.xrayOnlyTransport) return CoreKind.xray;
  final wanted = node.coreOverride ?? defaultCore;
  return coreSupports(wanted, node.protocol) ? wanted : CoreKind.singBox;
}

// ---------------------------------------------------------------------------
// 分享链接解析
// ---------------------------------------------------------------------------

String? _b64DecodeLoose(String input) {
  var text = input.trim().replaceAll(_whitespace, '');
  if (text.isEmpty) return null;
  text = text.replaceAll('-', '+').replaceAll('_', '/');
  final remainder = text.length % 4;
  if (remainder != 0) text += '=' * (4 - remainder);
  try {
    return utf8.decode(base64.decode(text));
  } on Object {
    return null;
  }
}

String _decodeComponent(String value) {
  try {
    return Uri.decodeComponent(value);
  } on Object {
    return value;
  }
}

bool _truthy(String? value) =>
    value == '1' || value?.toLowerCase() == 'true';

List<String> _splitAlpn(String? value) => <String>[
  if (value != null)
    for (final part in value.split(','))
      if (part.trim().isNotEmpty) part.trim(),
];

/// 解析一条分享链接；不认识或字段缺失返回 null（不猜测、不造假）。
FrontNode? parseFrontLink(String link) {
  final text = link.trim();
  final schemeEnd = text.indexOf('://');
  if (schemeEnd <= 0) return null;
  final scheme = text.substring(0, schemeEnd).toLowerCase();
  final protocol = FrontProtocol.fromScheme(scheme);
  if (protocol == null) return null;
  return switch (protocol) {
    FrontProtocol.shadowsocks => _parseShadowsocks(text),
    FrontProtocol.vmess => _parseVmess(text),
    FrontProtocol.vless ||
    FrontProtocol.trojan ||
    FrontProtocol.hysteria2 ||
    FrontProtocol.hysteria ||
    FrontProtocol.tuic ||
    FrontProtocol.anytls ||
    FrontProtocol.shadowtls ||
    FrontProtocol.wireguard ||
    FrontProtocol.naive ||
    FrontProtocol.ssh ||
    FrontProtocol.socks5 ||
    FrontProtocol.http => _parseUriNode(text, scheme, protocol),
  };
}

FrontNode? _parseShadowsocks(String text) {
  // 形式一（SIP002）：ss://base64(method:password)@host:port/?plugin=..#name
  // 形式二（明文）：  ss://method:password@host:port#name
  // 形式三（旧版）：  ss://base64(method:password@host:port)#name
  final hashIndex = text.indexOf('#');
  final name = hashIndex >= 0
      ? _decodeComponent(text.substring(hashIndex + 1))
      : '';
  final body = hashIndex >= 0 ? text.substring(5, hashIndex) : text.substring(5);
  final queryIndex = body.indexOf('?');
  final main = queryIndex >= 0 ? body.substring(0, queryIndex) : body;
  final query = queryIndex >= 0
      ? Uri.splitQueryString(body.substring(queryIndex + 1))
      : const <String, String>{};

  String method = '';
  String password = '';
  String hostPort = '';
  final at = main.lastIndexOf('@');
  if (at >= 0) {
    hostPort = main.substring(at + 1).replaceAll(_trailingSlash, '');
    final userInfo = main.substring(0, at);
    final decoded = userInfo.contains(':')
        ? _decodeComponent(userInfo)
        : (_b64DecodeLoose(userInfo) ?? '');
    final colon = decoded.indexOf(':');
    if (colon < 0) return null;
    method = decoded.substring(0, colon);
    password = decoded.substring(colon + 1);
  } else {
    final decoded = _b64DecodeLoose(main.replaceAll(_trailingSlash, ''));
    if (decoded == null) return null;
    final innerAt = decoded.lastIndexOf('@');
    if (innerAt < 0) return null;
    hostPort = decoded.substring(innerAt + 1);
    final cred = decoded.substring(0, innerAt);
    final colon = cred.indexOf(':');
    if (colon < 0) return null;
    method = cred.substring(0, colon);
    password = cred.substring(colon + 1);
  }
  final (server, port) = _splitHostPort(hostPort, 8388);
  if (server.isEmpty || method.isEmpty) return null;
  // SIP003 plugin=shadow-tls;host=<伪装域名>;password=<st密码>;version=3
  // 是社区通行的 ShadowTLS 写法：转成 shadowtls 协议节点（内层 SS）。
  final plugin = query['plugin'] ?? '';
  if (plugin.startsWith('shadow-tls')) {
    final opts = _parsePluginOpts(plugin);
    final stPassword = opts['password'] ?? '';
    return FrontNode(
      id: frontNodeId(FrontProtocol.shadowtls, server, port, password),
      name: name,
      protocol: FrontProtocol.shadowtls,
      server: server,
      port: port,
      credential: password,
      method: method,
      tls: true,
      sni: opts['host'] ?? '',
      extra: <String, String>{
        'shadowtls_password': stPassword,
        'shadowtls_version': opts['version'] ?? '3',
      },
      rawLink: text,
    );
  }
  return FrontNode(
    id: frontNodeId(FrontProtocol.shadowsocks, server, port, password),
    name: name,
    protocol: FrontProtocol.shadowsocks,
    server: server,
    port: port,
    credential: password,
    method: method,
    extra: query,
    rawLink: text,
  );
}

/// 解析 SIP003 plugin 串：`shadow-tls;host=x;password=y;version=3`。
Map<String, String> _parsePluginOpts(String plugin) {
  final opts = <String, String>{};
  for (final part in plugin.split(';').skip(1)) {
    final eq = part.indexOf('=');
    if (eq > 0) {
      opts[part.substring(0, eq).trim()] = _decodeComponent(
        part.substring(eq + 1).trim(),
      );
    }
  }
  return opts;
}

(String, int) _splitHostPort(String hostPort, int defaultPort) {
  var host = hostPort.trim();
  var port = defaultPort;
  if (host.startsWith('[')) {
    final close = host.indexOf(']');
    if (close < 0) return ('', defaultPort);
    final rest = host.substring(close + 1);
    host = host.substring(1, close);
    if (rest.startsWith(':')) {
      port = int.tryParse(rest.substring(1)) ?? defaultPort;
    }
  } else {
    final colon = host.lastIndexOf(':');
    if (colon > 0) {
      final parsed = int.tryParse(host.substring(colon + 1));
      if (parsed != null) {
        port = parsed;
        host = host.substring(0, colon);
      }
    }
  }
  return (_decodeComponent(host), port);
}

FrontNode? _parseVmess(String text) {
  // URI 形式：vmess://uuid@host:port?type=ws&security=tls&...（与 vless 同构）
  if (text.substring('vmess://'.length).contains('@')) {
    return _parseUriNode(text, 'vmess', FrontProtocol.vmess);
  }
  // vmess://base64(JSON)：{ps,add,port,id,aid,scy,net,host,path,tls,sni,alpn,fp}
  final payload = text.substring('vmess://'.length).split('#').first;
  final decoded = _b64DecodeLoose(payload);
  if (decoded == null) return null;
  Object? json;
  try {
    json = jsonDecode(decoded);
  } on Object {
    return null;
  }
  if (json is! Map) return null;
  final map = json;
  String str(String key) => '${map[key] ?? ''}'.trim();
  final server = str('add');
  final port = int.tryParse(str('port')) ?? 443;
  final uuid = str('id');
  if (server.isEmpty || uuid.isEmpty) return null;
  final tls = str('tls').toLowerCase() == 'tls';
  return FrontNode(
    id: frontNodeId(FrontProtocol.vmess, server, port, uuid),
    name: str('ps'),
    protocol: FrontProtocol.vmess,
    server: server,
    port: port,
    credential: uuid,
    method: str('scy').isEmpty ? 'auto' : str('scy'),
    alterId: int.tryParse(str('aid')) ?? 0,
    network: normalizeTransport(str('net')),
    tls: tls,
    sni: str('sni'),
    host: str('host'),
    path: str('path'),
    alpn: _splitAlpn(str('alpn')),
    fingerprint: str('fp'),
    extra: <String, String>{
      if (str('type').isNotEmpty) 'headerType': str('type'),
    },
    rawLink: text,
  );
}

FrontNode? _parseUriNode(String text, String scheme, FrontProtocol protocol) {
  final Uri uri;
  try {
    uri = Uri.parse(text);
  } on Object {
    return null;
  }
  final server = uri.host;
  if (server.isEmpty) return null;
  final query = uri.queryParameters;
  final security = (query['security'] ?? '').toLowerCase();
  // 本身即 TLS 的协议：trojan / anytls / shadowtls / naive 与 QUIC 类。
  final tls =
      scheme == 'https' ||
      scheme.startsWith('naive+') ||
      security == 'tls' ||
      security == 'reality' ||
      protocol == FrontProtocol.trojan ||
      protocol == FrontProtocol.anytls ||
      protocol == FrontProtocol.shadowtls ||
      protocol == FrontProtocol.naive ||
      protocol == FrontProtocol.hysteria2 ||
      protocol == FrontProtocol.hysteria ||
      protocol == FrontProtocol.tuic;
  // http(s) 无端口无凭据多半是订阅链接本身，不是节点，不误报。
  if (protocol == FrontProtocol.http &&
      !uri.hasPort &&
      uri.userInfo.isEmpty) {
    return null;
  }
  final port = uri.hasPort
      ? uri.port
      : switch (protocol) {
          FrontProtocol.socks5 => 1080,
          FrontProtocol.ssh => 22,
          FrontProtocol.wireguard => 51820,
          _ => tls ? 443 : 80,
        };
  final userInfo = _decodeComponent(uri.userInfo);
  var credential = userInfo;
  var username = '';
  final colon = userInfo.indexOf(':');
  if (colon >= 0) {
    if (protocol == FrontProtocol.tuic) {
      // tuic://uuid:password@host
      credential = userInfo.substring(0, colon);
      username = userInfo.substring(colon + 1);
    } else if (protocol == FrontProtocol.socks5 ||
        protocol == FrontProtocol.http ||
        protocol == FrontProtocol.naive ||
        protocol == FrontProtocol.ssh) {
      // socks5/http/naive/ssh://user:pass@host
      username = userInfo.substring(0, colon);
      credential = userInfo.substring(colon + 1);
    }
    // wireguard 私钥是 base64，可能含冒号之外的字符；整段即私钥，不拆。
  }
  // hysteria v1 官方链接无 userinfo，auth 在 query；也兼容 userinfo 写法。
  if (protocol == FrontProtocol.hysteria && credential.isEmpty) {
    credential = query['auth'] ?? query['auth_str'] ?? '';
  }
  // shadowtls://<st密码>@host?method=<ss方法>&password=<ss密码>
  // credential 存内层 SS 密码，st 密码进 extra（与 ss plugin 写法一致）。
  var method = query['encryption'] ?? '';
  final extra = <String, String>{};
  if (protocol == FrontProtocol.shadowtls) {
    extra['shadowtls_password'] = credential;
    extra['shadowtls_version'] = query['version'] ?? '3';
    credential = query['password'] ?? query['inner-password'] ?? '';
    method = query['method'] ?? 'aes-256-gcm';
  }
  if (protocol == FrontProtocol.wireguard) {
    // wireguard://<私钥>@host:port?publickey=&address=&presharedkey=&reserved=
    final publicKey = query['publickey'] ?? query['public-key'] ?? '';
    final address = query['address'] ?? '';
    if (publicKey.isEmpty || address.isEmpty) return null;
    extra['public_key'] = publicKey;
    extra['address'] = address;
    if ((query['presharedkey'] ?? '').isNotEmpty) {
      extra['pre_shared_key'] = query['presharedkey']!;
    }
    if ((query['reserved'] ?? '').isNotEmpty) {
      extra['reserved'] = query['reserved']!;
    }
    if ((query['mtu'] ?? '').isNotEmpty) extra['mtu'] = query['mtu']!;
    if ((query['keepalive'] ?? '').isNotEmpty) {
      extra['keepalive'] = query['keepalive']!;
    }
    if ((query['allowedips'] ?? query['allowed-ips'] ?? '').isNotEmpty) {
      extra['allowed_ips'] = query['allowedips'] ?? query['allowed-ips']!;
    }
  }
  if (protocol == FrontProtocol.hysteria) {
    extra['up_mbps'] = query['upmbps'] ?? query['up'] ?? '100';
    extra['down_mbps'] = query['downmbps'] ?? query['down'] ?? '100';
  }
  if (protocol == FrontProtocol.naive &&
      (scheme == 'naive+quic' || _truthy(query['quic']))) {
    extra['quic'] = 'true';
  }
  // hy2 端口跳跃：mport / ports / server_ports + hop-interval。
  final hopPorts = query['mport'] ?? query['ports'] ?? query['server_ports'] ?? '';
  if (hopPorts.isNotEmpty) extra['server_ports'] = hopPorts;
  final hopInterval = query['hop-interval'] ?? query['hop_interval'] ?? '';
  if (hopInterval.isNotEmpty) extra['hop_interval'] = hopInterval;
  if ((query['up'] ?? '').isNotEmpty && protocol == FrontProtocol.hysteria2) {
    extra['up_mbps'] = query['up']!;
  }
  if ((query['down'] ?? '').isNotEmpty && protocol == FrontProtocol.hysteria2) {
    extra['down_mbps'] = query['down']!;
  }
  if (credential.isEmpty &&
      protocol != FrontProtocol.socks5 &&
      protocol != FrontProtocol.http &&
      protocol != FrontProtocol.ssh &&
      protocol != FrontProtocol.hysteria) {
    return null;
  }
  return FrontNode(
    id: frontNodeId(protocol, server, port, credential),
    name: _decodeComponent(uri.fragment),
    protocol: protocol,
    server: server,
    port: port,
    credential: credential,
    username: username,
    method: method,
    flow: query['flow'] ?? '',
    network: normalizeTransport(query['type'] ?? query['network'] ?? 'tcp'),
    tls: tls,
    sni: query['sni'] ?? query['peer'] ?? '',
    host: query['host'] ?? '',
    path: query['path'] ?? query['serviceName'] ?? '',
    alpn: _splitAlpn(query['alpn']),
    fingerprint: query['fp'] ?? query['fingerprint'] ?? '',
    publicKey: query['pbk'] ?? '',
    shortId: query['sid'] ?? '',
    insecure:
        _truthy(query['allowInsecure']) ||
        _truthy(query['insecure']) ||
        _truthy(query['allow_insecure']),
    obfs: query['obfs'] ?? '',
    // hysteria v1 的 obfs 是模式（xplus），密码在 obfsParam。
    obfsPassword: query['obfs-password'] ?? query['obfsParam'] ?? '',
    extra: <String, String>{
      ...extra,
      for (final entry in query.entries)
        if (!_knownUriParams.contains(entry.key)) entry.key: entry.value,
    },
    rawLink: text,
  );
}

// ---------------------------------------------------------------------------
// 订阅体解析：base64 / 逐行链接 / Clash YAML 子集
// ---------------------------------------------------------------------------

/// 解析订阅响应体。顺序：Clash YAML（含 proxies:）→ 逐行链接 →
/// 整体 base64 解码后再逐行。解析不出的行直接跳过，不造假节点。
List<FrontNode> parseSubscriptionBody(String body) {
  final text = body.trim();
  if (text.isEmpty) return const <FrontNode>[];
  if (_proxiesKey.hasMatch(text)) {
    final nodes = parseClashYaml(text);
    if (nodes.isNotEmpty) return nodes;
  }
  final direct = _parseLinkLines(text);
  if (direct.isNotEmpty) return direct;
  final decoded = _b64DecodeLoose(text);
  if (decoded != null) {
    if (_proxiesKey.hasMatch(decoded)) {
      return parseClashYaml(decoded);
    }
    return _parseLinkLines(decoded);
  }
  return const <FrontNode>[];
}

List<FrontNode> _parseLinkLines(String text) {
  final nodes = <FrontNode>[];
  final seen = <String>{};
  for (final line in text.split(_lineBreaks)) {
    final node = parseFrontLink(line);
    if (node != null && seen.add(node.id)) nodes.add(node);
  }
  return nodes;
}

String _yamlScalar(String value) {
  var text = value.trim();
  if (text.length >= 2 &&
      ((text.startsWith('"') && text.endsWith('"')) ||
          (text.startsWith("'") && text.endsWith("'")))) {
    text = text.substring(1, text.length - 1);
  }
  return text;
}

/// Clash YAML 子集解析：只取 proxies: 列表里本应用支持的协议与字段，
/// 嵌套的 ws-opts / grpc-opts / reality-opts / headers 拍平成
/// `ws-opts.path` 这类键。不引入 YAML 依赖。
List<FrontNode> parseClashYaml(String text) {
  final lines = text.split(_lineBreaks);
  final blocks = <Map<String, String>>[];
  var inProxies = false;
  Map<String, String>? current;
  // 嵌套父键栈（缩进, 键名），如 ws-opts → headers → Host。
  final parents = <(int, String)>[];
  for (final rawLine in lines) {
    if (rawLine.trim().isEmpty || rawLine.trim().startsWith('#')) continue;
    final indent = rawLine.length - rawLine.trimLeft().length;
    final line = rawLine.trim();
    if (indent == 0 && !line.startsWith('- ')) {
      inProxies = line.startsWith('proxies:');
      current = null;
      parents.clear();
      continue;
    }
    if (!inProxies) continue;
    if (line.startsWith('- ')) {
      current = <String, String>{};
      blocks.add(current);
      parents.clear();
      final rest = line.substring(2).trim();
      if (rest.isNotEmpty) _yamlPair(current, rest, '');
      continue;
    }
    if (current == null) continue;
    if (line.startsWith('-')) continue; // alpn 等列表项，子集忽略
    final colon = line.indexOf(':');
    if (colon < 0) continue;
    final key = line.substring(0, colon).trim();
    final value = line.substring(colon + 1).trim();
    while (parents.isNotEmpty && parents.last.$1 >= indent) {
      parents.removeLast();
    }
    if (value.isEmpty) {
      parents.add((indent, key));
    } else {
      _yamlPair(
        current,
        line,
        parents.map((parent) => parent.$2).join('.'),
      );
    }
  }
  final nodes = <FrontNode>[];
  final seen = <String>{};
  for (final block in blocks) {
    final node = _nodeFromClash(block);
    if (node != null && seen.add(node.id)) nodes.add(node);
  }
  return nodes;
}

void _yamlPair(Map<String, String> block, String pair, String parentKey) {
  final colon = pair.indexOf(':');
  if (colon < 0) return;
  final key = pair.substring(0, colon).trim();
  final value = _yamlScalar(pair.substring(colon + 1));
  block[parentKey.isEmpty ? key : '$parentKey.$key'] = value;
}

FrontNode? _nodeFromClash(Map<String, String> block) {
  final type = (block['type'] ?? '').toLowerCase();
  var protocol = switch (type) {
    'ss' => FrontProtocol.shadowsocks,
    'vmess' => FrontProtocol.vmess,
    'vless' => FrontProtocol.vless,
    'trojan' => FrontProtocol.trojan,
    'hysteria2' || 'hy2' => FrontProtocol.hysteria2,
    'hysteria' => FrontProtocol.hysteria,
    'tuic' => FrontProtocol.tuic,
    'anytls' => FrontProtocol.anytls,
    'shadowtls' || 'shadow-tls' => FrontProtocol.shadowtls,
    'wireguard' => FrontProtocol.wireguard,
    'naive' => FrontProtocol.naive,
    'ssh' => FrontProtocol.ssh,
    'socks5' => FrontProtocol.socks5,
    'http' || 'https' => FrontProtocol.http,
    _ => null,
  };
  final server = block['server'] ?? '';
  final port = int.tryParse(block['port'] ?? '') ?? 0;
  if (protocol == null || server.isEmpty || port <= 0) return null;
  // ss + plugin: shadow-tls（plugin-opts: host/password/version）→ shadowtls。
  final plugin = (block['plugin'] ?? '').toLowerCase();
  if (protocol == FrontProtocol.shadowsocks && plugin == 'shadow-tls') {
    protocol = FrontProtocol.shadowtls;
  }
  final credential = switch (protocol) {
    FrontProtocol.vmess || FrontProtocol.vless || FrontProtocol.tuic =>
      block['uuid'] ?? '',
    FrontProtocol.wireguard => block['private-key'] ?? '',
    FrontProtocol.hysteria =>
      block['auth-str'] ?? block['auth'] ?? block['password'] ?? '',
    _ => block['password'] ?? '',
  };
  final extra = <String, String>{
    if ((block['congestion-controller'] ?? '').isNotEmpty)
      'congestion_control': block['congestion-controller']!,
    if ((block['udp-relay-mode'] ?? '').isNotEmpty)
      'udp_relay_mode': block['udp-relay-mode']!,
    if ((block['plugin'] ?? '').isNotEmpty &&
        protocol != FrontProtocol.shadowtls)
      'plugin': block['plugin']!,
    if ((block['xhttp-opts.mode'] ?? '').isNotEmpty)
      'mode': block['xhttp-opts.mode']!,
    if ((block['grpc-opts.grpc-authority'] ?? '').isNotEmpty)
      'authority': block['grpc-opts.grpc-authority']!,
    if ((block['ws-opts.max-early-data'] ?? '').isNotEmpty)
      'max_early_data': block['ws-opts.max-early-data']!,
    if ((block['ws-opts.early-data-header-name'] ?? '').isNotEmpty)
      'early_data_header_name': block['ws-opts.early-data-header-name']!,
    if ((block['reality-opts.spider-x'] ?? '').isNotEmpty)
      'spx': block['reality-opts.spider-x']!,
    if ((block['ports'] ?? '').isNotEmpty) 'server_ports': block['ports']!,
    if ((block['hop-interval'] ?? '').isNotEmpty)
      'hop_interval': block['hop-interval']!,
    if ((block['up'] ?? '').isNotEmpty && protocol == FrontProtocol.hysteria2)
      'up_mbps': _leadingInt(block['up']!),
    if ((block['down'] ?? '').isNotEmpty && protocol == FrontProtocol.hysteria2)
      'down_mbps': _leadingInt(block['down']!),
    if ((block['udp'] ?? '').isNotEmpty) 'udp': block['udp']!,
    if ((block['quic'] ?? '').isNotEmpty) 'quic': block['quic']!,
    if ((block['padding-scheme'] ?? '').isNotEmpty)
      'padding_scheme': block['padding-scheme']!,
    // XHTTP padding/流控参数（mihomo xhttp-opts 扁平键）。
    for (final k in const <String>[
      'x-padding-bytes', 'sc-max-each-post-bytes',
      'sc-min-posts-interval-ms', 'sc-max-buffered-posts',
      'no-grpc-header', 'no-sse-header',
    ])
      if ((block['xhttp-opts.$k'] ?? '').isNotEmpty) k: block['xhttp-opts.$k']!,
  };
  if (protocol == FrontProtocol.shadowtls) {
    // 内层 SS 密码在 password，ShadowTLS 密码在 plugin-opts / shadow-tls-opts。
    extra['shadowtls_password'] =
        block['plugin-opts.password'] ??
        block['shadow-tls-opts.password'] ??
        block['shadow-tls-password'] ??
        '';
    extra['shadowtls_version'] =
        block['plugin-opts.version'] ??
        block['shadow-tls-opts.version'] ??
        block['shadow-tls-version'] ??
        '3';
  }
  if (protocol == FrontProtocol.wireguard) {
    final publicKey = block['public-key'] ?? '';
    final addresses = <String>[
      if ((block['ip'] ?? '').isNotEmpty)
        block['ip']!.contains('/') ? block['ip']! : '${block['ip']}/32',
      if ((block['ipv6'] ?? '').isNotEmpty)
        block['ipv6']!.contains('/') ? block['ipv6']! : '${block['ipv6']}/128',
    ];
    if (publicKey.isEmpty || addresses.isEmpty) return null;
    extra['public_key'] = publicKey;
    extra['address'] = addresses.join(',');
    if ((block['pre-shared-key'] ?? '').isNotEmpty) {
      extra['pre_shared_key'] = block['pre-shared-key']!;
    }
    if ((block['reserved'] ?? '').isNotEmpty) {
      extra['reserved'] = block['reserved']!
          .replaceAll(_brackets, '')
          .trim();
    }
    if ((block['mtu'] ?? '').isNotEmpty) extra['mtu'] = block['mtu']!;
    if ((block['allowed-ips'] ?? '').isNotEmpty) {
      extra['allowed_ips'] = block['allowed-ips']!
          .replaceAll(_brackets, '')
          .trim();
    }
  }
  if (protocol == FrontProtocol.hysteria) {
    extra['up_mbps'] = _leadingInt(block['up'] ?? '');
    extra['down_mbps'] = _leadingInt(block['down'] ?? '');
  }
  if (protocol == FrontProtocol.ssh &&
      (block['private-key'] ?? '').isNotEmpty) {
    extra['private_key'] = block['private-key']!;
  }
  final tls =
      _truthy(block['tls']) ||
      type == 'https' ||
      protocol == FrontProtocol.trojan ||
      protocol == FrontProtocol.anytls ||
      protocol == FrontProtocol.shadowtls ||
      protocol == FrontProtocol.naive ||
      protocol == FrontProtocol.hysteria2 ||
      protocol == FrontProtocol.hysteria ||
      protocol == FrontProtocol.tuic ||
      (block['reality-opts.public-key'] ?? '').isNotEmpty;
  return FrontNode(
    id: frontNodeId(protocol, server, port, credential),
    name: block['name'] ?? '',
    protocol: protocol,
    server: server,
    port: port,
    credential: credential,
    username: protocol == FrontProtocol.tuic
        ? (block['password'] ?? '')
        : (block['username'] ?? ''),
    method: block['cipher'] ?? '',
    alterId: int.tryParse(block['alterId'] ?? '') ?? 0,
    flow: block['flow'] ?? '',
    network: normalizeTransport(block['network'] ?? 'tcp'),
    tls: tls,
    sni:
        block['servername'] ??
        block['sni'] ??
        block['plugin-opts.host'] ??
        block['shadow-tls-opts.host'] ??
        '',
    host:
        block['ws-opts.headers.Host'] ??
        block['ws-opts.headers.host'] ??
        block['xhttp-opts.host'] ??
        block['httpupgrade-opts.host'] ??
        (block['h2-opts.host'] ?? '').replaceAll(_brackets, '').split(',').first.trim(),
    path:
        block['ws-opts.path'] ??
        block['grpc-opts.grpc-service-name'] ??
        block['h2-opts.path'] ??
        block['xhttp-opts.path'] ??
        block['httpupgrade-opts.path'] ??
        '',
    alpn: _splitAlpn(
      (block['alpn'] ?? '').replaceAll(_brackets, ''),
    ),
    fingerprint: block['client-fingerprint'] ?? '',
    publicKey: block['reality-opts.public-key'] ?? '',
    shortId: block['reality-opts.short-id'] ?? '',
    insecure: _truthy(block['skip-cert-verify']),
    obfs: block['obfs'] ?? '',
    obfsPassword: block['obfs-password'] ?? '',
    extra: extra,
  );
}

/// 取字符串开头的整数（Clash hysteria 的 up/down 可能是 "100 Mbps"）。
String _leadingInt(String value) {
  final match = _leadingIntPattern.firstMatch(value);
  return match?.group(1) ?? '100';
}

// ---------------------------------------------------------------------------
// DNS 预设
// ---------------------------------------------------------------------------

/// 一组常用公共 DNS：明文 v4/v6、DoH 地址、DoT 主机名齐全，
/// 选预设即可填入现有字段，不用手抄。
class DnsPreset {
  const DnsPreset({
    required this.id,
    required this.name,
    required this.plainV4,
    required this.plainV6,
    required this.dohUrl,
    required this.dotHost,
    required this.note,
  });

  final String id;
  final String name;
  final String plainV4;
  final String plainV6;
  final String dohUrl;
  final String dotHost;
  final String note;
}

const List<DnsPreset> dnsPresets = <DnsPreset>[
  DnsPreset(
    id: 'cloudflare',
    name: 'Cloudflare',
    plainV4: '1.1.1.1',
    plainV6: '2606:4700:4700::1111',
    dohUrl: 'https://cloudflare-dns.com/dns-query',
    dotHost: 'one.one.one.one',
    note: '速度快、不记录查询；前置核心默认用它防泄漏。',
  ),
  DnsPreset(
    id: 'google',
    name: 'Google',
    plainV4: '8.8.8.8',
    plainV6: '2001:4860:4860::8888',
    dohUrl: 'https://dns.google/dns-query',
    dotHost: 'dns.google',
    note: '解析结果最全，国内直连可能被干扰，走前置时无碍。',
  ),
  DnsPreset(
    id: 'quad9',
    name: 'Quad9',
    plainV4: '9.9.9.9',
    plainV6: '2620:fe::fe',
    dohUrl: 'https://dns.quad9.net/dns-query',
    dotHost: 'dns.quad9.net',
    note: '带恶意域名拦截，隐私取向。',
  ),
  DnsPreset(
    id: 'alidns',
    name: '阿里 AliDNS',
    plainV4: '223.5.5.5',
    plainV6: '2400:3200::1',
    dohUrl: 'https://dns.alidns.com/dns-query',
    dotHost: 'dns.alidns.com',
    note: '国内直连解析快；经前置出口解析时结果偏国内视角。',
  ),
  DnsPreset(
    id: 'dnspod',
    name: '腾讯 DNSPod',
    plainV4: '119.29.29.29',
    plainV6: '2402:4e00::',
    dohUrl: 'https://doh.pub/dns-query',
    dotHost: 'dot.pub',
    note: '国内直连解析快；同上，出口视角偏国内。',
  ),
  DnsPreset(id:'adguard',name:'AdGuard',plainV4:'94.140.14.14',plainV6:'2a10:50c0::ad1:ff',dohUrl:'https://dns.adguard-dns.com/dns-query',dotHost:'dns.adguard-dns.com',note:'拦截广告/追踪域名。'),
  DnsPreset(id:'opendns',name:'OpenDNS',plainV4:'208.67.222.222',plainV6:'2620:119:35::35',dohUrl:'https://doh.opendns.com/dns-query',dotHost:'',note:'Cisco 运营，稳定。'),
  DnsPreset(id:'nextdns',name:'NextDNS',plainV4:'45.90.28.0',plainV6:'2a07:a8c0::',dohUrl:'https://dns.nextdns.io/dns-query',dotHost:'dns.nextdns.io',note:'公共端点；个人配置 ID 可填自定义。'),
  DnsPreset(id:'mullvad',name:'Mullvad',plainV4:'194.242.2.2',plainV6:'2a07:e340::2',dohUrl:'https://dns.mullvad.net/dns-query',dotHost:'dns.mullvad.net',note:'隐私取向，不记录。'),
  DnsPreset(id:'controld',name:'Control D',plainV4:'76.76.2.0',plainV6:'2606:1a40::',dohUrl:'https://freedns.controld.com/p0',dotHost:'p0.freedns.controld.com',note:'无过滤公共端点，另有去广告档位。'),
  DnsPreset(id:'cleanbrowsing',name:'CleanBrowsing',plainV4:'185.228.168.9',plainV6:'2a0d:2a00:1::2',dohUrl:'https://security-filter-dns.cleanbrowsing.org/dns-query',dotHost:'security-filter-dns.cleanbrowsing.org',note:'安全过滤档。'),
  DnsPreset(id:'yandex',name:'Yandex',plainV4:'77.88.8.8',plainV6:'2a02:6b8::feed:0ff',dohUrl:'https://common.dot.dns.yandex.net/dns-query',dotHost:'common.dot.dns.yandex.net',note:'备用解析。'),
  DnsPreset(
    id: 'custom',
    name: '自定义',
    plainV4: '',
    plainV6: '',
    dohUrl: '',
    dotHost: '',
    note: '自己填地址；DoH 需完整 https://…/dns-query。',
  ),
];

DnsPreset dnsPresetById(String? id) => dnsPresets.firstWhere(
  (preset) => preset.id == id,
  orElse: () => dnsPresets.first,
);

// ---------------------------------------------------------------------------
// 保障 Buff：可叠加手段 + 冲突互斥（用户自己选）
// ---------------------------------------------------------------------------

/// 全部保障开关。默认值 =「全方面综合」预设（均衡抗封锁/速度/稳定/防护）。
/// 冲突项用单选字段表达（congestion/mtu/keepalive/reconnect/fragment/
/// utls/ipv6Mode/coreChoice 等），天然互斥；跨项冲突（mux×Vision/XHTTP、
/// fragment×sing-box、ECH 无配置等）由 [buffConflicts] 提示，配置生成
/// 时自动跳过不兼容项，不生成假配置。
class BuffSettings {
  const BuffSettings({
    this.preset = 'allround',
    this.coreChoice = 'auto', // auto / singBox / xray
    this.tcpNoDelay = true,
    this.tcpFastOpen = true,
    this.tcpMultiPath = false,
    this.congestion = 'bbr', // '' / bbr / cubic / reno
    this.mtu = 1400, // 0=自动
    this.keepalive = 'normal', // off / normal / aggressive
    this.reconnect = 'normal', // off / normal / aggressive
    this.happyEyeballs = true,
    this.dnsRace = true,
    this.tlsFragment = 'light', // off / light / strong（Xray 专属）
    this.noisePadding = true,
    this.utls = 'chrome', // ''=跟随节点
    this.ech = true,
    this.spiderX = true,
    this.wsEarlyData = true,
    this.grpcMultiMode = true,
    this.hy2BrutalMbps = 0, // 0=跟随节点，>0 强制上下行带宽启用 Brutal
    this.hy2HopSec = 30, // 0=不跳
    this.tuicCongestion = 'bbr', // node / bbr / cubic / new_reno
    this.tuicZeroRtt = true,
    this.wgKeepalive = 25,
    this.wgMtu = 1408,
    this.ovpnBufKb = 1024,
    this.ovpnReplay = true,
    this.ovpnExplicitExit = true,
    this.ovpnPersist = true,
    this.ovpnReneg = 0, // 0=不断 / 3600 / -1=默认
    this.ovpnAuthRetry = true,
    this.ovpnServerPoll = 10, // 0=不写
    this.dnsLeakProtect = true,
    this.killSwitch = true,
    this.ipv6Mode = 'prefer4', // prefer4 / allow6 / block6
    this.sniff = true,
    this.mux = false,
    this.muxProtocol = 'h2mux', // sing-box: smux/yamux/h2mux
  });

  final String preset;
  final String coreChoice;
  final bool tcpNoDelay;
  final bool tcpFastOpen;
  final bool tcpMultiPath;
  final String congestion;
  final int mtu;
  final String keepalive;
  final String reconnect;
  final bool happyEyeballs;
  final bool dnsRace;
  final String tlsFragment;
  final bool noisePadding;
  final String utls;
  final bool ech;
  final bool spiderX;
  final bool wsEarlyData;
  final bool grpcMultiMode;
  final int hy2BrutalMbps;
  final int hy2HopSec;
  final String tuicCongestion;
  final bool tuicZeroRtt;
  final int wgKeepalive;
  final int wgMtu;
  final int ovpnBufKb;
  final bool ovpnReplay;
  final bool ovpnExplicitExit;
  final bool ovpnPersist;
  final int ovpnReneg;
  final bool ovpnAuthRetry;
  final int ovpnServerPoll;
  final bool dnsLeakProtect;
  final bool killSwitch;
  final String ipv6Mode;
  final bool sniff;
  final bool mux;
  final String muxProtocol;

  BuffSettings copyWith({
    String? preset, String? coreChoice, bool? tcpNoDelay, bool? tcpFastOpen,
    bool? tcpMultiPath, String? congestion, int? mtu, String? keepalive,
    String? reconnect, bool? happyEyeballs, bool? dnsRace,
    String? tlsFragment, bool? noisePadding, String? utls, bool? ech,
    bool? spiderX, bool? wsEarlyData, bool? grpcMultiMode,
    int? hy2BrutalMbps, int? hy2HopSec, String? tuicCongestion,
    bool? tuicZeroRtt, int? wgKeepalive, int? wgMtu, int? ovpnBufKb,
    bool? ovpnReplay, bool? ovpnExplicitExit, bool? ovpnPersist,
    int? ovpnReneg, bool? ovpnAuthRetry, int? ovpnServerPoll,
    bool? dnsLeakProtect, bool? killSwitch, String? ipv6Mode, bool? sniff,
    bool? mux, String? muxProtocol,
  }) => BuffSettings(
    preset: preset ?? this.preset,
    coreChoice: coreChoice ?? this.coreChoice,
    tcpNoDelay: tcpNoDelay ?? this.tcpNoDelay,
    tcpFastOpen: tcpFastOpen ?? this.tcpFastOpen,
    tcpMultiPath: tcpMultiPath ?? this.tcpMultiPath,
    congestion: congestion ?? this.congestion,
    mtu: mtu ?? this.mtu,
    keepalive: keepalive ?? this.keepalive,
    reconnect: reconnect ?? this.reconnect,
    happyEyeballs: happyEyeballs ?? this.happyEyeballs,
    dnsRace: dnsRace ?? this.dnsRace,
    tlsFragment: tlsFragment ?? this.tlsFragment,
    noisePadding: noisePadding ?? this.noisePadding,
    utls: utls ?? this.utls,
    ech: ech ?? this.ech,
    spiderX: spiderX ?? this.spiderX,
    wsEarlyData: wsEarlyData ?? this.wsEarlyData,
    grpcMultiMode: grpcMultiMode ?? this.grpcMultiMode,
    hy2BrutalMbps: hy2BrutalMbps ?? this.hy2BrutalMbps,
    hy2HopSec: hy2HopSec ?? this.hy2HopSec,
    tuicCongestion: tuicCongestion ?? this.tuicCongestion,
    tuicZeroRtt: tuicZeroRtt ?? this.tuicZeroRtt,
    wgKeepalive: wgKeepalive ?? this.wgKeepalive,
    wgMtu: wgMtu ?? this.wgMtu,
    ovpnBufKb: ovpnBufKb ?? this.ovpnBufKb,
    ovpnReplay: ovpnReplay ?? this.ovpnReplay,
    ovpnExplicitExit: ovpnExplicitExit ?? this.ovpnExplicitExit,
    ovpnPersist: ovpnPersist ?? this.ovpnPersist,
    ovpnReneg: ovpnReneg ?? this.ovpnReneg,
    ovpnAuthRetry: ovpnAuthRetry ?? this.ovpnAuthRetry,
    ovpnServerPoll: ovpnServerPoll ?? this.ovpnServerPoll,
    dnsLeakProtect: dnsLeakProtect ?? this.dnsLeakProtect,
    killSwitch: killSwitch ?? this.killSwitch,
    ipv6Mode: ipv6Mode ?? this.ipv6Mode,
    sniff: sniff ?? this.sniff,
    mux: mux ?? this.mux,
    muxProtocol: muxProtocol ?? this.muxProtocol,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'preset': preset, 'coreChoice': coreChoice, 'tcpNoDelay': tcpNoDelay,
    'tcpFastOpen': tcpFastOpen, 'tcpMultiPath': tcpMultiPath,
    'congestion': congestion, 'mtu': mtu, 'keepalive': keepalive,
    'reconnect': reconnect, 'happyEyeballs': happyEyeballs,
    'dnsRace': dnsRace, 'tlsFragment': tlsFragment,
    'noisePadding': noisePadding, 'utls': utls, 'ech': ech,
    'spiderX': spiderX, 'wsEarlyData': wsEarlyData,
    'grpcMultiMode': grpcMultiMode, 'hy2BrutalMbps': hy2BrutalMbps,
    'hy2HopSec': hy2HopSec, 'tuicCongestion': tuicCongestion,
    'tuicZeroRtt': tuicZeroRtt, 'wgKeepalive': wgKeepalive, 'wgMtu': wgMtu,
    'ovpnBufKb': ovpnBufKb, 'ovpnReplay': ovpnReplay,
    'ovpnExplicitExit': ovpnExplicitExit, 'ovpnPersist': ovpnPersist,
    'ovpnReneg': ovpnReneg, 'ovpnAuthRetry': ovpnAuthRetry,
    'ovpnServerPoll': ovpnServerPoll, 'dnsLeakProtect': dnsLeakProtect,
    'killSwitch': killSwitch, 'ipv6Mode': ipv6Mode, 'sniff': sniff,
    'mux': mux, 'muxProtocol': muxProtocol,
  };

  static BuffSettings fromJson(Object? raw) {
    if (raw is! Map) return const BuffSettings();
    const d = BuffSettings();
    bool b(String k, bool v) => raw[k] is bool ? raw[k] as bool : v;
    String s(String k, String v) => raw[k] is String ? raw[k] as String : v;
    int i(String k, int v) => raw[k] is num ? (raw[k] as num).toInt() : v;
    return BuffSettings(
      preset: s('preset', d.preset), coreChoice: s('coreChoice', d.coreChoice),
      tcpNoDelay: b('tcpNoDelay', d.tcpNoDelay),
      tcpFastOpen: b('tcpFastOpen', d.tcpFastOpen),
      tcpMultiPath: b('tcpMultiPath', d.tcpMultiPath),
      congestion: s('congestion', d.congestion), mtu: i('mtu', d.mtu),
      keepalive: s('keepalive', d.keepalive),
      reconnect: s('reconnect', d.reconnect),
      happyEyeballs: b('happyEyeballs', d.happyEyeballs),
      dnsRace: b('dnsRace', d.dnsRace),
      tlsFragment: s('tlsFragment', d.tlsFragment),
      noisePadding: b('noisePadding', d.noisePadding), utls: s('utls', d.utls),
      ech: b('ech', d.ech), spiderX: b('spiderX', d.spiderX),
      wsEarlyData: b('wsEarlyData', d.wsEarlyData),
      grpcMultiMode: b('grpcMultiMode', d.grpcMultiMode),
      hy2BrutalMbps: i('hy2BrutalMbps', d.hy2BrutalMbps),
      hy2HopSec: i('hy2HopSec', d.hy2HopSec),
      tuicCongestion: s('tuicCongestion', d.tuicCongestion),
      tuicZeroRtt: b('tuicZeroRtt', d.tuicZeroRtt),
      wgKeepalive: i('wgKeepalive', d.wgKeepalive), wgMtu: i('wgMtu', d.wgMtu),
      ovpnBufKb: i('ovpnBufKb', d.ovpnBufKb),
      ovpnReplay: b('ovpnReplay', d.ovpnReplay),
      ovpnExplicitExit: b('ovpnExplicitExit', d.ovpnExplicitExit),
      ovpnPersist: b('ovpnPersist', d.ovpnPersist),
      ovpnReneg: i('ovpnReneg', d.ovpnReneg),
      ovpnAuthRetry: b('ovpnAuthRetry', d.ovpnAuthRetry),
      ovpnServerPoll: i('ovpnServerPoll', d.ovpnServerPoll),
      dnsLeakProtect: b('dnsLeakProtect', d.dnsLeakProtect),
      killSwitch: b('killSwitch', d.killSwitch),
      ipv6Mode: s('ipv6Mode', d.ipv6Mode), sniff: b('sniff', d.sniff),
      mux: b('mux', d.mux), muxProtocol: s('muxProtocol', d.muxProtocol),
    );
  }
}

/// 预设：冲突项在此一并取舍，选预设即整套生效，之后手动改任一项变「自定义」。
BuffSettings buffPreset(String id) => switch (id) {
  // 全方面综合：抗封锁（轻分片/填充/ECH/指纹）+ 速度（FastOpen/竞速/
  // EarlyData/multiMode/0-RTT）+ 稳定（保活/重连/双DNS）+ 防护
  // （防泄漏/KillSwitch/IPv6优先v4）均衡；mux 关（与 Vision 冲突且单连接
  // 风险），Hy2 带宽跟随节点（乱填 Brutal 反伤），分片只轻档保速度。
  'allround' => const BuffSettings(),
  'stable' => const BuffSettings(
    preset: 'stable', tlsFragment: 'off', wsEarlyData: false,
    tuicZeroRtt: false, mtu: 1280, keepalive: 'aggressive',
    reconnect: 'aggressive', ipv6Mode: 'block6', grpcMultiMode: false,
  ),
  'speed' => const BuffSettings(
    preset: 'speed', tlsFragment: 'off', noisePadding: false, mux: true,
    sniff: false, hy2BrutalMbps: 200, ovpnBufKb: 2048, tcpMultiPath: true,
  ),
  'antiblock' => const BuffSettings(
    preset: 'antiblock', tlsFragment: 'strong', mtu: 1280,
    keepalive: 'aggressive', ipv6Mode: 'block6', utls: 'chrome',
  ),
  'powersave' => const BuffSettings(
    preset: 'powersave', tlsFragment: 'off', noisePadding: false,
    wsEarlyData: false, tuicZeroRtt: false, happyEyeballs: false,
    dnsRace: false, keepalive: 'off', reconnect: 'off', mux: true,
    sniff: false, ovpnBufKb: 256, wgKeepalive: 60, grpcMultiMode: false,
  ),
  _ => const BuffSettings(),
};

const List<(String, String)> buffPresets = <(String, String)>[
  ('allround', '全方面综合'), ('stable', '稳定优先'), ('speed', '速度优先'),
  ('antiblock', '抗封锁优先'), ('powersave', '省电'), ('custom', '自定义'),
];

/// 当前节点+核心下不生效/冲突的已开项（如实提示，生成时自动跳过）。
List<String> buffConflicts(FrontNode? node, CoreKind core, BuffSettings b) {
  final out = <String>[];
  if (node == null) return out;
  final xray = core == CoreKind.xray;
  if (b.tlsFragment != 'off' && !xray) {
    out.add('TLS 分片只有 Xray 支持，当前 sing-box 不生效（切 Xray 或关分片）');
  }
  if (b.tlsFragment != 'off' && node.protocol.isUdpNative) {
    out.add('TLS 分片对 ${node.protocol.label}（UDP）不适用');
  }
  if (b.mux && node.flow.isNotEmpty) {
    out.add('Mux 与 Vision flow 冲突，已自动关 Mux（保 Vision）');
  }
  if (b.mux && node.transport == 'xhttp') {
    out.add('XHTTP 自带多路复用，Mux 已自动跳过');
  }
  if (b.ech && (node.extra['ech'] ?? '').isEmpty) {
    out.add('ECH：节点未提供 ech 配置，无可写内容（不造假）');
  }
  if (b.ech && !xray) out.add('ECH 仅 Xray 写入，sing-box 侧未接');
  if (b.spiderX && !node.isReality) out.add('spiderX 只对 REALITY 节点生效');
  if (b.wsEarlyData && node.transport != 'ws') {
    out.add('WS EarlyData 只对 WebSocket 传输生效');
  }
  if (b.grpcMultiMode && node.transport != 'grpc') {
    out.add('gRPC multiMode 只对 gRPC 传输生效');
  }
  if (b.grpcMultiMode && !xray) out.add('gRPC multiMode 只有 Xray 支持');
  if (b.congestion.isNotEmpty && !xray &&
      node.protocol != FrontProtocol.tuic) {
    out.add('TCP 拥塞（${b.congestion}）sing-box 无此字段，仅 Xray/TUIC 生效');
  }
  if ((b.hy2BrutalMbps > 0 || b.hy2HopSec > 0) &&
      node.protocol != FrontProtocol.hysteria2) {
    out.add('Hy2 Brutal/端口跳跃只对 Hysteria2 节点生效');
  }
  if (node.protocol == FrontProtocol.hysteria2 && b.hy2HopSec > 0 &&
      (node.extra['server_ports'] ?? node.extra['mport'] ?? '').isEmpty) {
    out.add('Hy2 端口跳跃：节点未公开端口段，不猜端口');
  }
  return out;
}

/// Mux 是否真写入（冲突自动跳过）。
bool buffMuxActive(FrontNode node, BuffSettings b) =>
    b.mux && node.flow.isEmpty && node.transport != 'xhttp' &&
    !node.protocol.isUdpNative;


// ---------------------------------------------------------------------------
// 前置核心配置生成（sing-box / Xray）
// ---------------------------------------------------------------------------

/// 前置核心本地 SOCKS 入口。WARP 引擎把出站先交给这里。
const String frontCoreListenAddress = '127.0.0.1';
const int frontCoreListenPort = 2080;

/// 按核心生成配置 Map。DNS 用 DoH 且经前置节点解析（detour / 路由），
/// 避免明文 DNS 从本地直连泄漏、也避免解析结果与出口不一致。
Map<String, Object?> buildFrontCoreConfig(
  FrontNode node,
  CoreKind core, {
  DnsPreset dns = const DnsPreset(
    id: 'cloudflare',
    name: 'Cloudflare',
    plainV4: '1.1.1.1',
    plainV6: '2606:4700:4700::1111',
    dohUrl: 'https://cloudflare-dns.com/dns-query',
    dotHost: 'one.one.one.one',
    note: '',
  ),
  int listenPort = frontCoreListenPort,
  BuffSettings buff = const BuffSettings(),
}) {
  final dohUrl = dns.dohUrl.isNotEmpty
      ? dns.dohUrl
      : 'https://cloudflare-dns.com/dns-query';
  return switch (core) {
    CoreKind.singBox => _singBoxConfig(node, dohUrl, listenPort, buff),
    CoreKind.xray => _xrayConfig(node, dohUrl, listenPort, buff),
  };
}

String frontCoreConfigJson(
  FrontNode node,
  CoreKind core, {
  DnsPreset? dns,
  int listenPort = frontCoreListenPort,
  BuffSettings buff = const BuffSettings(),
}) => const JsonEncoder.withIndent('  ').convert(
  buildFrontCoreConfig(
    node,
    core,
    dns: dns ?? dnsPresets.first,
    listenPort: listenPort,
    buff: buff,
  ),
);

/// 极简容错配置：核心秒退时剥掉可选字段重试，避免一个可选字段
/// 不兼容就整条链路用不了。只剥调优/可选字段，不动节点凭据。
String frontCoreConfigJsonMinimal(FrontNode node, CoreKind core, {DnsPreset? dns, BuffSettings buff = const BuffSettings()}) {
  final config = buildFrontCoreConfig(node, core, dns: dns ?? dnsPresets.first, buff: buff);
  const strip = <String>{
    'encryption', 'server_ports', 'hop_interval', 'up_mbps', 'down_mbps',
    'congestion_control', 'udp_relay_mode', 'zero_rtt_handshake', 'heartbeat',
    'idle_session_check_interval', 'idle_session_timeout', 'min_idle_session',
    'recv_window_conn', 'recv_window', 'cache_capacity', 'independent_cache',
    'sniff', 'sniff_timeout', 'multiplex', 'mux', 'sockopt',
    'tcp_fast_open', 'tcp_multi_path', 'echConfigList', 'spiderX',
    'maxEarlyData', 'max_early_data', 'early_data_header_name',
    'fragment', 'dialerProxy', 'happyEyeballs', 'tcpCongestion',
    'tcpMptcp', 'tcpMaxSeg', 'padding_scheme',
  };
  Object? clean(Object? v) => switch (v) {
        Map<String, Object?> m => <String, Object?>{
            for (final e in m.entries)
              if (!strip.contains(e.key)) e.key: clean(e.value),
          },
        List<Object?> l => <Object?>[for (final e in l) clean(e)],
        _ => v,
      };
  return const JsonEncoder.withIndent('  ').convert(clean(config));
}

Map<String, Object?> _singBoxTls(FrontNode node, [BuffSettings buff = const BuffSettings()]) => <String, Object?>{
  'enabled': true,
  if (node.sni.isNotEmpty) 'server_name': node.sni,
  if (node.insecure) 'insecure': true,
  if (node.alpn.isNotEmpty) 'alpn': node.alpn,
  if ((buff.utls.isNotEmpty ? buff.utls : node.fingerprint).isNotEmpty)
    'utls': <String, Object?>{
      'enabled': true,
      'fingerprint': buff.utls.isNotEmpty ? buff.utls : node.fingerprint,
    },
  if (node.isReality)
    'reality': <String, Object?>{
      'enabled': true,
      'public_key': node.publicKey,
      'short_id': node.shortId,
    },
};

Map<String, Object?>? _singBoxTransport(FrontNode node, [BuffSettings buff = const BuffSettings()]) {
  final ed = int.tryParse(
    node.extra['max_early_data'] ?? node.extra['ed'] ?? '',
  ) ?? (buff.wsEarlyData ? 2048 : null);
  return switch (node.transport) {
    'ws' => <String, Object?>{
      'type': 'ws',
      if (node.path.isNotEmpty) 'path': node.path,
      if (node.host.isNotEmpty) 'headers': <String, Object?>{'Host': node.host},
      if (ed != null && ed > 0) 'max_early_data': ed,
      if ((node.extra['early_data_header_name'] ?? '').isNotEmpty)
        'early_data_header_name': node.extra['early_data_header_name']
      else if (buff.wsEarlyData)
        'early_data_header_name': 'Sec-WebSocket-Protocol',
    },
    'grpc' => <String, Object?>{
      'type': 'grpc',
      if (node.path.isNotEmpty) 'service_name': node.path,
      'idle_timeout': node.extra['idle_timeout'] ?? (buff.keepalive == 'aggressive' ? '10s' : buff.keepalive == 'off' ? '60s' : '15s'),
      'ping_timeout': node.extra['ping_timeout'] ?? (buff.keepalive == 'aggressive' ? '10s' : '15s'),
      'permit_without_stream': true,
    },
    'httpupgrade' => <String, Object?>{
      'type': 'httpupgrade',
      if (node.host.isNotEmpty) 'host': node.host,
      if (node.path.isNotEmpty) 'path': node.path,
      if (node.host.isNotEmpty)
        'headers': <String, Object?>{'Host': node.host},
    },
    'h2' => <String, Object?>{
      'type': 'http',
      if (node.host.isNotEmpty) 'host': <String>[node.host],
      if (node.path.isNotEmpty) 'path': node.path,
      'idle_timeout': '15s',
      'ping_timeout': '15s',
    },
    _ => null,
  };
}

/// sing-box outbound 列表。shadowtls 需要一对 outbound
/// （内层 SS detour 到 shadowtls）；wireguard 在 1.13+ 是 endpoint，
/// 不走 outbound，由 [_singBoxConfig] 单独放进 endpoints。
List<Map<String, Object?>> _singBoxOutbounds(FrontNode node, [BuffSettings buff = const BuffSettings()]) {
  final invalid = validateTransport(node, CoreKind.singBox);
  if (invalid != null) throw UnsupportedError(invalid);
  final base = <String, Object?>{
    'tag': 'proxy',
    'server': node.server,
    'server_port': node.port,
  };
  final transport = _singBoxTransport(node, buff);
  final outbound = switch (node.protocol) {
    FrontProtocol.shadowsocks => <String, Object?>{
      'type': 'shadowsocks',
      ...base,
      'method': node.method,
      'password': node.credential,
      'network': node.extra['udp'] == 'false' ? 'tcp' : 'tcp_and_udp',
    },
    FrontProtocol.vmess => <String, Object?>{
      'type': 'vmess',
      ...base,
      'uuid': node.credential,
      'security': node.method.isEmpty ? 'auto' : node.method,
      'alter_id': node.alterId,
      if (node.tls) 'tls': _singBoxTls(node, buff),
      if (transport != null) 'transport': transport,
    },
    FrontProtocol.vless => <String, Object?>{
      'type': 'vless',
      ...base,
      'uuid': node.credential,
      if (node.flow.isNotEmpty) 'flow': node.flow,
      if (node.method.isNotEmpty && node.method != 'none') 'encryption': node.method,
      if (node.tls || node.isReality) 'tls': _singBoxTls(node, buff),
      if (transport != null) 'transport': transport,
    },
    FrontProtocol.trojan => <String, Object?>{
      'type': 'trojan',
      ...base,
      'password': node.credential,
      'tls': _singBoxTls(node, buff),
      if (transport != null) 'transport': transport,
    },
    FrontProtocol.hysteria2 => <String, Object?>{
      'type': 'hysteria2',
      ...base,
      'password': node.credential,
      if ((node.extra['server_ports'] ?? node.extra['mport'] ?? '').isNotEmpty) 'server_ports': (node.extra['server_ports'] ?? node.extra['mport']!).split(',').map((e)=>e.trim()).where((e)=>e.isNotEmpty).toList(),
      if ((node.extra['server_ports'] ?? node.extra['mport'] ?? '').isNotEmpty && buff.hy2HopSec > 0) 'hop_interval': '${buff.hy2HopSec}s',
      if (buff.hy2BrutalMbps > 0 || int.tryParse(node.extra['up_mbps'] ?? '') != null) 'up_mbps': buff.hy2BrutalMbps > 0 ? buff.hy2BrutalMbps : int.parse(node.extra['up_mbps']!),
      if (buff.hy2BrutalMbps > 0 || int.tryParse(node.extra['down_mbps'] ?? '') != null) 'down_mbps': buff.hy2BrutalMbps > 0 ? buff.hy2BrutalMbps : int.parse(node.extra['down_mbps']!),
      if (node.obfs.isNotEmpty)
        'obfs': <String, Object?>{
          'type': node.obfs,
          'password': node.obfsPassword,
        },
      'tls': <String, Object?>{
        ..._singBoxTls(node, buff),
        if (node.alpn.isEmpty) 'alpn': <String>['h3'],
      },
    },
    FrontProtocol.hysteria => <String, Object?>{
      'type': 'hysteria',
      ...base,
      'up_mbps': int.tryParse(node.extra['up_mbps'] ?? '') ?? 100,
      'down_mbps': int.tryParse(node.extra['down_mbps'] ?? '') ?? 100,
      if (node.credential.isNotEmpty) 'auth_str': node.credential,
      if (node.obfsPassword.isNotEmpty) 'obfs': node.obfsPassword,
      'recv_window_conn': 8388608,
      'recv_window': 20971520,
      'tls': <String, Object?>{
        ..._singBoxTls(node, buff),
        if (node.alpn.isEmpty) 'alpn': <String>['hysteria'],
      },
    },
    FrontProtocol.tuic => <String, Object?>{
      'type': 'tuic',
      ...base,
      'uuid': node.credential,
      'password': node.username,
      'congestion_control': buff.tuicCongestion != 'node'
          ? buff.tuicCongestion
          : (const <String>{'cubic', 'new_reno', 'bbr'}
                  .contains(node.extra['congestion_control'])
              ? node.extra['congestion_control']
              : 'bbr'),
      'udp_relay_mode':
          const <String>{'native', 'quic'}.contains(node.extra['udp_relay_mode'])
              ? node.extra['udp_relay_mode']
              : 'native',
      'zero_rtt_handshake': buff.tuicZeroRtt && node.extra['zero_rtt'] != 'false',
      'heartbeat': node.extra['heartbeat'] ?? (buff.keepalive == 'aggressive' ? '5s' : buff.keepalive == 'off' ? '30s' : '10s'),
      'tls': <String, Object?>{
        ..._singBoxTls(node, buff),
        if (node.alpn.isEmpty) 'alpn': <String>['h3'],
      },
    },
    FrontProtocol.anytls => <String, Object?>{
      'type': 'anytls',
      ...base,
      'password': node.credential,
      'idle_session_check_interval': buff.keepalive == 'aggressive' ? '15s' : '30s',
      'idle_session_timeout': '5m',
      'min_idle_session': buff.keepalive == 'off' ? 0 : 2,
      if ((node.extra['padding_scheme'] ?? '').isNotEmpty)
        'padding_scheme': node.extra['padding_scheme']!.split('\n')
      else if (buff.noisePadding)
        'padding_scheme': <String>['stop=8', '0=30-30', '1=100-400', '2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000', '3=9-9,500-1000', '4=500-1000', '5=500-1000', '6=500-1000', '7=500-1000'],
      'tls': _singBoxTls(node, buff),
    },
    FrontProtocol.shadowtls => <String, Object?>{
      // 内层 Shadowsocks，经 detour 走下面的 shadowtls outbound。
      'type': 'shadowsocks',
      ...base,
      'method': node.method.isEmpty ? 'aes-256-gcm' : node.method,
      'password': node.credential,
      'network': 'tcp_and_udp',
      'detour': 'shadowtls',
    },
    FrontProtocol.wireguard => <String, Object?>{
      // 不会用到：wireguard 走 endpoints。保留分支保证 switch 穷尽。
      'type': 'direct',
      'tag': 'proxy',
    },
    FrontProtocol.naive => <String, Object?>{
      'type': 'naive',
      ...base,
      if (node.username.isNotEmpty) 'username': node.username,
      if (node.credential.isNotEmpty) 'password': node.credential,
      if (node.extra['quic'] == 'true') 'quic': true,
      if (node.extra['quic'] == 'true' &&
          const <String>{'bbr', 'bbr2', 'cubic', 'reno'}
              .contains(node.extra['quic_congestion_control'] ?? node.extra['quic-congestion-control'] ?? (buff.congestion == 'reno' ? 'reno' : buff.congestion)))
        'quic_congestion_control':
            node.extra['quic_congestion_control'] ?? node.extra['quic-congestion-control'],
      // naive 的 tls 只支持 server_name / certificate / ech，
      // insecure、utls、alpn 写进去会被核心拒绝，必须剔除。
      'tls': <String, Object?>{
        'enabled': true,
        'server_name': node.sni.isNotEmpty ? node.sni : node.server,
      },
    },
    FrontProtocol.ssh => <String, Object?>{
      'type': 'ssh',
      ...base,
      'user': node.username.isEmpty ? 'root' : node.username,
      if (node.credential.isNotEmpty) 'password': node.credential,
      if ((node.extra['private_key'] ?? '').isNotEmpty)
        'private_key': node.extra['private_key'],
    },
    FrontProtocol.socks5 => <String, Object?>{
      'type': 'socks',
      ...base,
      'version': '5',
      if (node.username.isNotEmpty) 'username': node.username,
      if (node.credential.isNotEmpty) 'password': node.credential,
    },
    FrontProtocol.http => <String, Object?>{
      'type': 'http',
      ...base,
      if (node.username.isNotEmpty) 'username': node.username,
      if (node.credential.isNotEmpty) 'password': node.credential,
      if (node.tls) 'tls': _singBoxTls(node, buff),
    },
  };
  // Buff 拨号层：FastOpen/多路径/双栈竞速回退（sing-box dial 字段）。
  if (!node.protocol.isUdpNative) {
    if (buff.tcpFastOpen) outbound['tcp_fast_open'] = true;
    if (buff.tcpMultiPath) outbound['tcp_multi_path'] = true;
    if (buff.happyEyeballs) outbound['fallback_delay'] = '300ms';
    if (buff.ipv6Mode == 'block6') outbound['domain_strategy'] = 'ipv4_only';
    if (buff.ipv6Mode == 'allow6') outbound['domain_strategy'] = 'prefer_ipv6';
  }
  if (buffMuxActive(node, buff) &&
      (node.protocol == FrontProtocol.vmess ||
          node.protocol == FrontProtocol.vless ||
          node.protocol == FrontProtocol.trojan ||
          node.protocol == FrontProtocol.shadowsocks)) {
    outbound['multiplex'] = <String, Object?>{
      'enabled': true,
      'protocol': buff.muxProtocol,
      'max_connections': 4,
      'min_streams': 4,
      'padding': buff.noisePadding,
    };
  }
  if (node.protocol == FrontProtocol.shadowtls) {
    return <Map<String, Object?>>[
      outbound,
      <String, Object?>{
        'type': 'shadowtls',
        'tag': 'shadowtls',
        'server': node.server,
        'server_port': node.port,
        'version':
            int.tryParse(node.extra['shadowtls_version'] ?? '') ?? 3,
        if ((node.extra['shadowtls_password'] ?? '').isNotEmpty)
          'password': node.extra['shadowtls_password'],
        'tls': <String, Object?>{
          'enabled': true,
          'server_name': node.sni.isNotEmpty ? node.sni : node.server,
          if (node.insecure) 'insecure': true,
          if (node.fingerprint.isNotEmpty)
            'utls': <String, Object?>{
              'enabled': true,
              'fingerprint': node.fingerprint,
            },
        },
      },
    ];
  }
  return <Map<String, Object?>>[outbound];
}

/// sing-box 1.13+ 的 WireGuard 是 endpoint（旧 outbound 形式已移除）。
Map<String, Object?> _singBoxWireGuardEndpoint(FrontNode node, [BuffSettings buff = const BuffSettings()]) {
  final reserved = <int>[
    for (final part in (node.extra['reserved'] ?? '').split(','))
      if (int.tryParse(part.trim()) != null) int.parse(part.trim()),
  ];
  final allowedIps = <String>[
    for (final part in (node.extra['allowed_ips'] ?? '').split(','))
      if (part.trim().isNotEmpty) part.trim(),
  ];
  return <String, Object?>{
    'type': 'wireguard',
    'tag': 'proxy',
    'mtu': buff.wgMtu > 0 ? buff.wgMtu : (int.tryParse(node.extra['mtu'] ?? '') ?? 1408),
    'address': <String>[
      for (final part in (node.extra['address'] ?? '').split(','))
        if (part.trim().isNotEmpty) part.trim(),
    ],
    'private_key': node.credential,
    'peers': <Object?>[
      <String, Object?>{
        'address': node.server,
        'port': node.port,
        'public_key': node.extra['public_key'] ?? '',
        if ((node.extra['pre_shared_key'] ?? '').isNotEmpty)
          'pre_shared_key': node.extra['pre_shared_key'],
        'allowed_ips': allowedIps.isEmpty
            ? <String>['0.0.0.0/0', '::/0']
            : allowedIps,
        if (reserved.length == 3) 'reserved': reserved,
        'persistent_keepalive_interval': buff.wgKeepalive,
      },
    ],
  };
}

Map<String, Object?> _singBoxConfig(
  FrontNode node,
  String dohUrl,
  int listenPort, [
  BuffSettings buff = const BuffSettings(),
]) {
  final isWireGuard = node.protocol == FrontProtocol.wireguard;
  // sing-box 1.14 已移除旧 DNS address 格式、入站 sniff 字段与
  // independent_cache，写旧格式核心直接退出码 1。必须用新格式：
  // DNS server type https + server/path，sniff 改 route rule action。
  final doh = Uri.tryParse(dohUrl);
  return <String, Object?>{
    'log': <String, Object?>{'level': 'warn', 'timestamp': true},
    'dns': <String, Object?>{
      'servers': <Object?>[
        <String, Object?>{
          'type': 'https',
          'tag': 'doh',
          'server': (doh != null && doh.host.isNotEmpty)
              ? doh.host
              : 'cloudflare-dns.com',
          if (doh != null && doh.path.isNotEmpty) 'path': doh.path,
          // 经前置节点解析：防本地明文泄漏，解析视角与出口一致。
          if (buff.dnsLeakProtect) 'detour': 'proxy',
          'domain_resolver': 'local',
        },
        // 双 DNS 备用：主 DoH 挂时有第二家（经同一前置，不泄漏）。
        if (buff.dnsRace)
          <String, Object?>{
            'type': 'https',
            'tag': 'doh2',
            'server': (doh?.host ?? '') == 'dns.google'
                ? 'cloudflare-dns.com'
                : 'dns.google',
            'path': '/dns-query',
            if (buff.dnsLeakProtect) 'detour': 'proxy',
            'domain_resolver': 'local',
          },
        <String, Object?>{'type': 'local', 'tag': 'local'},
      ],
      'final': 'doh',
      'strategy': switch (buff.ipv6Mode) {
        'block6' => 'ipv4_only',
        'allow6' => 'prefer_ipv6',
        _ => 'prefer_ipv4',
      },
    },
    'inbounds': <Object?>[
      <String, Object?>{
        'type': 'socks',
        'tag': 'in',
        'listen': frontCoreListenAddress,
        'listen_port': listenPort,
      },
    ],
    if (isWireGuard)
      'endpoints': <Object?>[_singBoxWireGuardEndpoint(node, buff)],
    'outbounds': <Object?>[
      if (!isWireGuard) ..._singBoxOutbounds(node, buff),
      <String, Object?>{'type': 'direct', 'tag': 'direct'},
    ],
    'route': <String, Object?>{
      'rules': <Object?>[
        if (buff.sniff)
          <String, Object?>{'action': 'sniff', 'timeout': '300ms'},
        if (buff.ipv6Mode == 'block6')
          <String, Object?>{'ip_version': 6, 'action': 'reject'},
      ],
      'final': 'proxy',
      'auto_detect_interface': true,
      'default_domain_resolver': 'local',
    },
  };
}

Map<String, Object?> _xrayStreamSettings(FrontNode node, [BuffSettings buff = const BuffSettings()]) {
  final invalid = validateTransport(node, CoreKind.xray);
  if (invalid != null) throw UnsupportedError(invalid);
  final security = node.isReality
      ? 'reality'
      : (node.tls ? 'tls' : 'none');
  // XHTTP extra：订阅 extra JSON + 独立 padding 参数合并。
  Map<String, Object?>? xhttpExtra;
  if (node.transport == 'xhttp') {
    final base = _xhttpExtra(node.extra['extra']);
    xhttpExtra = <String, Object?>{
      if (base is Map)
        for (final e in base.entries) '${e.key}': e.value,
      if ((node.extra['x-padding-bytes'] ?? node.extra['xPaddingBytes'] ?? '').isNotEmpty)
        'xPaddingBytes': node.extra['x-padding-bytes'] ?? node.extra['xPaddingBytes']
      else if (buff.noisePadding)
        'xPaddingBytes': '100-1000',
      if ((node.extra['sc-max-each-post-bytes'] ?? '').isNotEmpty)
        'scMaxEachPostBytes': int.tryParse(node.extra['sc-max-each-post-bytes']!) ?? node.extra['sc-max-each-post-bytes'],
      if ((node.extra['sc-min-posts-interval-ms'] ?? '').isNotEmpty)
        'scMinPostsIntervalMs': int.tryParse(node.extra['sc-min-posts-interval-ms']!) ?? node.extra['sc-min-posts-interval-ms'],
      if ((node.extra['sc-max-buffered-posts'] ?? '').isNotEmpty)
        'scMaxBufferedPosts': int.tryParse(node.extra['sc-max-buffered-posts']!) ?? node.extra['sc-max-buffered-posts'],
    };
    if (xhttpExtra.isEmpty) xhttpExtra = null;
  }
  final ed = int.tryParse(node.extra['max_early_data'] ?? node.extra['ed'] ?? '') ?? (buff.wsEarlyData ? 2048 : null);
  final fp = buff.utls.isNotEmpty ? buff.utls : node.fingerprint;
  return <String, Object?>{
    'network': switch (node.transport) {
      'ws' => 'ws',
      'grpc' => 'grpc',
      'h2' => 'h2',
      'httpupgrade' => 'httpupgrade',
      'xhttp' => 'xhttp',
      'kcp' => 'kcp',
      'quic' => 'quic',
      _ => 'tcp',
    },
    'security': security,
    if (security == 'tls')
      'tlsSettings': <String, Object?>{
        if (node.sni.isNotEmpty) 'serverName': node.sni,
        if (node.insecure) 'allowInsecure': true,
        if (node.alpn.isNotEmpty) 'alpn': node.alpn,
        if (fp.isNotEmpty) 'fingerprint': fp,
        if (buff.ech && (node.extra['ech'] ?? '').isNotEmpty)
          'echConfigList': node.extra['ech'],
      },
    if (security == 'reality')
      'realitySettings': <String, Object?>{
        if (node.sni.isNotEmpty) 'serverName': node.sni,
        'fingerprint': fp.isEmpty ? 'chrome' : fp,
        'publicKey': node.publicKey,
        'shortId': node.shortId,
        if (buff.spiderX) 'spiderX': (node.extra['spx'] ?? '').isNotEmpty ? node.extra['spx'] : '/',
      },
    if (node.transport == 'tcp' && node.extra['headerType'] == 'http')
      'tcpSettings': <String, Object?>{
        'header': <String, Object?>{
          'type': 'http',
          'request': <String, Object?>{
            'path': <String>[node.path.isEmpty ? '/' : node.path],
            if (node.host.isNotEmpty)
              'headers': <String, Object?>{
                'Host': <String>[node.host],
              },
          },
        },
      },
    if (node.transport == 'ws')
      'wsSettings': <String, Object?>{
        if (node.path.isNotEmpty) 'path': node.path,
        if (node.host.isNotEmpty) 'host': node.host,
        if (node.host.isNotEmpty)
          'headers': <String, Object?>{'Host': node.host},
        if (ed != null && ed > 0) 'maxEarlyData': ed,
        if ((node.extra['early_data_header_name'] ?? '').isNotEmpty)
          'earlyDataHeaderName': node.extra['early_data_header_name']
        else if (buff.wsEarlyData)
          'earlyDataHeaderName': 'Sec-WebSocket-Protocol',
      },
    if (node.transport == 'grpc')
      'grpcSettings': <String, Object?>{
        if (node.path.isNotEmpty) 'serviceName': node.path,
        if ((node.extra['authority'] ?? '').isNotEmpty)
          'authority': node.extra['authority'],
        'multiMode': buff.grpcMultiMode || node.extra['mode'] == 'multi',
        'idle_timeout': int.tryParse(node.extra['idle_timeout'] ?? '') ?? (buff.keepalive == 'aggressive' ? 30 : buff.keepalive == 'off' ? 120 : 60),
        'health_check_timeout': 20,
        'permit_without_stream': true,
        'initial_windows_size': 1048576,
      },
    if (node.transport == 'xhttp')
      'xhttpSettings': <String, Object?>{
        if (node.path.isNotEmpty) 'path': node.path,
        if (node.host.isNotEmpty) 'host': node.host,
        'mode': (node.extra['mode'] ?? '').isEmpty ? 'auto' : node.extra['mode'],
        if (xhttpExtra != null) 'extra': xhttpExtra,
      },
    if (node.transport == 'httpupgrade')
      'httpupgradeSettings': <String, Object?>{
        if (node.host.isNotEmpty) 'host': node.host,
        if (node.path.isNotEmpty) 'path': node.path,
        if (node.host.isNotEmpty)
          'headers': <String, Object?>{'Host': node.host},
      },
    if (node.transport == 'h2')
      'httpSettings': <String, Object?>{
        if (node.host.isNotEmpty) 'host': <String>[node.host],
        if (node.path.isNotEmpty) 'path': node.path,
      },
    if (node.transport == 'kcp')
      'kcpSettings': <String, Object?>{
        'mtu': int.tryParse(node.extra['mtu'] ?? '') ?? (buff.mtu > 0 ? buff.mtu - 50 : 1350),
        'tti': int.tryParse(node.extra['tti'] ?? '') ?? 50,
        'uplinkCapacity': int.tryParse(node.extra['uplinkCapacity'] ?? '') ?? 12,
        'downlinkCapacity': int.tryParse(node.extra['downlinkCapacity'] ?? '') ?? 100,
        'congestion': node.extra['congestion'] == 'true',
        'readBufferSize': 2,
        'writeBufferSize': 2,
        'header': <String, Object?>{
          'type': node.extra['headerType'] ?? 'none',
        },
        if ((node.extra['seed'] ?? '').isNotEmpty) 'seed': node.extra['seed'],
      },
    if (node.transport == 'quic')
      'quicSettings': <String, Object?>{
        'security': node.extra['quicSecurity'] ?? 'none',
        if ((node.extra['key'] ?? '').isNotEmpty) 'key': node.extra['key'],
        'header': <String, Object?>{
          'type': node.extra['headerType'] ?? 'none',
        },
      },
    // Buff sockopt：NoDelay/FastOpen/多路径/拥塞/MSS/保活/双栈竞速/分片链。
    'sockopt': <String, Object?>{
      if (buff.tcpFastOpen) 'tcpFastOpen': true,
      if (buff.tcpMultiPath) 'tcpMptcp': true,
      if (buff.congestion.isNotEmpty) 'tcpCongestion': buff.congestion,
      if (buff.mtu > 0) 'tcpMaxSeg': buff.mtu - 40,
      if (buff.keepalive != 'off') ...<String, Object?>{
        'tcpKeepAliveInterval': buff.keepalive == 'aggressive' ? 15 : 30,
        'tcpKeepAliveIdle': buff.keepalive == 'aggressive' ? 60 : 300,
      },
      if (buff.happyEyeballs)
        'happyEyeballs': <String, Object?>{
          'prioritizeIPv6': buff.ipv6Mode == 'allow6',
          'tryDelayMs': 250,
          'maxConcurrentTry': 4,
        },
      if (buff.ipv6Mode == 'block6') 'domainStrategy': 'UseIPv4',
      if (buff.tlsFragment != 'off' && !node.protocol.isUdpNative)
        'dialerProxy': 'fragment',
    },
  };
}

/// XHTTP 的 extra 参数是 JSON 对象字符串；解析不了就丢弃，不造假。
Object? _xhttpExtra(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map ? decoded : null;
  } on Object {
    return null;
  }
}

Map<String, Object?> _xrayOutbound(FrontNode node, [BuffSettings buff = const BuffSettings()]) {
  if (node.protocol.singBoxOnly) {
    // routeCore 已保证不会走到这里；真走到就明确报错，不生成假配置。
    throw UnsupportedError(
      '${node.protocol.label} 只有 sing-box 支持，不能用 Xray 生成配置',
    );
  }
  final server = <String, Object?>{
    'address': node.server,
    'port': node.port,
  };
  final outbound = switch (node.protocol) {
    FrontProtocol.shadowsocks => <String, Object?>{
      'tag': 'proxy',
      'protocol': 'shadowsocks',
      'settings': <String, Object?>{
        'servers': <Object?>[
          <String, Object?>{
            ...server,
            'method': node.method,
            'password': node.credential,
          },
        ],
      },
    },
    FrontProtocol.vmess => <String, Object?>{
      'tag': 'proxy',
      'protocol': 'vmess',
      'settings': <String, Object?>{
        'vnext': <Object?>[
          <String, Object?>{
            ...server,
            'users': <Object?>[
              <String, Object?>{
                'id': node.credential,
                'alterId': node.alterId,
                'security': node.method.isEmpty ? 'auto' : node.method,
              },
            ],
          },
        ],
      },
      'streamSettings': _xrayStreamSettings(node, buff),
    },
    FrontProtocol.vless => <String, Object?>{
      'tag': 'proxy',
      'protocol': 'vless',
      'settings': <String, Object?>{
        'vnext': <Object?>[
          <String, Object?>{
            ...server,
            'users': <Object?>[
              <String, Object?>{
                'id': node.credential,
                'encryption': 'none',
                if (node.flow.isNotEmpty) 'flow': node.flow,
      if (node.method.isNotEmpty && node.method != 'none') 'encryption': node.method,
              },
            ],
          },
        ],
      },
      'streamSettings': _xrayStreamSettings(node, buff),
    },
    FrontProtocol.trojan => <String, Object?>{
      'tag': 'proxy',
      'protocol': 'trojan',
      'settings': <String, Object?>{
        'servers': <Object?>[
          <String, Object?>{...server, 'password': node.credential},
        ],
      },
      'streamSettings': _xrayStreamSettings(node, buff),
    },
    FrontProtocol.socks5 || FrontProtocol.http => <String, Object?>{
      'tag': 'proxy',
      'protocol': node.protocol == FrontProtocol.socks5 ? 'socks' : 'http',
      'settings': <String, Object?>{
        'servers': <Object?>[
          <String, Object?>{
            ...server,
            if (node.username.isNotEmpty)
              'users': <Object?>[
                <String, Object?>{
                  'user': node.username,
                  'pass': node.credential,
                },
              ],
          },
        ],
      },
      if (node.tls) 'streamSettings': _xrayStreamSettings(node, buff),
    },
    FrontProtocol.wireguard => <String, Object?>{
      'tag': 'proxy',
      'protocol': 'wireguard',
      'settings': <String, Object?>{
        'secretKey': node.credential,
        'address': <String>[
          for (final part in (node.extra['address'] ?? '').split(','))
            if (part.trim().isNotEmpty) part.trim(),
        ],
        'peers': <Object?>[
          <String, Object?>{
            'publicKey': node.extra['public_key'] ?? '',
            if ((node.extra['pre_shared_key'] ?? '').isNotEmpty)
              'preSharedKey': node.extra['pre_shared_key'],
            'endpoint': node.server.contains(':')
                ? '[${node.server}]:${node.port}'
                : '${node.server}:${node.port}',
            'allowedIPs': <String>[
              for (final part
                  in (node.extra['allowed_ips'] ?? '0.0.0.0/0,::/0').split(','))
                if (part.trim().isNotEmpty) part.trim(),
            ],
            'keepAlive': buff.wgKeepalive,
          },
        ],
        'mtu': buff.wgMtu > 0 ? buff.wgMtu : (int.tryParse(node.extra['mtu'] ?? '') ?? 1408),
        if ((node.extra['reserved'] ?? '').isNotEmpty)
          'reserved': <int>[
            for (final part in node.extra['reserved']!.split(','))
              if (int.tryParse(part.trim()) != null) int.parse(part.trim()),
          ],
      },
    },
    FrontProtocol.hysteria2 ||
    FrontProtocol.tuic ||
    FrontProtocol.hysteria ||
    FrontProtocol.anytls ||
    FrontProtocol.shadowtls ||
    FrontProtocol.naive ||
    FrontProtocol.ssh => throw UnsupportedError(
      '${node.protocol.label} 只有 sing-box 支持',
    ),
  };
  if (buffMuxActive(node, buff)) {
    outbound['mux'] = <String, Object?>{
      'enabled': true,
      'concurrency': 8,
      'xudpConcurrency': 16,
      'xudpProxyUDP443': 'reject',
    };
  }
  return outbound;
}

Map<String, Object?> _xrayConfig(
  FrontNode node,
  String dohUrl,
  int listenPort, [
  BuffSettings buff = const BuffSettings(),
]) => <String, Object?>{
  'log': <String, Object?>{'loglevel': 'warning'},
  'dns': <String, Object?>{
    'servers': <Object?>[
      <String, Object?>{'address': dohUrl, 'skipFallback': false},
      // 双 DNS 并行竞速/备用（第二家 DoH）。
      if (buff.dnsRace)
        <String, Object?>{
          'address': dohUrl.contains('dns.google')
              ? 'https://cloudflare-dns.com/dns-query'
              : 'https://dns.google/dns-query',
          'skipFallback': false,
        },
    ],
    'queryStrategy': switch (buff.ipv6Mode) {
      'allow6' => 'UseIP',
      _ => 'UseIPv4',
    },
  },
  'inbounds': <Object?>[
    <String, Object?>{
      'tag': 'in',
      'listen': frontCoreListenAddress,
      'port': listenPort,
      'protocol': 'socks',
      'settings': <String, Object?>{
        'auth': 'noauth',
        'udp': true,
        'ip': frontCoreListenAddress,
      },
      'sniffing': <String, Object?>{
        'enabled': buff.sniff,
        'destOverride': <String>['http', 'tls', 'quic'],
        'routeOnly': true,
      },
    },
  ],
  'outbounds': <Object?>[
    _xrayOutbound(node, buff),
    // TLS 分片链：proxy 经 freedom fragment 分片 ClientHello（抗 SNI 识别）。
    if (buff.tlsFragment != 'off' && !node.protocol.isUdpNative)
      <String, Object?>{
        'tag': 'fragment',
        'protocol': 'freedom',
        'settings': <String, Object?>{
          'fragment': <String, Object?>{
            'packets': 'tlshello',
            'length': buff.tlsFragment == 'strong' ? '10-30' : '40-80',
            'interval': buff.tlsFragment == 'strong' ? '10-20' : '5-10',
          },
          'noises': buff.noisePadding
              ? <Object?>[
                  <String, Object?>{
                    'type': 'rand',
                    'packet': '10-20',
                    'delay': '10-16',
                  },
                ]
              : <Object?>[],
        },
        'streamSettings': <String, Object?>{
          'sockopt': <String, Object?>{
            if (buff.tcpFastOpen) 'tcpFastOpen': true,
            if (buff.congestion.isNotEmpty) 'tcpCongestion': buff.congestion,
          },
        },
      },
    <String, Object?>{'tag': 'dns-out', 'protocol': 'dns'},
    <String, Object?>{'tag': 'direct', 'protocol': 'freedom'},
  ],
  'policy': <String, Object?>{
    'levels': <String, Object?>{
      '0': <String, Object?>{'connIdle': buff.keepalive == 'aggressive' ? 600 : 300, 'uplinkOnly': 1, 'downlinkOnly': 1},
    },
  },
  'routing': <String, Object?>{
    'domainStrategy': 'IPIfNonMatch',
    'rules': <Object?>[
      // 53 端口交给内置 DNS（DoH），不让明文 DNS 从本地出去。
      <String, Object?>{
        'type': 'field',
        'inboundTag': <String>['in'],
        'port': '53',
        'outboundTag': 'dns-out',
      },
      <String, Object?>{
        'type': 'field',
        'inboundTag': <String>['in'],
        'network': 'tcp,udp',
        'outboundTag': 'proxy',
      },
    ],
  },
};

// ---------------------------------------------------------------------------
// 错误中心目录
// ---------------------------------------------------------------------------

/// 一键修复动作 id。错误中心页面按 id 真实执行：
/// clear_cache 只清缓存；open_* 跳转现有页面；tutorial 只给分步教程。
abstract final class ErrorFixAction {
  static const String clearCache = 'clear_cache';
  static const String openDiagnostics = 'open_diagnostics';
  static const String openFrontProxy = 'open_front_proxy';
  static const String openAdvanced = 'open_advanced';
  static const String tutorial = 'tutorial';
}

/// 一条常见错误：中文原因 + 可选一键修复 + 分步教程。
class ErrorGuide {
  const ErrorGuide({
    required this.id,
    required this.title,
    required this.cause,
    required this.fixActionId,
    required this.fixLabel,
    required this.steps,
  });

  final String id;
  final String title;
  final String cause;

  /// [ErrorFixAction] 之一。
  final String fixActionId;

  /// 一键按钮文案；tutorial 类显示「看教程」。
  final String fixLabel;
  final List<String> steps;

  bool get hasOneTapFix => fixActionId != ErrorFixAction.tutorial;
}

const List<ErrorGuide> errorGuides = <ErrorGuide>[
  ErrorGuide(
    id: 'system_proxy_mismatch',
    title: '系统代理不一致（开了没生效 / 关了还在走代理）',
    cause:
        'Mono 保存的系统代理开关与操作系统当前实际设置对不上，常见于其他代理软件改过系统代理、'
        '或 Mono 异常退出后没来得及还原。浏览器走不走代理取决于系统设置，所以表现忽好忽坏。',
    fixActionId: ErrorFixAction.openDiagnostics,
    fixLabel: '去诊断页核对',
    steps: <String>[
      '打开「运行完整诊断」，看「系统代理」一项是否提示不一致。',
      '若不一致，在 Mono 里把系统代理开关关掉再重新打开，让它重新写入系统设置。',
      '仍不行：检查其他代理软件（Clash、v2rayN 等）是否也在改系统代理，先退出它们。',
      'Windows 可在「设置 → 网络和 Internet → 代理」确认地址是否为 Mono 显示的本地端口；'
          '安卓检查当前 Wi-Fi 的代理设置应为「无」或 Mono 的本地端口。',
      '改完重启浏览器再试（部分浏览器会缓存旧代理设置）。',
    ],
  ),
  ErrorGuide(
    id: 'kill_switch_blocking',
    title: 'Kill Switch 拦截导致断网',
    cause:
        'Kill Switch 在隧道未连通时阻断全部流量防泄漏。隧道断开、切换网络或前置节点失效时，'
        '它会把正常上网也一起拦住，看起来像「连上 Wi-Fi 却没网」。',
    fixActionId: ErrorFixAction.tutorial,
    fixLabel: '看教程',
    steps: <String>[
      '先确认 Mono 首页状态：若隧道是断开/重连中，Kill Switch 拦截是预期行为。',
      '点「连接」等隧道恢复，网络会自动放行。',
      '若隧道连不上又急需上网：到「设置」临时关闭 Kill Switch（关闭期间流量可能直连，注意场合）。',
      '前置代理开启时，先确认机场节点可用——前置断了，WARP 隧道也建不起来，Kill Switch 会一直拦。',
      '恢复后记得把 Kill Switch 重新打开。',
    ],
  ),
  ErrorGuide(
    id: 'dns_bypass_leak',
    title: 'DNS 跳过隧道（泄漏 / 解析与出口不一致）',
    cause:
        'DNS 查询没走隧道或前置节点，而是从本地运营商出去：会暴露访问域名，'
        '解析结果还可能与出口地区不一致，导致某些站点打开异常或被判定地区不符。',
    fixActionId: ErrorFixAction.openAdvanced,
    fixLabel: '去高级设置改 DNS',
    steps: <String>[
      '到「高级设置」的 DNS 区，确认 WARP DNS 不是「系统」或明文本地 DNS。',
      '推荐选 DoH 预设（如 Cloudflare 1.1.1.1 的 https://cloudflare-dns.com/dns-query），'
          '查询加密且经隧道/前置解析。',
      '安卓检查「私人 DNS」设置：若设了第三方 DoT 主机名，可能绕过 Mono，改回自动或关闭。',
      '浏览器若开了自带的安全 DNS（DoH），确认它没有指向本地运营商的解析器。',
      '改完运行一次完整诊断，确认 DNS 项不再报警。',
    ],
  ),
  ErrorGuide(
    id: 'cache_corrupt',
    title: '缓存损坏（界面数据错乱 / 旧节点列表不刷新）',
    cause:
        '本地缓存（测速/检查时间戳、临时文件等）损坏或与新版本不兼容时，'
        '会出现列表不刷新、状态显示陈旧等问题。清缓存只删缓存类数据，'
        '不动账号、订阅和设置。',
    fixActionId: ErrorFixAction.clearCache,
    fixLabel: '一键清缓存',
    steps: <String>[
      '点「一键清缓存」，确认弹窗说明的范围（只清缓存，不动账号/订阅/设置）。',
      '清完重启 Mono，让缓存重新生成。',
      '若问题依旧，再考虑「关于」页的清除全部数据——那会删账号，务必先确认有备份。',
    ],
  ),
  ErrorGuide(
    id: 'endpoint_unreachable_udp_blocked',
    title: '端点不可达 / UDP 被封（一直连接中）',
    cause:
        'WARP 端点连不上，或当前网络封锁/限制 UDP（校园网、公司网、部分运营商常见）。'
        'MASQUE/QUIC 依赖 UDP，被封时表现为长时间「连接中」或反复重连。',
    fixActionId: ErrorFixAction.openFrontProxy,
    fixLabel: '去开前置代理',
    steps: <String>[
      '先换个网络试（如手机热点），确认是不是当前网络的问题。',
      '开启前置代理：本地→机场节点→WARP，WARP 流量先经机场节点出去，'
          '可绕过本地对 UDP/端点的封锁（机场节点选 TCP 类协议如 VLESS+WS/TLS 更稳）。',
      '在「高级设置」切换传输策略或端点预设，换一组端点再连。',
      '检查系统时间是否准确（见「证书/时间」一条），时间偏差也会让握手失败。',
      '仍不行就运行完整诊断，把端点连通性结果发出来排查。',
    ],
  ),
  ErrorGuide(
    id: 'tun_residue',
    title: 'TUN 残留（断开后仍无网 / 路由错乱）',
    cause:
        'Mono 异常退出后，虚拟网卡或路由表条目没清干净：流量还被导向已不存在的 TUN，'
        '表现为断开代理后依然上不了网，或只有部分站点通。',
    fixActionId: ErrorFixAction.tutorial,
    fixLabel: '看教程',
    steps: <String>[
      '先重新打开 Mono，连接一次再正常断开，让它自己回收 TUN 与路由。',
      'Windows：设备管理器里若残留 Mono/Wintun 虚拟网卡且状态异常，禁用再启用；'
          '或以管理员身份运行 ipconfig /flushdns 后重启网络适配器。',
      '安卓：到系统「设置 → 网络 → VPN」确认没有残留的常开 VPN，必要时忘记该 VPN 配置后重连。',
      '最后手段：重启设备，路由表会完全重建。',
      '恢复后运行完整诊断确认路由项正常。',
    ],
  ),
  ErrorGuide(
    id: 'port_in_use',
    title: '本地端口被占用（前置核心/本地代理起不来）',
    cause:
        '前置核心要监听 127.0.0.1:2080（或本地 SOCKS/HTTP 端口），'
        '若被其他代理软件或上一个没退干净的核心占用，新进程绑不上端口就会启动失败。',
    fixActionId: ErrorFixAction.openDiagnostics,
    fixLabel: '去诊断页查端口',
    steps: <String>[
      '运行完整诊断，看端口占用项指出的是哪个程序。',
      '退出占用端口的其他代理软件（Clash、v2rayN、旧版核心进程等）。',
      'Windows 可在任务管理器结束残留的 sing-box.exe / xray.exe 后再启用前置代理。',
      '安卓上确认没有另一个 VPN/代理应用在后台占用。',
      '回到前置代理页重新启用，状态行应显示核心进程运行中。',
    ],
  ),
  ErrorGuide(
    id: 'cert_time',
    title: '证书错误 / 系统时间不对',
    cause:
        'TLS 握手要校验证书有效期，系统时间偏差过大（手动改过时间、时区错乱、双系统时钟不一致）'
        '会让所有 TLS 连接报证书错误，前置节点与 WARP 都连不上。',
    fixActionId: ErrorFixAction.tutorial,
    fixLabel: '看教程',
    steps: <String>[
      '到系统设置开启「自动设置时间」和「自动设置时区」，让时间与网络同步。',
      'Windows：设置 → 时间和语言 → 日期和时间 → 立即同步。',
      '安卓：设置 → 系统 → 日期和时间 → 自动确定日期和时间。',
      '若机场节点本身证书过期/自签，换节点或联系机场；不要长期开「跳过证书校验」。',
      '时间修正后重启 Mono 再连接。',
    ],
  ),
  ErrorGuide(
    id: 'subscription_invalid',
    title: '订阅失效（拉取失败 / 节点为空）',
    cause:
        '订阅链接过期、流量用完、机场换了域名，或链接被复制时截断，都会让拉取失败或解析出 0 个节点。'
        '订阅 URL 含凭据，只保存在本机，不会上传。',
    fixActionId: ErrorFixAction.openFrontProxy,
    fixLabel: '去前置代理刷新',
    steps: <String>[
      '到前置代理页重新点「拉取订阅」，看报错是网络问题还是链接问题。',
      '登录机场官网确认订阅未过期、流量未用完，必要时重置订阅链接后重新导入。',
      '复制链接时确认完整（不要带空格/换行截断），或改用「粘贴剪贴板」导入。',
      '机场若提供 Clash 订阅与通用订阅两种，优先通用（base64）或 Clash 均可，本页都支持。',
      '拉取成功后重新选一个节点再启用前置。',
    ],
  ),
  ErrorGuide(
    id: 'front_core_failed',
    title: '前置核心启动失败（sing-box / Xray 起不来）',
    cause:
        '核心二进制缺失、节点配置不被该核心支持（如用 Xray 跑 hy2/tuic/anytls）、'
        '或端口被占用，都会让前置核心进程秒退。hy2/tuic/anytls/shadowtls/naive/ssh 已强制路由到 sing-box，XHTTP 节点强制走 Xray。',
    fixActionId: ErrorFixAction.openFrontProxy,
    fixLabel: '去前置代理检查',
    steps: <String>[
      '到前置代理页看状态行：它会如实显示核心未启动/启动失败原因，不会假装已启动。',
      '确认核心文件存在：Windows 应在程序同目录 cores\\sing-box.exe 或 cores\\xray.exe；'
          '缺失说明安装包不完整，重新安装完整包。',
      '换一个节点试：个别节点参数（如特殊 plugin）核心不支持时，换节点或换核心（节点菜单可指定）。',
      '检查 2080 端口是否被占用（见「本地端口被占用」一条）。',
      '安卓若提示「核心启动通道待接线」，说明该版本安卓核心尚未接通，先用直连 WARP 或 Windows 版。',
    ],
  ),
];

// ---------------------------------------------------------------------------
// OpenVPN 出口前置（机场前置 / WARP 前置）
// ---------------------------------------------------------------------------

/// 给 .ovpn 注入前置拨号与 TCP/UDP 优化，保留原 remote（只用配置里
/// 已公开的服务器/端口/协议，不猜测其它端口）。
/// [proxyHost]/[proxyPort] 为本地前置 SOCKS（机场核心 2080 或 WARP 1080）。
/// OpenVPN 的 socks-proxy 只对 TCP remote 生效；UDP remote 无法经
/// SOCKS5 UDP ASSOCIATE 由 OpenVPN 自身承载，如实标注并建议改用
/// 配置中已有的 TCP remote（若有）或 WARP 前置链式出口。
String buildOpenVpnFrontConfig(String ovpn, {required int proxyPort, String proxyHost = '127.0.0.1', BuffSettings buff = const BuffSettings()}) {
  final lines = ovpn.split(_lineBreaks).where((l) {
    final t = l.trim().toLowerCase();
    return !t.startsWith('socks-proxy') && !t.startsWith('http-proxy') &&
        !t.startsWith('tcp-nodelay') && !t.startsWith('sndbuf') &&
        !t.startsWith('rcvbuf') && !t.startsWith('mssfix') &&
        !t.startsWith('keepalive') && !t.startsWith('persist-') &&
        !t.startsWith('reneg-sec') && !t.startsWith('connect-retry') &&
        !t.startsWith('resolv-retry') && !t.startsWith('explicit-exit-notify') &&
        !t.startsWith('fast-io') && !t.startsWith('replay-window') &&
        !t.startsWith('tun-mtu') && !t.startsWith('fragment') &&
        !t.startsWith('auth-retry') && !t.startsWith('server-poll-timeout');
  }).toList();
  final isTcp = lines.any((l) => RegExp(r'^\s*proto\s+tcp', caseSensitive: false).hasMatch(l));
  final isUdp = lines.any((l) => RegExp(r'^\s*proto\s+udp', caseSensitive: false).hasMatch(l));
  final out = StringBuffer()
    ..writeln('# ゼロ generated: front-proxy OpenVPN (published remote only)')
    ..writeln(lines.join('\n').trim())
    ..writeln()
    ..writeln('connect-retry ${buff.reconnect == 'aggressive' ? 1 : 2} ${buff.reconnect == 'aggressive' ? 5 : 10}')
    ..writeln('connect-retry-max ${buff.reconnect == 'off' ? 1 : 5}')
    ..writeln('resolv-retry ${buff.reconnect == 'off' ? 0 : 5}')
    // socket buffers: UDP 高带宽时延积下显著减少丢包；系统上限更低时 OpenVPN 自动取小。
    ..writeln('sndbuf ${buff.ovpnBufKb * 1024}')
    ..writeln('rcvbuf ${buff.ovpnBufKb * 1024}');
  if (buff.ovpnPersist) {
    out
      ..writeln('persist-tun')
      ..writeln('persist-key');
  }
  if (buff.ovpnReneg >= 0) out.writeln('reneg-sec ${buff.ovpnReneg}');
  if (buff.ovpnAuthRetry) out.writeln('auth-retry nointeract');
  if (buff.ovpnServerPoll > 0) {
    out.writeln('server-poll-timeout ${buff.ovpnServerPoll}');
  }
  if (isUdp) {
    out
      // UDP: 快保活早发现断线；fast-io 减少系统调用（非 Windows 有效，Windows 忽略报错风险低故仅注释说明）。
      ..writeln('keepalive ${buff.keepalive == 'aggressive' ? '3 15' : buff.keepalive == 'off' ? '30 120' : '5 30'}');
    if (buff.ovpnExplicitExit) out.writeln('explicit-exit-notify 1');
    if (buff.ovpnReplay) out.writeln('replay-window 256 60');
    out
      // tun-mtu + mssfix: 给前置封装留余量，避免外层分片（分片是 UDP 被墙/丢包重灾区）。
      // 不写 fragment：与 DCO 冲突且现代链路靠 mssfix 即可。
      ..writeln('tun-mtu ${buff.mtu > 0 ? buff.mtu : 1400}')
      ..writeln('mssfix ${(buff.mtu > 0 ? buff.mtu : 1400) - 40}')
      ..writeln('# fast-io  # Linux/macOS 可取消注释；Windows 不支持')
      ..writeln('# NOTE: UDP remote cannot use socks-proxy. Use buildOpenVpnUdpRelay() local UDP relay via front core, or WARP-front chain exit.');
  } else {
    out
      ..writeln('keepalive ${buff.keepalive == 'aggressive' ? '5 30' : buff.keepalive == 'off' ? '30 180' : '10 60'}')
      ..writeln('mssfix ${buff.mtu > 0 ? buff.mtu : 1400}');
    if (isTcp) {
      if (buff.tcpNoDelay) out.writeln('tcp-nodelay');
      out.writeln('socks-proxy $proxyHost $proxyPort');
    }
  }
  return out.toString();
}

/// 机场→OpenVPN(UDP) 可行链路：OpenVPN 自身不能走 SOCKS5 UDP，
/// 但本地 sing-box `direct` 入站可做 UDP 转发器：OpenVPN 连
/// 127.0.0.1:[relayPort]，sing-box 把 UDP 包经机场节点 outbound
/// 送到 .ovpn 里已公开的 remote。返回 (改写后的 ovpn, sing-box 配置)。
/// 仅改写第一个 remote；多 remote 时其余保留原样作直连备份需自行删除。
({String ovpn, Map<String, Object?> singBox})? buildOpenVpnUdpRelay(
  FrontNode node,
  String ovpn, {
  required String dohUrl,
  int relayPort = 11940,
  BuffSettings buff = const BuffSettings(),
}) {
  final m = RegExp(r'^\s*remote\s+(\S+)\s+(\d+)', multiLine: true).firstMatch(ovpn);
  if (m == null || node.protocol == FrontProtocol.wireguard) return null;
  final host = m.group(1)!;
  final port = int.parse(m.group(2)!);
  var rewritten = ovpn.replaceFirst(m.group(0)!, 'remote 127.0.0.1 $relayPort');
  rewritten = buildOpenVpnFrontConfig(rewritten, proxyPort: 0, buff: buff);
  final config = _singBoxConfig(node, dohUrl, 2080, buff);
  config['inbounds'] = <Object?>[
    ...(config['inbounds'] as List<Object?>),
    <String, Object?>{
      'type': 'direct',
      'tag': 'ovpn-udp-relay',
      'listen': '127.0.0.1',
      'listen_port': relayPort,
      'network': 'udp',
      'override_address': host,
      'override_port': port,
    },
  ];
  return (ovpn: rewritten, singBox: config);
}

bool openVpnIsTcp(String ovpn) =>
    RegExp(r'^\s*proto\s+tcp', caseSensitive: false, multiLine: true).hasMatch(ovpn);
