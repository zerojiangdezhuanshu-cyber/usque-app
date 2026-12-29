/// ゼロ OpenVPN 优化（Buff）模型 + DNS 预设 + 错误指南。
///
/// v1.0 起机场前置代理（订阅节点 / sing-box / Xray 前置核心）已整体移除，
/// Buff 只服务 OpenVPN 出口：直连 OpenVPN，或 WARP→OpenVPN 链式出口。
/// 铁律：只用 .ovpn 里已公开的 remote/端口/协议，绝不猜测未公开的
/// TCP/UDP 或端口；配置里没有的协议就是没有。
library;

// ---------------------------------------------------------------------------
// DNS 预设（高级设置 / 错误中心共用）
// ---------------------------------------------------------------------------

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
  DnsPreset(id: 'cloudflare', name: 'Cloudflare', plainV4: '1.1.1.1', plainV6: '2606:4700:4700::1111', dohUrl: 'https://cloudflare-dns.com/dns-query', dotHost: 'one.one.one.one', note: '速度快、不记录查询。'),
  DnsPreset(id: 'google', name: 'Google', plainV4: '8.8.8.8', plainV6: '2001:4860:4860::8888', dohUrl: 'https://dns.google/dns-query', dotHost: 'dns.google', note: '解析结果最全。'),
  DnsPreset(id: 'quad9', name: 'Quad9', plainV4: '9.9.9.9', plainV6: '2620:fe::fe', dohUrl: 'https://dns.quad9.net/dns-query', dotHost: 'dns.quad9.net', note: '带恶意域名拦截，隐私取向。'),
  DnsPreset(id: 'alidns', name: '阿里 AliDNS', plainV4: '223.5.5.5', plainV6: '2400:3200::1', dohUrl: 'https://dns.alidns.com/dns-query', dotHost: 'dns.alidns.com', note: '国内直连解析快。'),
  DnsPreset(id: 'dnspod', name: '腾讯 DNSPod', plainV4: '119.29.29.29', plainV6: '2402:4e00::', dohUrl: 'https://doh.pub/dns-query', dotHost: 'dot.pub', note: '国内直连解析快。'),
  DnsPreset(id: 'adguard', name: 'AdGuard', plainV4: '94.140.14.14', plainV6: '2a10:50c0::ad1:ff', dohUrl: 'https://dns.adguard-dns.com/dns-query', dotHost: 'dns.adguard-dns.com', note: '拦截广告/追踪域名。'),
  DnsPreset(id: 'opendns', name: 'OpenDNS', plainV4: '208.67.222.222', plainV6: '2620:119:35::35', dohUrl: 'https://doh.opendns.com/dns-query', dotHost: '', note: 'Cisco 运营，稳定。'),
  DnsPreset(id: 'nextdns', name: 'NextDNS', plainV4: '45.90.28.0', plainV6: '2a07:a8c0::', dohUrl: 'https://dns.nextdns.io/dns-query', dotHost: 'dns.nextdns.io', note: '公共端点；个人配置 ID 可填自定义。'),
  DnsPreset(id: 'mullvad', name: 'Mullvad', plainV4: '194.242.2.2', plainV6: '2a07:e340::2', dohUrl: 'https://dns.mullvad.net/dns-query', dotHost: 'dns.mullvad.net', note: '隐私取向，不记录。'),
  DnsPreset(id: 'controld', name: 'Control D', plainV4: '76.76.2.0', plainV6: '2606:1a40::', dohUrl: 'https://freedns.controld.com/p0', dotHost: 'p0.freedns.controld.com', note: '无过滤公共端点。'),
  DnsPreset(id: 'cleanbrowsing', name: 'CleanBrowsing', plainV4: '185.228.168.9', plainV6: '2a0d:2a00:1::2', dohUrl: 'https://security-filter-dns.cleanbrowsing.org/dns-query', dotHost: 'security-filter-dns.cleanbrowsing.org', note: '安全过滤档。'),
  DnsPreset(id: 'yandex', name: 'Yandex', plainV4: '77.88.8.8', plainV6: '2a02:6b8::feed:0ff', dohUrl: 'https://common.dot.dns.yandex.net/dns-query', dotHost: 'common.dot.dns.yandex.net', note: '备用解析。'),
  DnsPreset(id: 'custom', name: '自定义', plainV4: '', plainV6: '', dohUrl: '', dotHost: '', note: '自己填地址；DoH 需完整 https://…/dns-query。'),
];

DnsPreset dnsPresetById(String? id) => dnsPresets.firstWhere(
  (preset) => preset.id == id,
  orElse: () => dnsPresets.first,
);

// ---------------------------------------------------------------------------
// .ovpn 分析：只认配置里已公开的 remote / 协议
// ---------------------------------------------------------------------------

class OvpnRemote {
  const OvpnRemote(this.host, this.port, this.proto);
  final String host;
  final int port;

  /// 'tcp' / 'udp' / ''（配置未写明：未知就是未知，绝不猜 UDP）。
  final String proto;
  String get label => '$host:$port${proto.isEmpty ? '' : ' $proto'}';
}

/// OpenVPN 合法 proto token（严格整词匹配）：`tcpfoo`/`udpx` 这类
/// 前缀相似词不是已公开协议，不认。返回 'tcp'/'udp'/''（未知）。
String ovpnProtoFamily(String token) => switch (token.toLowerCase()) {
      'udp' || 'udp4' || 'udp6' => 'udp',
      'tcp' ||
      'tcp4' ||
      'tcp6' ||
      'tcp-client' ||
      'tcp4-client' ||
      'tcp6-client' ||
      'tcp-server' ||
      'tcp4-server' ||
      'tcp6-server' =>
        'tcp',
      _ => '',
    };

class OvpnAnalysis {
  const OvpnAnalysis({
    required this.remotes,
    required this.globalProto,
    required this.hasTlsCrypt,
    required this.hasTlsAuth,
    required this.hasComp,
    required this.cipher,
    this.dataCiphers = '',
    required this.hasRouteNopull,
    required this.hasRedirectGateway,
    required this.needsAuth,
  });

  final List<OvpnRemote> remotes;

  /// 全局 proto 指令：'tcp' / 'udp' / ''。
  final String globalProto;
  final bool hasTlsCrypt;
  final bool hasTlsAuth;
  final bool hasComp;

  /// `cipher` 指令原值（不含 data-ciphers 列表，两者分开记防混写）。
  final String cipher;

  /// `data-ciphers` 指令原值（冒号列表），无则 ''。
  final String dataCiphers;
  final bool hasRouteNopull;
  final bool hasRedirectGateway;
  final bool needsAuth;

  /// 配置实际公开的协议集合（remote 后缀 + 全局 proto）。
  Set<String> get publishedProtos {
    final set = <String>{};
    for (final r in remotes) {
      if (r.proto.isNotEmpty) set.add(r.proto);
    }
    if (globalProto.isNotEmpty) set.add(globalProto);
    return set;
  }

  bool get _hasTcp =>
      globalProto == 'tcp' || remotes.any((r) => r.proto == 'tcp');
  bool get _hasUdp =>
      globalProto == 'udp' || remotes.any((r) => r.proto == 'udp');

  /// 纯 TCP / 纯 UDP（双公开或未写明时两者皆 false，不猜）。
  bool get isTcp => _hasTcp && !_hasUdp;
  bool get isUdp => _hasUdp && !_hasTcp;

  /// 双公开 TCP+UDP（含 <connection> 分块公开）。
  bool get isDualProto => _hasTcp && _hasUdp;

  /// 有 remote 协议未写明且无全局 proto 可跟随：未知，不猜 UDP。
  bool get hasUnknownProto =>
      remotes.any((r) => r.proto.isEmpty) && globalProto.isEmpty;
}

final RegExp _lineBreaks = RegExp(r'\r?\n');
final RegExp _whitespace = RegExp(r'\s+');

OvpnAnalysis analyzeOvpn(String ovpn) {
  final remotes = <OvpnRemote>[];
  var globalProto = '';
  var cipher = '';
  var dataCiphers = '';
  var tlsCrypt = false, tlsAuth = false, comp = false;
  var nopull = false, redirect = false, auth = false;
  var inBlock = false;
  // <connection> 块内 proto 只作用于块内 remote（双块一 TCP 一 UDP
  // 是双公开），绝不写进 globalProto 互相覆盖。块内 proto 可在
  // remote 之后出现，先记下标、块结束时回填。
  var inConnection = false;
  var connectionProto = '';
  final connectionRemotes = <int>[];
  void closeConnection() {
    if (!inConnection) return;
    for (final i in connectionRemotes) {
      final r = remotes[i];
      if (r.proto.isEmpty && connectionProto.isNotEmpty) {
        remotes[i] = OvpnRemote(r.host, r.port, connectionProto);
      }
    }
    inConnection = false;
    connectionProto = '';
    connectionRemotes.clear();
  }

  for (final raw in ovpn.split(_lineBreaks)) {
    final line = raw.trim();
    final lower = line.toLowerCase();
    if (inBlock) {
      if (lower.startsWith('</')) inBlock = false;
      continue;
    }
    if (lower == '<connection>') {
      closeConnection();
      inConnection = true;
      continue;
    }
    if (lower == '</connection>') {
      closeConnection();
      continue;
    }
    if (lower.startsWith('<') && !lower.startsWith('</')) {
      if (lower.startsWith('<tls-crypt')) tlsCrypt = true;
      if (lower.startsWith('<tls-auth')) tlsAuth = true;
      inBlock = true;
      continue;
    }
    if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) {
      continue;
    }
    final parts = lower.split(_whitespace);
    // 块内只认 remote/proto，其余是该连接的专属指令，不污染全局分析。
    if (inConnection && parts.first != 'remote' && parts.first != 'proto') {
      continue;
    }
    switch (parts.first) {
      case 'remote':
        // remote host [port] [proto]：严格 token——未知词/重复端口/
        // 重复协议整行作废，不猜端口不猜协议。端口缺省 1194 是
        // OpenVPN 语法缺省（非猜测公开信息）。
        if (parts.length >= 2 && parts.length <= 4) {
          var port = 1194;
          var proto = '';
          var seenPort = false;
          var valid = true;
          for (final token in parts.skip(2)) {
            if (RegExp(r'^[0-9]+$').hasMatch(token)) {
              if (seenPort) valid = false;
              seenPort = true;
              port = int.tryParse(token) ?? -1;
            } else if (ovpnProtoFamily(token).isNotEmpty) {
              if (proto.isNotEmpty) valid = false;
              proto = ovpnProtoFamily(token);
            } else {
              valid = false;
            }
          }
          if (valid && port >= 1 && port <= 65535) {
            if (inConnection) connectionRemotes.add(remotes.length);
            remotes.add(OvpnRemote(parts[1], port, proto));
          }
        }
      case 'proto':
        if (parts.length == 2) {
          // 只认严格合法 token；未知值不是 UDP 证据，也不覆盖已认的。
          final family = ovpnProtoFamily(parts[1]);
          if (family.isNotEmpty) {
            if (inConnection) {
              connectionProto = family;
            } else {
              globalProto = family;
            }
          }
        }
      case 'cipher':
        if (parts.length >= 2) cipher = line.split(_whitespace)[1];
      case 'data-ciphers':
        if (parts.length >= 2) dataCiphers = line.split(_whitespace)[1];
      case 'tls-crypt':
      case 'tls-crypt-v2':
        tlsCrypt = true;
      case 'tls-auth':
        tlsAuth = true;
      case 'comp-lzo':
      case 'compress':
        comp = true;
      case 'route-nopull':
        nopull = true;
      case 'redirect-gateway':
        redirect = true;
      case 'auth-user-pass':
        auth = true;
    }
  }
  closeConnection();
  return OvpnAnalysis(
    remotes: remotes,
    globalProto: globalProto,
    hasTlsCrypt: tlsCrypt,
    hasTlsAuth: tlsAuth,
    hasComp: comp,
    cipher: cipher,
    dataCiphers: dataCiphers,
    hasRouteNopull: nopull,
    hasRedirectGateway: redirect,
    needsAuth: auth,
  );
}

// ---------------------------------------------------------------------------
// OpenVPN Buff 设置
// ---------------------------------------------------------------------------

/// 全部 OpenVPN 优化开关。单选字段天然互斥；跨项冲突由 [ovpnBuffConflicts]
/// 提示，生成配置时自动跳过不兼容项，不写假指令。
class OvpnBuffSettings {
  const OvpnBuffSettings({
    this.preset = 'allround', // 默认综合
    this.mode = 'warp', // warp=WARP→OpenVPN / direct=直连 OpenVPN
    this.preferProto = 'auto', // auto/tcp/udp（仅配置双公开时生效）
    this.remoteRandom = false,
    this.bufKb = 2048, // sndbuf/rcvbuf 2M 吞吐
    this.mtu = 1400, // tun-mtu+mssfix，0=不写
    this.mssfix = true,
    this.keepalive = 'normal', // off/normal/aggressive
    this.inactiveSec = 0, // 0=不写
    this.reconnect = 'aggressive', // 断线快恢复（日常稳定） // off/normal/aggressive
    this.connectTimeout = 15,
    this.handWindow = 120, // 握手窗口宽容，弱网不误杀
    this.tranWindow = 3600,
    this.serverPoll = 5, // 0=不写
    this.authRetry = true,
    this.reneg = 0, // -1=默认不写 / 0=不断 / 3600
    this.persist = true,
    this.explicitExit = true,
    this.replay = true,
    this.tcpNoDelay = true,
    this.fastIo = true, // 仅注释（Windows 不支持）
    this.float = true, // NAT 重绑不断线
    this.nobind = true,
    this.localPort = 0, // 0=不绑定
    this.dco = 'auto', // auto/off(disable-dco)
    this.cipherNegotiate = true,
    this.stripComp = true,
    this.dnsLeak = true,
    this.routeMode = 'keep', // keep/redirect
    this.ipv6Mode = 'keep', // keep/block
    this.killSwitch = true,
    this.verb = 3,
    this.probeFirst = true, // 拨号前探测 remote 并按可达/延迟排序
    this.dialStrategy = 'ranked', // ranked 探测排序快切 / sequential 顺序 / random 随机
    this.cipherPref = 'negotiate', // negotiate/aesgcm/chacha/keep
    this.dnsFast = true, // dhcp-option 快速 DNS（覆盖服务器下发）
    this.watchdog = true, // ping/ping-restart 看门狗（覆盖 keepalive 的 ping 值）
    this.replayWindow = 256, // replay-window 大小（极限 1024）
    this.routeMetric = 0, // route-metric，0=不写（极限 1 最高优先）
    this.dnsRace = false, // 多 DNS 并行竞速（dhcp-option 多下发）
    this.warpRace = true, // WARP H3/H2 自动竞速+端点自动分配
    this.wakeLock = false, // Android WakeLock（费电发热，防休眠杀隧道）
    this.batteryPrompt = false, // 电池优化豁免提示
    this.perAppReduce = false, // 分应用减负提醒（只让需要的 App 走隧道）
    this.sniffOff = false, // 关嗅探/低日志减负（verb 1）
    // v1.8 TCP/UDP 叠加 Buff（可与 WARP Buff 同时开，互不覆盖）
    this.tcpQueueLimit = 512, // tcp-queue-limit，0=不写（TCP 输出队列）
    this.mtuDisc = 'keep', // keep/yes/no/maybe PMTU 发现（Linux）
    this.muteReplayWarnings = true, // UDP 重放警告静默减日志
    this.allowCompressionNo = true, // allow-compression no 防压缩攻击面
    this.authNocache = false, // 不缓存密码（安全，断线重连可能要重输）
    this.tlsVersionMin = 'keep', // keep/1.2/1.3
    this.singleSession = false, // 单会话，防多开互踢
    this.remapUsr1 = 'keep', // keep/SIGTERM/SIGHUP 信号重映射
    this.routeDelay = 0, // route-delay 秒，0=不写（路由下发延迟）
    this.ignoreUnknown = false, // ignore-unknown-option 兼容新配置
    this.mlock = false, // 锁内存防密钥进 swap（需权限）
    this.nice = 0, // 进程优先级 -5..5，0=不写
    this.udpFastReconnect = true, // UDP 快重连组合（server-poll 3+ping-restart 20）
    this.tcpFastFailover = true, // TCP 快故障转移（connect-timeout 8+retry 1 3）
  });

  final String preset;
  final String mode;
  final String preferProto;
  final bool remoteRandom;
  final int bufKb;
  final int mtu;
  final bool mssfix;
  final String keepalive;
  final int inactiveSec;
  final String reconnect;
  final int connectTimeout;
  final int handWindow;
  final int tranWindow;
  final int serverPoll;
  final bool authRetry;
  final int reneg;
  final bool persist;
  final bool explicitExit;
  final bool replay;
  final bool tcpNoDelay;
  final bool fastIo;
  final bool float;
  final bool nobind;
  final int localPort;
  final String dco;
  final bool cipherNegotiate;
  final bool stripComp;
  final bool dnsLeak;
  final String routeMode;
  final String ipv6Mode;
  final bool killSwitch;
  final int verb;
  final bool probeFirst;
  final String dialStrategy;
  final String cipherPref;
  final bool dnsFast;
  final bool watchdog;
  final int replayWindow;
  final int routeMetric;
  final bool dnsRace;
  final bool warpRace;
  final bool wakeLock;
  final bool batteryPrompt;
  final bool perAppReduce;
  final bool sniffOff;
  final int tcpQueueLimit;
  final String mtuDisc;
  final bool muteReplayWarnings;
  final bool allowCompressionNo;
  final bool authNocache;
  final String tlsVersionMin;
  final bool singleSession;
  final String remapUsr1;
  final int routeDelay;
  final bool ignoreUnknown;
  final bool mlock;
  final int nice;
  final bool udpFastReconnect;
  final bool tcpFastFailover;

  OvpnBuffSettings copyWith({
    String? preset, String? mode, String? preferProto, bool? remoteRandom,
    int? bufKb, int? mtu, bool? mssfix, String? keepalive, int? inactiveSec,
    String? reconnect, int? connectTimeout, int? handWindow, int? tranWindow,
    int? serverPoll, bool? authRetry, int? reneg, bool? persist,
    bool? explicitExit, bool? replay, bool? tcpNoDelay, bool? fastIo,
    bool? float, bool? nobind, int? localPort, String? dco,
    bool? cipherNegotiate, bool? stripComp, bool? dnsLeak, String? routeMode,
    String? ipv6Mode, bool? killSwitch, int? verb,
    bool? probeFirst, String? dialStrategy, String? cipherPref,
    bool? dnsFast, bool? watchdog, int? replayWindow, int? routeMetric,
    bool? dnsRace, bool? warpRace, bool? wakeLock, bool? batteryPrompt,
    bool? perAppReduce, bool? sniffOff,
    int? tcpQueueLimit, String? mtuDisc, bool? muteReplayWarnings,
    bool? allowCompressionNo, bool? authNocache, String? tlsVersionMin,
    bool? singleSession, String? remapUsr1, int? routeDelay,
    bool? ignoreUnknown, bool? mlock, int? nice,
    bool? udpFastReconnect, bool? tcpFastFailover,
  }) => OvpnBuffSettings(
    preset: preset ?? this.preset, mode: mode ?? this.mode,
    preferProto: preferProto ?? this.preferProto,
    remoteRandom: remoteRandom ?? this.remoteRandom,
    bufKb: bufKb ?? this.bufKb, mtu: mtu ?? this.mtu,
    mssfix: mssfix ?? this.mssfix, keepalive: keepalive ?? this.keepalive,
    inactiveSec: inactiveSec ?? this.inactiveSec,
    reconnect: reconnect ?? this.reconnect,
    connectTimeout: connectTimeout ?? this.connectTimeout,
    handWindow: handWindow ?? this.handWindow,
    tranWindow: tranWindow ?? this.tranWindow,
    serverPoll: serverPoll ?? this.serverPoll,
    authRetry: authRetry ?? this.authRetry, reneg: reneg ?? this.reneg,
    persist: persist ?? this.persist, explicitExit: explicitExit ?? this.explicitExit,
    replay: replay ?? this.replay, tcpNoDelay: tcpNoDelay ?? this.tcpNoDelay,
    fastIo: fastIo ?? this.fastIo, float: float ?? this.float,
    nobind: nobind ?? this.nobind, localPort: localPort ?? this.localPort,
    dco: dco ?? this.dco, cipherNegotiate: cipherNegotiate ?? this.cipherNegotiate,
    stripComp: stripComp ?? this.stripComp, dnsLeak: dnsLeak ?? this.dnsLeak,
    routeMode: routeMode ?? this.routeMode, ipv6Mode: ipv6Mode ?? this.ipv6Mode,
    killSwitch: killSwitch ?? this.killSwitch, verb: verb ?? this.verb,
    probeFirst: probeFirst ?? this.probeFirst,
    dialStrategy: dialStrategy ?? this.dialStrategy,
    cipherPref: cipherPref ?? this.cipherPref,
    dnsFast: dnsFast ?? this.dnsFast, watchdog: watchdog ?? this.watchdog,
    replayWindow: replayWindow ?? this.replayWindow,
    routeMetric: routeMetric ?? this.routeMetric,
    dnsRace: dnsRace ?? this.dnsRace, warpRace: warpRace ?? this.warpRace,
    wakeLock: wakeLock ?? this.wakeLock,
    batteryPrompt: batteryPrompt ?? this.batteryPrompt,
    perAppReduce: perAppReduce ?? this.perAppReduce,
    sniffOff: sniffOff ?? this.sniffOff,
    tcpQueueLimit: tcpQueueLimit ?? this.tcpQueueLimit,
    mtuDisc: mtuDisc ?? this.mtuDisc,
    muteReplayWarnings: muteReplayWarnings ?? this.muteReplayWarnings,
    allowCompressionNo: allowCompressionNo ?? this.allowCompressionNo,
    authNocache: authNocache ?? this.authNocache,
    tlsVersionMin: tlsVersionMin ?? this.tlsVersionMin,
    singleSession: singleSession ?? this.singleSession,
    remapUsr1: remapUsr1 ?? this.remapUsr1,
    routeDelay: routeDelay ?? this.routeDelay,
    ignoreUnknown: ignoreUnknown ?? this.ignoreUnknown,
    mlock: mlock ?? this.mlock, nice: nice ?? this.nice,
    udpFastReconnect: udpFastReconnect ?? this.udpFastReconnect,
    tcpFastFailover: tcpFastFailover ?? this.tcpFastFailover,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'preset': preset, 'mode': mode, 'preferProto': preferProto,
    'remoteRandom': remoteRandom, 'bufKb': bufKb, 'mtu': mtu,
    'mssfix': mssfix, 'keepalive': keepalive, 'inactiveSec': inactiveSec,
    'reconnect': reconnect, 'connectTimeout': connectTimeout,
    'handWindow': handWindow, 'tranWindow': tranWindow,
    'serverPoll': serverPoll, 'authRetry': authRetry, 'reneg': reneg,
    'persist': persist, 'explicitExit': explicitExit, 'replay': replay,
    'tcpNoDelay': tcpNoDelay, 'fastIo': fastIo, 'float': float,
    'nobind': nobind, 'localPort': localPort, 'dco': dco,
    'cipherNegotiate': cipherNegotiate, 'stripComp': stripComp,
    'dnsLeak': dnsLeak, 'routeMode': routeMode, 'ipv6Mode': ipv6Mode,
    'killSwitch': killSwitch, 'verb': verb, 'probeFirst': probeFirst,
    'dialStrategy': dialStrategy, 'cipherPref': cipherPref,
    'dnsFast': dnsFast, 'watchdog': watchdog, 'replayWindow': replayWindow,
    'routeMetric': routeMetric, 'dnsRace': dnsRace, 'warpRace': warpRace,
    'wakeLock': wakeLock, 'batteryPrompt': batteryPrompt,
    'perAppReduce': perAppReduce, 'sniffOff': sniffOff,
    'tcpQueueLimit': tcpQueueLimit, 'mtuDisc': mtuDisc,
    'muteReplayWarnings': muteReplayWarnings,
    'allowCompressionNo': allowCompressionNo, 'authNocache': authNocache,
    'tlsVersionMin': tlsVersionMin, 'singleSession': singleSession,
    'remapUsr1': remapUsr1, 'routeDelay': routeDelay,
    'ignoreUnknown': ignoreUnknown, 'mlock': mlock, 'nice': nice,
    'udpFastReconnect': udpFastReconnect,
    'tcpFastFailover': tcpFastFailover,
  };

  static OvpnBuffSettings fromJson(Object? raw) {
    if (raw is! Map) return const OvpnBuffSettings();
    const d = OvpnBuffSettings();
    bool b(String k, bool v) => raw[k] is bool ? raw[k] as bool : v;
    // Enum-like fields are written verbatim into generated configs
    // (tls-version-min, mtu-disc, remap-usr1, ...): a corrupt save must
    // fall back to the default instead of emitting an invalid directive.
    String e(String k, Set<String> allowed, String v) =>
        allowed.contains(raw[k]) ? raw[k] as String : v;
    int i(String k, int v, [int? lo, int? hi]) {
      final value = raw[k] is num && (raw[k] as num).isFinite
          ? (raw[k] as num).toInt()
          : v;
      return lo == null ? value : value.clamp(lo, hi!);
    }

    return OvpnBuffSettings(
      preset: e('preset', const {'speed', 'latency', 'antiblock', 'stable', 'allround', 'custom'}, d.preset),
      mode: e('mode', const {'warp', 'direct'}, d.mode),
      preferProto: e('preferProto', const {'auto', 'tcp', 'udp'}, d.preferProto),
      remoteRandom: b('remoteRandom', d.remoteRandom),
      bufKb: i('bufKb', d.bufKb, 64, 8192), mtu: i('mtu', d.mtu, 0, 9000),
      mssfix: b('mssfix', d.mssfix),
      keepalive: e('keepalive', const {'off', 'normal', 'aggressive'}, d.keepalive),
      inactiveSec: i('inactiveSec', d.inactiveSec, 0, 86400),
      reconnect: e('reconnect', const {'off', 'normal', 'aggressive'}, d.reconnect),
      connectTimeout: i('connectTimeout', d.connectTimeout, 1, 300),
      handWindow: i('handWindow', d.handWindow, 1, 3600),
      tranWindow: i('tranWindow', d.tranWindow, 0, 86400),
      serverPoll: i('serverPoll', d.serverPoll, 0, 3600),
      authRetry: b('authRetry', d.authRetry), reneg: i('reneg', d.reneg, -1, 86400),
      persist: b('persist', d.persist), explicitExit: b('explicitExit', d.explicitExit),
      replay: b('replay', d.replay), tcpNoDelay: b('tcpNoDelay', d.tcpNoDelay),
      fastIo: b('fastIo', d.fastIo), float: b('float', d.float),
      nobind: b('nobind', d.nobind), localPort: i('localPort', d.localPort, 0, 65535),
      dco: e('dco', const {'auto', 'off'}, d.dco), cipherNegotiate: b('cipherNegotiate', d.cipherNegotiate),
      stripComp: b('stripComp', d.stripComp), dnsLeak: b('dnsLeak', d.dnsLeak),
      routeMode: e('routeMode', const {'keep', 'redirect'}, d.routeMode),
      ipv6Mode: e('ipv6Mode', const {'keep', 'block'}, d.ipv6Mode),
      killSwitch: b('killSwitch', d.killSwitch), verb: i('verb', d.verb, 0, 11),
      probeFirst: b('probeFirst', d.probeFirst),
      dialStrategy: e('dialStrategy', const {'ranked', 'sequential', 'random'}, d.dialStrategy),
      cipherPref: e('cipherPref', const {'negotiate', 'aesgcm', 'chacha', 'keep'}, d.cipherPref),
      dnsFast: b('dnsFast', d.dnsFast), watchdog: b('watchdog', d.watchdog),
      replayWindow: i('replayWindow', d.replayWindow, 1, 8192),
      routeMetric: i('routeMetric', d.routeMetric, 0, 9999),
      dnsRace: b('dnsRace', d.dnsRace), warpRace: b('warpRace', d.warpRace),
      wakeLock: b('wakeLock', d.wakeLock),
      batteryPrompt: b('batteryPrompt', d.batteryPrompt),
      perAppReduce: b('perAppReduce', d.perAppReduce),
      sniffOff: b('sniffOff', d.sniffOff),
      tcpQueueLimit: i('tcpQueueLimit', d.tcpQueueLimit, 0, 65535),
      mtuDisc: e('mtuDisc', const {'keep', 'yes', 'maybe', 'no'}, d.mtuDisc),
      muteReplayWarnings: b('muteReplayWarnings', d.muteReplayWarnings),
      allowCompressionNo: b('allowCompressionNo', d.allowCompressionNo),
      authNocache: b('authNocache', d.authNocache),
      tlsVersionMin: e('tlsVersionMin', const {'keep', '1.2', '1.3'}, d.tlsVersionMin),
      singleSession: b('singleSession', d.singleSession),
      remapUsr1: e('remapUsr1', const {'keep', 'SIGTERM', 'SIGHUP'}, d.remapUsr1),
      routeDelay: i('routeDelay', d.routeDelay, 0, 3600),
      ignoreUnknown: b('ignoreUnknown', d.ignoreUnknown),
      mlock: b('mlock', d.mlock), nice: i('nice', d.nice, -20, 19),
      udpFastReconnect: b('udpFastReconnect', d.udpFastReconnect),
      tcpFastFailover: b('tcpFastFailover', d.tcpFastFailover),
    );
  }
}

/// 预设：冲突在此一并取舍；手动改任一项变「自定义」。
/// 五档通用预设（大陆/普通同一套，不分专项）：每档真改生成参数。
/// 旧 id（daily/china/extreme/turbo 等）映射到最近一档，兼容旧存档/诊断。
OvpnBuffSettings ovpnBuffPreset(String id, OvpnBuffSettings cur) {
  final mapped = switch (id) {
    'daily' || 'powersave' => 'stable',
    'china' => 'antiblock',
    'extreme' || 'turbo' => 'speed',
    'lowlat' => 'latency',
    _ => id,
  };
  final base = const OvpnBuffSettings().copyWith(mode: cur.mode, preset: mapped);
  return switch (mapped) {
    // 速度：4M 缓冲+MTU1400+DCO+快加密+队列，吞吐拉满
    'speed' => base.copyWith(bufKb: 4096, mtu: 1400, tcpQueueLimit: 1024,
        cipherPref: 'aesgcm', dnsFast: true, dnsRace: true, verb: 1,
        connectTimeout: 10, handWindow: 30, serverPoll: 3),
    // 延迟：小队列防 bufferbloat+tcp-nodelay+快故障转移+探测排序
    'latency' => base.copyWith(bufKb: 512, mtu: 1360, tcpQueueLimit: 64,
        tcpNoDelay: true, connectTimeout: 8, handWindow: 30, serverPoll: 3,
        keepalive: 'aggressive', verb: 1),
    // 抗封锁（通用）：已公开 TCP 优先+MTU1280 防分片+全流量+IPv6 阻断
    // +防污染 DNS+激进保活抗 NAT；UDP-only 配置不猜 TCP，靠 WARP 承载
    'antiblock' => base.copyWith(preferProto: 'tcp', mtu: 1280, bufKb: 1024,
        keepalive: 'aggressive', ipv6Mode: 'block', routeMode: 'redirect',
        connectTimeout: 20, handWindow: 120),
    // 稳定：宽容握手+激进保活+快重连+看门狗，不断线优先
    'stable' => base.copyWith(bufKb: 1024, mtu: 1360,
        keepalive: 'aggressive', connectTimeout: 30, handWindow: 120,
        serverPoll: 5),
    // 综合（默认）：速度/延迟/抗封锁/稳定均衡真参数
    _ => base.copyWith(preset: 'allround'),
  };
}

const List<(String, String, String)> ovpnBuffPresets =
    <(String, String, String)>[
  ('speed', '速度', '4M缓冲+MTU1400+DCO+快加密，上下行拉满'),
  ('latency', '延迟', '小队列防排队+快故障转移，延迟最低'),
  ('antiblock', '抗封锁', '公开TCP优先+小MTU+全流量防泄漏，大陆/普通通用'),
  ('stable', '稳定', '宽容握手+激进保活+快重连，不断线优先'),
  ('allround', '综合', '默认：四项均衡，优化全开'),
];

/// 冲突/提醒：结合当前 .ovpn 分析。生成时不兼容项自动跳过。
List<String> ovpnBuffConflicts(OvpnBuffSettings b, OvpnAnalysis? a) {
  final out = <String>[];
  if (b.nobind && b.localPort > 0) {
    out.add('nobind 与固定本地端口冲突：生成时只写 nobind，端口被忽略。');
  }
  if (b.float && b.localPort > 0) {
    out.add('float（允许服务器换源地址）与固定本地端口不建议同开。');
  }
  if (b.inactiveSec > 0 && b.keepalive == 'off') {
    out.add('inactive 空闲断开 + 关保活：隧道可能被误判空闲断开。');
  }
  if (b.handWindow < b.connectTimeout) {
    out.add('hand-window 小于 connect-timeout：握手窗口太短易超时，建议调大。');
  }
  if (b.dialStrategy == 'ranked' && b.remoteRandom) {
    out.add('探测排序拨号与 remote-random 冲突：排序模式生成时关随机，按探测名次试。');
  }
  if (b.watchdog && b.keepalive == 'off') {
    out.add('看门狗 ping/ping-restart 会覆盖省电保活：断线发现更快但更费电。');
  }
  if (b.dnsRace && b.dnsFast && b.preset != 'antiblock') {
    out.add('DNS 竞速与快速 DNS 同开：生成时只下发竞速组，避免重复 dhcp-option。');
  }
  if (b.preset == 'speed') {
    out.add('极限模式仅可选、非默认：日常请用「日常稳定」，稳定性优先。');
    out.add('极限模式代价：WakeLock+激进保活/重连费电发热，弱网下快切可能抖动；'
        '与省电完全冲突。服务器带宽与物理延迟是上限，客户端只能逼近不能突破。');
    out.add('4M 缓冲吃内存，低端机可能被系统杀进程；异常时降到 2M。');
    out.add('AES-GCM 优先需硬件加速；无 AES 加速的设备改 ChaCha20 更快。');
  }
  if (b.authNocache) out.add('auth-nocache 不缓存密码：断线自动重连可能要重输凭据，与激进重连冲突。');
  if (b.tlsVersionMin == '1.3') out.add('tls-version-min 1.3：老服务器只支持 TLS1.2 会握手失败，连不上改回 1.2/跟随。');
  if (b.mlock) out.add('mlock 锁内存需权限，普通用户可能启动失败；失败关掉。');
  if (b.nice < 0) out.add('nice 负值提高优先级需权限，可能被系统拒绝；日常保持 0。');
  if (b.tcpQueueLimit > 0 && a != null && a.isUdp) out.add('tcp-queue-limit 只对 TCP 有效，UDP 配置生成时跳过。');
  if (b.udpFastReconnect && a != null && a.isTcp) out.add('UDP 快重连只对 UDP 有效，TCP 请开 TCP 快故障转移。');
  if (b.tcpFastFailover && a != null && a.isUdp) out.add('TCP 快故障转移只对 TCP 有效，UDP 请开 UDP 快重连。');
  if (b.allowCompressionNo && !b.stripComp) out.add('allow-compression no 与保留压缩冲突：服务器强制压缩时两者都要关。');
  if (b.wakeLock) out.add('WakeLock 防休眠杀隧道，但持续耗电发热；不用时关掉。');
  if (b.dnsFast) {
    out.add('快速 DNS 覆盖服务器下发 DNS：内网域名可能解析不了，异常时关掉。');
  }
  if (b.cipherPref == 'chacha') {
    out.add('ChaCha20 优先适合无 AES 硬件加速的设备；服务器不支持会自动协商回退。');
  }
  if (b.dco == 'off') {
    out.add('已关 DCO 内核加速：兼容性更好但吞吐下降；fragment/comp 本就与 DCO 冲突。');
  }
  if (a != null) {
    if (a.hasUnknownProto) {
      out.add('配置未写明协议：未知就是未知，不猜 TCP/UDP；'
          '协议专属优化（tcp-nodelay/explicit-exit-notify 等）生成时跳过。');
    }
    if (a.isDualProto) {
      out.add('配置双公开 TCP/UDP：偏好只重排已公开 remote；'
          '链式出口只选一族导入，另一族不猜不混。');
    }
    final protos = a.publishedProtos;
    if (b.preferProto != 'auto' && !protos.contains(b.preferProto)) {
      out.add('配置只公开 ${protos.isEmpty ? '未写明协议' : protos.join('/')}，'
          '没有 ${b.preferProto}——不猜未公开协议，偏好不生效。');
    }
    if (b.explicitExit && a.isTcp) {
      out.add('explicit-exit-notify 只对 UDP 有效，TCP 配置生成时跳过。');
    }
    if (b.tcpNoDelay && a.isUdp) {
      out.add('tcp-nodelay 只对 TCP 有效，UDP 配置生成时跳过。');
    }
    if (b.mode == 'warp' && a.isUdp) {
      out.add('WARP→OpenVPN：UDP 不能走 socks-proxy，靠链式出口引擎承载；'
          'TCP 则写 socks-proxy 127.0.0.1:1080。');
    }
    if (b.routeMode == 'redirect' && a.hasRouteNopull) {
      out.add('配置有 route-nopull，与 redirect-gateway 冲突：生成时跳过 redirect。');
    }
    if (a.hasComp && b.stripComp) {
      out.add('配置含 comp-lzo/compress：已按 Buff 移除（VORACLE 风险+DCO 冲突）；'
          '若服务器强制压缩会连不上，关掉「去压缩」重试。');
    }
    if (a.hasTlsCrypt || a.hasTlsAuth) {
      out.add('配置含 ${a.hasTlsCrypt ? 'tls-crypt' : 'tls-auth'} 密钥：原样保留，绝不剥离。');
    }
    if (b.cipherNegotiate && a.cipher.isEmpty) {
      out.add('配置未写 cipher：协商开关无对象，跟随服务器下发。');
    }
    if (a.remotes.length > 1 && b.remoteRandom) {
      out.add('remote-random 已开：多 remote 随机顺序，故障转移仍按列表重试。');
    }
  }
  return out;
}

/// 极限清单：每项状态（已拉满/未开/平台限制）+ 代价说明，界面紧凑展示。
class ExtremeItem {
  const ExtremeItem(this.name, this.done, this.detail);
  final String name;
  final bool done;
  final String detail;
}

List<ExtremeItem> extremeChecklist(OvpnBuffSettings b) => <ExtremeItem>[
  ExtremeItem('缓冲 4M', b.bufKb >= 4096, 'snd/rcv ${b.bufKb}K；吃内存'),
  ExtremeItem('DCO 内核加速', b.dco == 'auto', '关=兼容好吞吐降'),
  ExtremeItem('最快加密', b.cipherPref == 'aesgcm' || b.cipherPref == 'chacha',
      'AES-GCM 需硬件加速，无加速选 ChaCha20'),
  ExtremeItem('去压缩', b.stripComp, 'VORACLE 风险+DCO 冲突'),
  ExtremeItem('MTU/mssfix', b.mtu == 1400 && b.mssfix, '防分片；弱网可降 1280'),
  ExtremeItem('探测排序竞速', b.probeFirst && b.dialStrategy == 'ranked',
      '多 remote 并行探测排名快切，只用已公开'),
  ExtremeItem('WARP 竞速+端点优选', b.warpRace, 'H3/H2 自动竞速，端点劣化切换'),
  ExtremeItem('DNS 竞速', b.dnsRace, '多解析器并行先回者胜'),
  ExtremeItem('即时重连', b.reconnect == 'aggressive' && b.connectTimeout <= 5,
      '弱网可能抖动'),
  ExtremeItem('保活/看门狗', b.keepalive == 'aggressive' && b.watchdog, '费电'),
  ExtremeItem('replay 1024', b.replay && b.replayWindow >= 1024, 'UDP 抗重放'),
  ExtremeItem('reneg 不断', b.reneg == 0, '稳但密钥不轮换'),
  ExtremeItem('float/nobind', b.float && b.nobind, '适应 NAT 漂移'),
  ExtremeItem('route-metric 1', b.routeMetric == 1, '隧道路由最高优先'),
  ExtremeItem('IPv6 关', b.ipv6Mode == 'block', '防 v6 泄漏/绕行'),
  ExtremeItem('低日志/关嗅探', b.sniffOff && b.verb <= 1, '减 CPU；排障时调高 verb'),
  ExtremeItem('WakeLock', b.wakeLock, '防休眠杀隧道；费电发热'),
  ExtremeItem('电池豁免', b.batteryPrompt, '防系统杀前台服务'),
  ExtremeItem('分应用减负', b.perAppReduce, '只让需要的 App 走隧道减负载'),
  const ExtremeItem('TUN txqueuelen', false,
      '平台限制：Linux 引擎已设队列，Android/.ovpn 无此指令，不写假指令'),
  const ExtremeItem('前台服务', true, '安卓 VPN 前台服务常驻防杀（已有）'),
];

/// 生成优化后的 .ovpn：保留原 remote/proto/证书/密钥/tls-crypt/tls-auth，
/// 只重写 Buff 管理的指令。绝不发明未公开的 remote/端口/协议；
/// preferProto 仅在配置双公开时重排 remote 顺序（不增删）。
String buildOptimizedOvpn(String ovpn, OvpnBuffSettings b,
    {List<OvpnRemote>? rankedRemotes}) {
  final a = analyzeOvpn(ovpn);
  const managed = <String>{
    'socks-proxy', 'http-proxy', 'tcp-nodelay', 'sndbuf', 'rcvbuf', 'mssfix',
    'keepalive', 'ping', 'ping-restart', 'ping-exit', 'persist-tun',
    'persist-key', 'reneg-sec', 'connect-retry', 'connect-retry-max',
    'resolv-retry', 'explicit-exit-notify', 'fast-io', 'replay-window',
    'tun-mtu', 'fragment', 'auth-retry', 'server-poll-timeout',
    'connect-timeout', 'hand-window', 'tran-window', 'inactive',
    'remote-random', 'float', 'nobind', 'lport', 'local', 'disable-dco',
    'block-outside-dns', 'redirect-gateway', 'verb', 'mute', 'route-metric',
    'tcp-queue-limit', 'mtu-disc', 'mute-replay-warnings',
    'allow-compression', 'auth-nocache', 'tls-version-min', 'tls-version-max',
    'single-session', 'remap-usr1', 'route-delay',
    'ignore-unknown-option', 'mlock', 'nice',
  };
  final remoteLines = <String>[];
  final kept = <String>[];
  var inBlock = false;
  String? origReneg, origTlsMin, origTlsMax, origFallback;
  List<String>? connLines;

  // <connection> 块作为一个 remote 单元参与排序/偏好重排：块内只有
  // remote/proto（+全局 managed 指令）时摊平成带已公开协议后缀的
  // remote 行；含专属指令（proxy/bind 等）时整块保留、只剥 managed。
  String connectionUnit(List<String> lines) {
    const connKeep = <String>{
      'http-proxy', 'socks-proxy', 'bind', 'lport', 'local',
      'connect-timeout',
    };
    String headOf(String l) =>
        l.toLowerCase().split(_whitespace).first;
    final remotes = lines.where((l) => headOf(l) == 'remote').toList();
    var blockProto = '';
    for (final l in lines) {
      final parts = l.toLowerCase().split(_whitespace);
      if (parts.first == 'proto' && parts.length == 2) {
        final family = ovpnProtoFamily(parts[1]);
        if (family.isNotEmpty) blockProto = family;
      }
    }
    final others = lines.where((l) {
      if (l.isEmpty || l.startsWith('#') || l.startsWith(';')) return false;
      final head = headOf(l);
      if (head == 'remote' || head == 'proto') return false;
      return !managed.contains(head) || connKeep.contains(head);
    }).toList();
    if (remotes.length == 1 && others.isEmpty) {
      final parts = remotes.single.toLowerCase().split(_whitespace);
      if (parts.length >= 2 && parts.length <= 4) {
        var port = 1194;
        var proto = '';
        var valid = true;
        for (final token in parts.skip(2)) {
          if (RegExp(r'^[0-9]+$').hasMatch(token)) {
            port = int.tryParse(token) ?? -1;
          } else if (ovpnProtoFamily(token).isNotEmpty) {
            proto = ovpnProtoFamily(token);
          } else {
            valid = false;
          }
        }
        if (valid && port >= 1 && port <= 65535) {
          final eff = proto.isNotEmpty ? proto : blockProto;
          return 'remote ${parts[1]} $port${eff.isEmpty ? '' : ' $eff'}';
        }
      }
    }
    final inner = lines.where((l) {
      if (l.isEmpty) return false;
      final head = headOf(l);
      return !managed.contains(head) || connKeep.contains(head);
    }).toList();
    return '<connection>\n${inner.join('\n')}\n</connection>';
  }

  for (final raw in ovpn.split(_lineBreaks)) {
    final line = raw.trim();
    final lower = line.toLowerCase();
    if (inBlock) {
      kept.add(raw);
      if (lower.startsWith('</')) inBlock = false;
      continue;
    }
    if (connLines != null) {
      if (lower == '</connection>') {
        remoteLines.add(connectionUnit(connLines));
        connLines = null;
      } else if (line.isNotEmpty) {
        connLines.add(line);
      }
      continue;
    }
    if (lower == '<connection>') {
      connLines = <String>[];
      continue;
    }
    if (lower.startsWith('<') && !lower.startsWith('</')) {
      inBlock = true;
      kept.add(raw);
      continue;
    }
    if (line.isNotEmpty && !line.startsWith('#') && !line.startsWith(';')) {
      final parts = lower.split(_whitespace);
      final head = parts.first;
      if (head == 'remote') {
        remoteLines.add(line);
        continue;
      }
      // cipher/data-ciphers/fallback 统一在下面只发一份，绝不重复。
      if (head == 'cipher' ||
          head == 'data-ciphers' ||
          head == 'data-ciphers-fallback') {
        if (head == 'data-ciphers-fallback' && parts.length >= 2) {
          origFallback = line.split(_whitespace)[1];
        }
        continue;
      }
      if (managed.contains(head)) {
        if (parts.length == 2) {
          if (head == 'reneg-sec') origReneg = parts[1];
          if (head == 'tls-version-min') origTlsMin = parts[1];
          if (head == 'tls-version-max') origTlsMax = parts[1];
        }
        continue;
      }
      if (b.stripComp && (head == 'comp-lzo' || head == 'compress')) continue;
      if ((b.dnsFast || b.dnsRace) &&
          head == 'dhcp-option' &&
          lower.contains('dns')) continue;
      if (b.ipv6Mode == 'block' &&
          head == 'pull-filter' &&
          (lower.contains('ifconfig-ipv6') ||
              lower.contains('route-ipv6'))) {
        continue;
      }
    }
    kept.add(raw);
  }
  if (connLines != null) remoteLines.add(connectionUnit(connLines));

  // remote 单元（单行或 <connection> 块）的 host/port/已公开协议。
  (String, int, String)? remoteInfoOf(String unit) {
    var blockProto = '';
    String? host;
    var port = 1194;
    var proto = '';
    for (final l in unit.split('\n')) {
      final parts = l.trim().toLowerCase().split(_whitespace);
      if (parts.first == 'proto' && parts.length == 2) {
        final family = ovpnProtoFamily(parts[1]);
        if (family.isNotEmpty) blockProto = family;
      } else if (parts.first == 'remote' && parts.length >= 2) {
        host = parts[1];
        for (final token in parts.skip(2)) {
          if (RegExp(r'^[0-9]+$').hasMatch(token)) {
            port = int.tryParse(token) ?? -1;
          } else if (ovpnProtoFamily(token).isNotEmpty) {
            proto = ovpnProtoFamily(token);
          }
        }
      }
    }
    if (host == null) return null;
    final eff = proto.isNotEmpty
        ? proto
        : (blockProto.isNotEmpty ? blockProto : a.globalProto);
    return (host, port, eff);
  }

  // 探测排序优先：只重排已公开 remote（含 connection 单元），
  // key 带协议，同 host:port 双公开不串位。
  if (rankedRemotes != null && rankedRemotes.isNotEmpty) {
    final rankByKey = <String, int>{
      for (var i = 0; i < rankedRemotes.length; i++)
        '${rankedRemotes[i].host}:${rankedRemotes[i].port}:'
            '${rankedRemotes[i].proto.isEmpty ? a.globalProto : rankedRemotes[i].proto}': i,
    };
    int rankOf(String unit) {
      final info = remoteInfoOf(unit);
      if (info == null) return rankedRemotes.length;
      return rankByKey['${info.$1}:${info.$2}:${info.$3}'] ??
          rankedRemotes.length;
    }

    final rankedLines = <(String, int, int)>[
      for (var i = 0; i < remoteLines.length; i++)
        (remoteLines[i], rankOf(remoteLines[i]), i),
    ]..sort((x, y) {
        final byRank = x.$2.compareTo(y.$2);
        // Dart's sort is not stable; keep original order within a rank.
        return byRank != 0 ? byRank : x.$3.compareTo(y.$3);
      });
    remoteLines
      ..clear()
      ..addAll(rankedLines.map((entry) => entry.$1));
  }
  // 双公开时按偏好重排 remote（只重排，不增删不改端口/协议）。
  if (b.preferProto != 'auto' && a.publishedProtos.length > 1) {
    bool usesPreferred(String unit) =>
        remoteInfoOf(unit)?.$3 == b.preferProto;
    final preferred = <(String, int, int)>[
      for (var i = 0; i < remoteLines.length; i++)
        (remoteLines[i], usesPreferred(remoteLines[i]) ? 0 : 1, i),
    ]..sort((x, y) {
        final byProto = x.$2.compareTo(y.$2);
        return byProto != 0 ? byProto : x.$3.compareTo(y.$3);
      });
    remoteLines
      ..clear()
      ..addAll(preferred.map((entry) => entry.$1));
  }
  final isTcp = a.isTcp;
  final isUdp = a.isUdp; // 双公开/未写明时两者皆 false，专属指令不猜
  final ranked = b.dialStrategy == 'ranked';
  var effConnectTimeout = ranked && b.connectTimeout > 10 ? 10 : b.connectTimeout;
  if (isTcp && b.tcpFastFailover && effConnectTimeout > 8) effConnectTimeout = 8;
  final effRetryMax = b.reconnect == 'off'
      ? 1
      : (ranked ? (remoteLines.length * 2).clamp(2, 10) : 5);
  final effServerPoll = ranked && (b.serverPoll == 0 || b.serverPoll > 5)
      ? 5 : b.serverPoll;
  final out = StringBuffer()
    ..writeln('# ゼロ generated: OpenVPN Buff (${b.preset}, published remote only)')
    ..writeln(remoteLines.join('\n'))
    ..writeln(kept.join('\n').trim())
    ..writeln()
    ..writeln('verb ${b.sniffOff && b.verb > 1 ? 1 : b.verb}')
    ..writeln('connect-timeout $effConnectTimeout')
    ..writeln('hand-window ${b.handWindow}')
    ..writeln('tran-window ${b.tranWindow}')
    ..writeln('connect-retry ${b.reconnect == 'aggressive' ? 1 : 2} '
        '${b.reconnect == 'aggressive' ? 5 : 10}')
    ..writeln('connect-retry-max $effRetryMax')
    ..writeln('resolv-retry ${b.reconnect == 'off' ? 0 : 5}')
    ..writeln(b.bufKb > 0 ? 'sndbuf ${b.bufKb * 1024}' : '# sndbuf 跟随系统')
    ..writeln(b.bufKb > 0 ? 'rcvbuf ${b.bufKb * 1024}' : '# rcvbuf 跟随系统');
  if ((b.remoteRandom || b.dialStrategy == 'random') &&
      !ranked && remoteLines.length > 1) out.writeln('remote-random');
  if (b.nobind) {
    out.writeln('nobind');
  } else if (b.localPort > 0) {
    out.writeln('lport ${b.localPort}');
  }
  if (b.float) out.writeln('float');
  if (b.persist) {
    out
      ..writeln('persist-tun')
      ..writeln('persist-key');
  }
  final origRenegSec = int.tryParse(origReneg ?? '');
  if (b.reneg >= 0) {
    out.writeln('reneg-sec ${b.reneg}');
  } else if (origRenegSec != null && origRenegSec >= 0) {
    // Buff 不写时尊重原配置 reneg-sec（含 0=不断），不丢成默认 3600。
    out.writeln('reneg-sec $origRenegSec');
  }
  if (b.authRetry) out.writeln('auth-retry nointeract');
  if (effServerPoll > 0 && !(isUdp && b.udpFastReconnect)) out.writeln('server-poll-timeout $effServerPoll');
  if (b.inactiveSec > 0) out.writeln('inactive ${b.inactiveSec}');
  if (b.dco == 'off') out.writeln('disable-dco');
  // cipher 家族只发一份：data-ciphers（生成或原样）+ fallback；
  // 原 cipher 转 fallback，不与 data-ciphers 并存重复。
  final emitDataCiphers = b.cipherPref != 'keep'
      ? switch (b.cipherPref) {
          'chacha' => 'CHACHA20-POLY1305:AES-256-GCM:AES-128-GCM',
          'aesgcm' => 'AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305',
          _ => 'AES-256-GCM:CHACHA20-POLY1305:AES-128-GCM',
        }
      : (a.dataCiphers.isNotEmpty ? a.dataCiphers : null);
  if (emitDataCiphers != null) out.writeln('data-ciphers $emitDataCiphers');
  final fallback = (origFallback != null && origFallback.isNotEmpty)
      ? origFallback
      : ((b.cipherNegotiate || emitDataCiphers != null) && a.cipher.isNotEmpty
          ? a.cipher
          : null);
  if (fallback != null) {
    out.writeln('data-ciphers-fallback $fallback');
  } else if (a.cipher.isNotEmpty) {
    out.writeln('cipher ${a.cipher}');
  }
  // 保活：keepalive = ping + ping-restart 合写。
  final ka = switch (b.keepalive) {
    'aggressive' => isTcp ? '5 30' : '3 15',
    'off' => '30 180',
    _ => isTcp ? '10 60' : '5 30',
  };
  out.writeln('keepalive $ka');
  // tun-mtu/mssfix 与协议无关：TCP 也要写（旧版 TCP 分支漏 tun-mtu）。
  if (b.mtu > 0) out.writeln('tun-mtu ${b.mtu}');
  if (b.mssfix && (b.mtu == 0 || b.mtu > 576)) {
    out.writeln('mssfix ${b.mtu > 0 ? b.mtu - 40 : 1360}');
  }
  if (isUdp) {
    if (b.explicitExit) out.writeln('explicit-exit-notify 1');
    if (b.replay) out.writeln('replay-window ${b.replayWindow} 60');
    if (b.fastIo) {
      out.writeln('# fast-io  # Linux/macOS 可取消注释；Windows 不支持');
    }
  }
  if (isTcp) {
    if (b.tcpNoDelay) out.writeln('tcp-nodelay');
    if (b.mode == 'warp') out.writeln('socks-proxy 127.0.0.1 1080');
  }
  if (b.watchdog) {
    // 看门狗与 keepalive 取更灵敏的一组：旧版无条件覆盖会把 aggressive
    // 的 3/15 放慢成 5/30，死隧道发现反而更晚。
    final kaParts = ka.split(' ').map(int.parse).toList();
    final wdPing = isTcp ? 10 : 5;
    final wdRestart = isTcp ? 60 : 30;
    out
      ..writeln('ping ${kaParts[0] < wdPing ? kaParts[0] : wdPing}')
      ..writeln(
          'ping-restart ${kaParts[1] < wdRestart ? kaParts[1] : wdRestart}');
  }
  if (b.preset == 'antiblock') {
    out
      ..writeln('# 大陆专项: 已公开 TCP 优先(没公开不猜), UDP-only 靠 WARP 承载')
      ..writeln('# tls-crypt 原样保留; OpenVPN 无 SNI 字段, 不写假指令');
  }
  if (b.dnsFast && !(b.dnsRace && b.preset != 'antiblock')) {
    if (b.preset == 'antiblock') {
      // 防污染：隧道内用国内解析（结果经隧道返回不易被投毒），DoH 见注释。
      out
        ..writeln('dhcp-option DNS 223.5.5.5')
        ..writeln('dhcp-option DNS 119.29.29.29')
        ..writeln('# DoH 防污染可选: https://dns.alidns.com/dns-query / https://doh.pub/dns-query（在 WARP DNS 设置里选）');
    } else {
      out
        ..writeln('dhcp-option DNS 1.1.1.1')
        ..writeln('dhcp-option DNS 8.8.8.8');
    }
  }
  if (b.routeMetric > 0) out.writeln('route-metric ${b.routeMetric}');
  if (b.dnsRace && b.preset != 'antiblock') {
    // 多 DNS 并行竞速: 解析器取先回者, 慢 DNS 不拖首包。抗封锁档上面
    // 已下发防污染 DNS 组, 不再叠加境外解析器重复下发。
    out
      ..writeln('dhcp-option DNS 1.1.1.1')
      ..writeln('dhcp-option DNS 8.8.8.8')
      ..writeln('# DNS race: 多解析器并行, 先回者胜');
  }
  // v1.8 TCP/UDP 叠加 Buff（与 WARP Buff 独立，可同时开）
  if (isTcp && b.tcpQueueLimit > 0) out.writeln('tcp-queue-limit ${b.tcpQueueLimit}');
  if (const {'yes', 'maybe', 'no'}.contains(b.mtuDisc)) {
    out.writeln('mtu-disc ${b.mtuDisc}');
  }
  if (isUdp && b.muteReplayWarnings) out.writeln('mute-replay-warnings');
  if (b.allowCompressionNo && b.stripComp) out.writeln('allow-compression no');
  if (b.authNocache) out.writeln('auth-nocache');
  // tls-version-min/max 成对处理：Buff min 优先，原 max 若小于 min
  // 冲突丢弃并注释说明；Buff 不设时原 min/max 原样保留不丢。
  final effTlsMin = const {'1.2', '1.3'}.contains(b.tlsVersionMin)
      ? b.tlsVersionMin
      : (const {'1.2', '1.3'}.contains(origTlsMin) ? origTlsMin : null);
  var effTlsMax =
      const {'1.2', '1.3'}.contains(origTlsMax) ? origTlsMax : null;
  if (effTlsMin != null &&
      effTlsMax != null &&
      double.parse(effTlsMax) < double.parse(effTlsMin)) {
    out.writeln('# tls-version-max $effTlsMax 与 tls-version-min '
        '$effTlsMin 冲突，已丢弃 max');
    effTlsMax = null;
  }
  if (effTlsMin != null) out.writeln('tls-version-min $effTlsMin');
  if (effTlsMax != null) out.writeln('tls-version-max $effTlsMax');
  if (b.singleSession) out.writeln('single-session');
  if (const {'SIGTERM', 'SIGHUP'}.contains(b.remapUsr1)) {
    out.writeln('remap-usr1 ${b.remapUsr1}');
  }
  if (b.routeDelay > 0) out.writeln('route-delay ${b.routeDelay}');
  if (b.ignoreUnknown) out.writeln('ignore-unknown-option');
  if (b.mlock) out.writeln('mlock');
  if (b.nice != 0) out.writeln('nice ${b.nice}');
  if (isUdp && b.udpFastReconnect) {
    out..writeln('server-poll-timeout 3')..writeln('# UDP快重连: ping-restart 见看门狗');
  }
  if (isTcp && b.tcpFastFailover) out.writeln('# TCP快故障转移: connect-timeout/retry 已收紧');
  out.writeln('# txqueuelen: TUN 队列由引擎/系统管理，.ovpn 无此指令，不写假指令');
  if (b.dnsLeak) {
    // Windows 防 DNS 泄漏；其它平台忽略需注释说明，避免未知指令报错。
    out.writeln('# block-outside-dns  # Windows 可取消注释防 DNS 泄漏');
  }
  if (b.routeMode == 'redirect' && !a.hasRouteNopull && !a.hasRedirectGateway) {
    out.writeln('redirect-gateway def1');
  }
  if (b.ipv6Mode == 'block') {
    out
      ..writeln('pull-filter ignore "ifconfig-ipv6"')
      ..writeln('pull-filter ignore "route-ipv6"');
  }
  return out.toString();
}


// ---------------------------------------------------------------------------
// 链式出口专用生成：只写链引擎导入白名单内的指令
// ---------------------------------------------------------------------------

/// 链引擎（usque-core chain_exit）对 .ovpn 是白名单导入：未知指令、
/// 重复指令、TCP/UDP 混合 remote、verb>3、tun-mtu<1280、connect-retry
/// 双参数等一律拒绝。[buildOptimizedOvpn] 面向外部 OpenVPN 客户端，
/// 含 sndbuf/hand-window/dhcp-option/socks-proxy 等，整份导入链式
/// 出口必然失败——这正是「Buff 一键拨号连不上」的根源之一。
/// 本函数生成链引擎可导入的配置：只保留已公开 remote（绝不猜未公开
/// 协议/端口），双协议公开时只选一族（引擎拒绝混合），Buff 参数只
/// 落地白名单能表达的，其余如实记入 dropped 告知用户，不写假指令。
/// 返回 (config, dropped)：dropped 为被丢弃/调整项的人话说明。
(String, List<String>) buildChainOvpn(String ovpn, OvpnBuffSettings b,
    {List<OvpnRemote>? rankedRemotes}) {
  final a = analyzeOvpn(ovpn);
  final dropped = <String>[];
  void drop(String item) {
    if (!dropped.contains(item)) dropped.add(item);
  }

  // --- remote：单协议族 + 探测排序（只重排已公开） ---
  String effProto(OvpnRemote r) => effectiveProto(r, a);
  final families = a.remotes.map(effProto).toSet();
  final knownFamilies = families.where((f) => f.isNotEmpty).toSet();
  // 未写明协议保持未知：不猜 UDP、不写 proto 指令，如实报告。
  var chosenProto = knownFamilies.isEmpty
      ? ''
      : a.remotes.map(effProto).firstWhere((f) => f.isNotEmpty);
  if (knownFamilies.length > 1) {
    if (b.preferProto != 'auto' && knownFamilies.contains(b.preferProto)) {
      chosenProto = b.preferProto;
    } else if (rankedRemotes != null &&
        rankedRemotes.isNotEmpty &&
        effProto(rankedRemotes.first).isNotEmpty) {
      chosenProto = effProto(rankedRemotes.first);
    }
    drop('配置双公开 TCP/UDP：链引擎只接受单协议，已选 $chosenProto，'
        '另一族 remote 未导入（不猜协议，只取已公开的一族）');
  }
  if (families.contains('')) {
    drop(chosenProto.isEmpty
        ? '配置未写明协议：不猜 UDP，未写 proto 指令；'
            '链引擎可能拒绝，需换已公开协议的配置'
        : '部分 remote 未写明协议：未知不猜，未导入（只取已公开的 '
            '$chosenProto 一族）');
  }
  var remotes = a.remotes.where((r) => effProto(r) == chosenProto).toList();
  if (rankedRemotes != null && rankedRemotes.isNotEmpty) {
    final rank = <String, int>{
      for (var i = 0; i < rankedRemotes.length; i++)
        '${rankedRemotes[i].host}:${rankedRemotes[i].port}:'
            '${effProto(rankedRemotes[i])}': i,
    };
    final indexed = remotes.asMap().entries.toList()
      ..sort((x, y) {
        final rx =
            rank['${x.value.host}:${x.value.port}:${effProto(x.value)}'] ??
                1 << 30;
        final ry =
            rank['${y.value.host}:${y.value.port}:${effProto(y.value)}'] ??
                1 << 30;
        return rx != ry ? rx.compareTo(ry) : x.key.compareTo(y.key);
      });
    remotes = indexed.map((e) => e.value).toList();
  }
  final seenRemote = <String>{};
  remotes = remotes
      .where((r) => seenRemote.add('${r.host}:${r.port}'))
      .toList();
  if (remotes.length > 16) {
    drop('remote 共 ${remotes.length} 个，链内只导入前 16 个');
    remotes = remotes.take(16).toList();
  }
  final isTcp = chosenProto == 'tcp';
  final isUdp = chosenProto == 'udp';

  // --- 原配置保留项（白名单内、去重、参数合法才留） ---
  const allowedCiphers = <String>{
    'AES-128-CBC', 'AES-256-CBC', 'AES-128-GCM', 'AES-256-GCM',
    'CHACHA20-POLY1305',
  };
  final kept = <String>[];
  final seen = <String>{};
  void keep(String name, String line) {
    if (seen.add(name)) kept.add(line);
  }

  var inBlock = false;
  var blockKept = false;
  var hasClient = false, hasDev = false, hasAuthUserPass = false;
  String? origCipher, origDataCiphers, origFallback, origReneg;
  String? origTlsMin, origTlsMax;
  var inConnection = false;
  for (final raw in ovpn.split(_lineBreaks)) {
    final line = raw.trim();
    final lower = line.toLowerCase();
    if (inBlock) {
      if (lower.startsWith('</')) {
        inBlock = false;
        if (blockKept) kept.add(line);
      } else if (blockKept) {
        kept.add(raw);
      }
      continue;
    }
    if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) continue;
    if (lower == '<connection>') {
      // 块内 remote/proto 已由 analyze 收齐统一重发；专属指令链内
      // 不支持，如实报告不静默吞。
      inConnection = true;
      continue;
    }
    if (inConnection) {
      if (lower == '</connection>') {
        inConnection = false;
      } else {
        final head = lower.split(_whitespace).first;
        if (head != 'remote' && head != 'proto') {
          drop('<connection> 块内 $head 链引擎不支持，已丢弃');
        }
      }
      continue;
    }
    if (lower.startsWith('<')) {
      final name = lower.replaceAll(RegExp(r'[<>]'), '').split(_whitespace).first;
      inBlock = true;
      blockKept = const {'ca', 'cert', 'key', 'tls-auth', 'tls-crypt'}
          .contains(name);
      if (blockKept && seen.add('block:$name')) {
        kept.add(line);
      } else {
        blockKept = false;
        if (name != 'connection') {
          drop('<$name> 内联块链引擎不支持，已丢弃'
              '${name == 'tls-crypt-v2' ? '（tls-crypt-v2 需换 tls-crypt 配置）' : ''}');
        }
      }
      continue;
    }
    final parts = lower.split(_whitespace);
    final head = parts.first;
    final args = parts.skip(1).toList();
    switch (head) {
      case 'remote':
      case 'proto':
      case 'remote-random':
        break; // 上面统一重发
      case 'client':
        hasClient = true;
        keep(head, head);
      case 'tls-client':
        // 链引擎要求 client 指令本身；tls-client+pull 等价转换。
        keep('pull', 'pull');
      case 'pull':
        keep(head, head);
      case 'dev':
      case 'dev-type':
        if (args.length == 1 && args.first == 'tun') {
          hasDev = true;
          keep('dev', 'dev tun');
        } else {
          drop('dev ${args.join(' ')} 不是 tun，链引擎只支持 tun');
        }
      case 'auth-user-pass':
        hasAuthUserPass = true;
        if (args.isNotEmpty) drop('auth-user-pass 文件参数已去掉，凭据在链式出口页填');
      case 'cipher':
        if (args.length == 1 &&
            allowedCiphers.contains(args.first.toUpperCase())) {
          origCipher = args.first.toUpperCase();
        } else {
          drop('cipher ${args.join(' ')} 不在链引擎支持列表，已丢弃');
        }
      case 'data-ciphers':
        if (args.length == 1 &&
            args.first
                .toUpperCase()
                .split(':')
                .every(allowedCiphers.contains)) {
          origDataCiphers = args.first.toUpperCase();
        } else {
          drop('data-ciphers 含不支持的算法，已丢弃');
        }
      case 'data-ciphers-fallback':
        if (args.length == 1 &&
            allowedCiphers.contains(args.first.toUpperCase())) {
          origFallback = args.first.toUpperCase();
        }
      case 'auth':
        if (args.length == 1 &&
            const {'SHA1', 'SHA256', 'SHA384', 'SHA512'}
                .contains(args.first.toUpperCase())) {
          keep(head, 'auth ${args.first.toUpperCase()}');
        } else {
          drop('auth ${args.join(' ')} 不支持，已丢弃');
        }
      case 'remote-cert-tls':
        if (args.length == 1 && args.first == 'server') {
          keep(head, 'remote-cert-tls server');
        }
      case 'verify-x509-name':
        if (args.length == 2 &&
            const {'name', 'name-prefix', 'subject'}.contains(args.last)) {
          keep(head, line);
        } else {
          drop('verify-x509-name 形式不支持，已丢弃');
        }
      case 'tls-version-min':
        if (args.length == 1 && const {'1.2', '1.3'}.contains(args.first)) {
          origTlsMin = args.first;
        }
      case 'tls-version-max':
        if (args.length == 1 && const {'1.2', '1.3'}.contains(args.first)) {
          origTlsMax = args.first;
        }
      case 'key-direction':
        if (args.length == 1 && const {'0', '1'}.contains(args.first)) {
          keep(head, 'key-direction ${args.first}');
        }
      case 'setenv':
        if (args.length == 2 &&
            args.first == 'client_cert' &&
            const {'0', '1'}.contains(args.last)) {
          keep(head, 'setenv CLIENT_CERT ${args.last}');
        } else {
          drop('setenv ${args.join(' ')} 不支持，已丢弃');
        }
      case 'reneg-sec':
        if (args.length == 1) origReneg = args.first;
      case 'redirect-gateway':
        if (b.routeMode == 'keep' &&
            args.every(const {'def1', 'ipv6', '!ipv4', 'bypass-dhcp', 'bypass-dns'}
                .contains)) {
          keep(head, line.toLowerCase());
        }
      case 'comp-lzo':
      case 'compress':
        drop('压缩指令链引擎不支持（桥内 compression=no），已丢弃；'
            '服务器强制压缩则连不上，需换配置');
      case 'dhcp-option':
        drop('dhcp-option DNS 链内不生效：DNS 由链引擎解析/服务器下发，'
            'Buff 快速 DNS 只对外部客户端有效');
      case 'socks-proxy':
      case 'http-proxy':
        drop('$head 已丢弃：WARP 承载由链引擎完成，不写代理指令');
      default:
        // Buff 管理项下面统一重发，不算丢弃；其余白名单外如实报告。
        const managed = <String>{
          'verb', 'connect-timeout', 'connect-retry', 'server-poll-timeout',
          'ping', 'ping-restart', 'ping-exit', 'keepalive', 'tun-mtu',
          'mssfix', 'explicit-exit-notify', 'persist-tun', 'persist-key',
          'nobind', 'auth-nocache', 'resolv-retry',
        };
        if (head == 'route-nopull') {
          drop('route-nopull 链内未保留：服务器下发路由会被接受，'
              '与原配置「不拉路由」语义不同');
        }
        if (head != 'route-nopull' && !managed.contains(head)) {
          drop('$head 链引擎白名单外，已丢弃（外部客户端版保留）');
        }
    }
  }

  // --- Buff 参数落地（白名单能表达的；计时器含 WARP 拨号耗时） ---
  final out = StringBuffer()
    ..writeln('# ゼロ chain: published remote only, allowlisted directives');
  if (!hasClient) out.writeln('client');
  if (!hasDev) out.writeln('dev tun');
  for (final r in remotes) {
    out.writeln('remote ${r.host} ${r.port}');
  }
  if (chosenProto.isNotEmpty) {
    out.writeln('proto ${isTcp ? 'tcp-client' : 'udp'}');
  }
  if (b.dialStrategy == 'random' && remotes.length > 1) {
    out.writeln('remote-random');
  }
  out.writeln(kept.join('\n'));
  if (hasAuthUserPass) out.writeln('auth-user-pass');
  out.writeln('verb ${b.verb.clamp(0, 3)}');
  // connect-timeout 在桥内映射为整次尝试计时（含 WARP 拨号+TLS），
  // 8-10s 的快切值会误杀慢拨号：下限 15s，上限 60s。
  var connectTimeout = b.connectTimeout;
  if (connectTimeout < 15) {
    drop('connect-timeout ${b.connectTimeout}s 含 WARP 拨号耗时太短，链内抬到 15s');
    connectTimeout = 15;
  }
  out.writeln('connect-timeout ${connectTimeout.clamp(15, 60)}');
  out.writeln('connect-retry ${b.reconnect == 'aggressive' ? 1 : 2}');
  // server-poll 从尝试开始计时（含 WARP 拨号），3-5s 会在首包发出前
  // 就重启死循环：下限 12s。
  var serverPoll = b.udpFastReconnect && isUdp ? 3 : b.serverPoll;
  if (serverPoll > 0 && serverPoll < 12) {
    drop('server-poll-timeout ${serverPoll}s 含 WARP 拨号耗时太短，链内抬到 12s');
    serverPoll = 12;
  }
  if (serverPoll > 0) {
    out.writeln('server-poll-timeout ${serverPoll.clamp(12, 30)}');
  }
  out.writeln('resolv-retry infinite');
  if (b.nobind) out.writeln('nobind');
  if (b.persist) {
    out
      ..writeln('persist-tun')
      ..writeln('persist-key');
  }
  if (b.authNocache) out.writeln('auth-nocache');
  // reneg：Buff 正值优先；Buff 0/不写时尊重原配置（含 0=不断，
  // 旧版把原 reneg-sec 0 丢成默认 3600）；无原值且 Buff 0 写 0。
  final origRenegSec = int.tryParse(origReneg ?? '');
  final reneg = b.reneg > 0
      ? b.reneg
      : (origRenegSec != null && origRenegSec >= 0
          ? origRenegSec
          : (b.reneg == 0 ? 0 : null));
  if (reneg != null) out.writeln('reneg-sec $reneg');
  // tls-version-min/max 成对：Buff min 优先，冲突的原 max 丢弃报告。
  final effTlsMin = const {'1.2', '1.3'}.contains(b.tlsVersionMin)
      ? b.tlsVersionMin
      : origTlsMin;
  var effTlsMax = origTlsMax;
  if (effTlsMin != null &&
      effTlsMax != null &&
      double.parse(effTlsMax) < double.parse(effTlsMin)) {
    drop('tls-version-max $effTlsMax 与 tls-version-min $effTlsMin '
        '冲突，已丢弃 max');
    effTlsMax = null;
  }
  if (effTlsMin != null) out.writeln('tls-version-min $effTlsMin');
  if (effTlsMax != null) out.writeln('tls-version-max $effTlsMax');
  // cipher 家族只发一份：data-ciphers + fallback，原 cipher 转
  // fallback 不与 data-ciphers 并存重复。
  if (b.cipherPref != 'keep') {
    final ciphers = switch (b.cipherPref) {
      'chacha' => 'CHACHA20-POLY1305:AES-256-GCM:AES-128-GCM',
      'aesgcm' => 'AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305',
      _ => 'AES-256-GCM:CHACHA20-POLY1305:AES-128-GCM',
    };
    out.writeln('data-ciphers $ciphers');
    final fb = origFallback ?? origCipher;
    if (fb != null) out.writeln('data-ciphers-fallback $fb');
  } else if (origDataCiphers != null) {
    out.writeln('data-ciphers $origDataCiphers');
    final fb = origFallback ?? origCipher;
    if (fb != null) out.writeln('data-ciphers-fallback $fb');
    if (origCipher != null && origFallback == null) {
      drop('cipher 与 data-ciphers 并存：cipher 已转 '
          'data-ciphers-fallback，不重复写');
    }
  } else if (origFallback != null) {
    out.writeln('data-ciphers-fallback $origFallback');
  } else if (origCipher != null) {
    out.writeln('cipher $origCipher');
  }
  // 保活：只写 ping/ping-restart 一组（keepalive 在 OpenVPN3 是
  // push-only 语义，重复写只会互相覆盖）；服务器 push 可再覆盖。
  var (ping, pingRestart) = switch (b.keepalive) {
    'aggressive' => isTcp ? (5, 30) : (5, 25),
    'off' => (30, 180),
    _ => isTcp ? (10, 60) : (5, 30),
  };
  if (b.watchdog) {
    final wd = isTcp ? (10, 60) : (5, 30);
    if (wd.$1 < ping) ping = wd.$1;
    if (wd.$2 < pingRestart) pingRestart = wd.$2;
  }
  out
    ..writeln('ping $ping')
    ..writeln('ping-restart $pingRestart');
  if (isUdp && b.explicitExit) out.writeln('explicit-exit-notify 1');
  // 双层封装（WARP+OpenVPN）tun-mtu 封顶 1400 防外层分片，下限 1280
  // 是链引擎白名单下限；mssfix 再留 IP/TCP 头 40。
  var mtu = b.mtu;
  if (mtu == 0) {
    drop('tun-mtu 未设：链内默认 1400 防双层封装分片');
    mtu = 1400;
  } else if (mtu < 1280 || mtu > 1400) {
    drop('tun-mtu $mtu 链内钳到 ${mtu.clamp(1280, 1400)}（白名单下限/双层封装上限）');
    mtu = mtu.clamp(1280, 1400);
  }
  out.writeln('tun-mtu $mtu');
  if (b.mssfix) out.writeln('mssfix ${mtu - 40}');
  if (b.routeMode == 'redirect' && !a.hasRouteNopull) {
    out.writeln('redirect-gateway def1');
  }
  if (b.bufKb != 0) {
    drop('sndbuf/rcvbuf 链内无效（外部传输）：发送队列由桥 tcp-queue-limit 管理');
  }
  return (out.toString(), dropped);
}

// ---------------------------------------------------------------------------
// 连接前探测结果 / 排序 / MTU 建议 / 失败诊断（纯逻辑，探测在界面层）
// ---------------------------------------------------------------------------

/// remote 实际协议：后缀 > 全局 proto > ''（未写明保持未知，
/// 绝不猜 UDP——猜错就是拿错协议拨号）。
String effectiveProto(OvpnRemote r, OvpnAnalysis a) =>
    r.proto.isNotEmpty ? r.proto : a.globalProto;

class RemoteProbe {
  const RemoteProbe({
    required this.remote, required this.proto, required this.reachable,
    this.latencyMs, this.dnsMs, required this.detail,
  });
  final OvpnRemote remote;
  final String proto;

  /// true 可达 / false 不可达 / null 不确定（如 tls-crypt 服务器丢弃探测包）。
  final bool? reachable;
  final int? latencyMs;
  final int? dnsMs;
  final String detail;
  String get label => '${remote.host}:${remote.port} $proto';
}

/// 排序：可达(延迟升序) > 不确定 > 不可达；同级保持原顺序。
/// [china] 大陆加权：TCP 可达优先于 UDP（UDP 易被 QoS/封），443/8443 等
/// 常见端口加分，非标准 UDP 端口降权；仍只排已公开 remote。
const Set<int> _chinaPreferredPorts = <int>{443, 8443, 4443, 1194};

List<RemoteProbe> rankProbes(List<RemoteProbe> probes,
    {bool china = false, bool chainViaWarp = false}) {
  final indexed = probes.asMap().entries.toList();
  // 探测是直连视角。WARP 链式时直连不可达可能只是本地封锁、经 WARP
  // 完全可达，不能把它排到不确定之后甚至等同死节点：可达优先，
  // 其余保持原顺序（不确定与直连不可达同级）。
  int tier(RemoteProbe p) => p.reachable == true
      ? 0
      : (chainViaWarp ? 1 : (p.reachable == null ? 1 : 2));
  int adjusted(RemoteProbe p) {
    var v = p.latencyMs ?? 1 << 30;
    if (china && p.reachable == true) {
      if (p.proto == 'udp') v += 120; // UDP QoS/丢包风险惩罚
      if (!_chinaPreferredPorts.contains(p.remote.port)) v += 40;
    }
    return v;
  }
  final score = <int, int>{for (final e in indexed) e.key: adjusted(e.value)};
  indexed.sort((x, y) {
    final t = tier(x.value).compareTo(tier(y.value));
    if (t != 0) return t;
    final l = score[x.key]!.compareTo(score[y.key]!);
    return l != 0 ? l : x.key.compareTo(y.key);
  });
  return indexed.map((e) => e.value).toList();
}

/// 探测结论 → 走法建议。探测是直连网络视角；全不可达时 WARP 链可能绕过封锁。
String probeRecommendation(List<RemoteProbe> ranked, OvpnAnalysis a) {
  if (ranked.isEmpty) return '无 remote 可探测。';
  final best = ranked.first;
  final anyTcpOk = ranked.any((p) => p.proto == 'tcp' && p.reachable == true);
  final udpBad = ranked.where((p) => p.proto == 'udp')
      .every((p) => p.reachable != true);
  if (best.reachable == true) {
    final ms = best.latencyMs ?? 0;
    if (ms <= 150) return '直连探测 ${best.label} ${ms}ms 很快，建议直连 OpenVPN（少一层 WARP 更快）。';
    if (ms <= 400) return '直连可达但 ${ms}ms 偏高，可直连；慢就切 WARP→OpenVPN 对比。';
    return '直连延迟 ${ms}ms 很高，建议 WARP→OpenVPN 试试（WARP 入口可能更近）。';
  }
  if (anyTcpOk && udpBad) {
    return 'UDP 无响应但 TCP 可达：网络可能封 UDP，建议优先 TCP remote（已公开才用）。';
  }
  if (a.hasTlsCrypt || a.hasTlsAuth) {
    return '探测无响应不等于不可达：tls-crypt/tls-auth 服务器会丢弃无密钥探测包，建议直接拨号验证。';
  }
  return '直连探测全不可达：端口可能被封，建议 WARP→OpenVPN 绕行，或换网络再测。';
}

/// MTU 建议：高延迟/UDP 无响应倾向小 MTU 防分片黑洞。
(int, String) suggestMtu(List<RemoteProbe> ranked, OvpnAnalysis a) {
  final best = ranked.isEmpty ? null : ranked.first;
  if (a.isTcp) return (1400, 'TCP 配置 mssfix 1400 即可，分片由 TCP 处理。');
  if (best == null || best.reachable != true) {
    return (1280, '探测不佳（或协议未写明）：tun-mtu 1280+mssfix 1240 最抗分片黑洞，代价是吞吐略降。');
  }
  final ms = best.latencyMs ?? 0;
  if (ms > 300) return (1360, '延迟 ${ms}ms 偏高：1360 平衡分片风险与吞吐。');
  return (1400, '延迟 ${ms}ms 良好：1400 吞吐最好；若大文件卡顿再降 1360/1280。');
}

class OvpnDiagnosis {
  const OvpnDiagnosis(this.stage, this.cause, this.advice, this.fixPreset);
  final String stage; // DNS解析/端口连接/TLS握手/认证/路由下发/数据通道/压缩兼容
  final String cause;
  final String advice;
  final String fixPreset; // 一键修复套用的预设 id
}

/// 粘贴 OpenVPN 日志 → 失败阶段分类 + 一键修复预设。只做模式匹配，不猜服务器。
OvpnDiagnosis classifyOvpnLog(String log) {
  final l = log.toLowerCase();
  bool has(List<String> ks) => ks.any(l.contains);
  if (has(['auth_failed', 'auth-failure', 'authentication failed'])) {
    return const OvpnDiagnosis('认证', '账号密码被拒或需二次验证。',
        '到链式出口页核对凭据；auth-retry 已开仍失败就是凭据问题。', 'stable');
  }
  if (has(['cannot resolve', 'name resolution', 'getaddrinfo', 'resolv'])) {
    return const OvpnDiagnosis('DNS解析', 'remote 域名解析失败（本地 DNS 污染/无网）。',
        '开快速 DNS 或换 DNS 预设；resolv-retry 已开。', 'stable');
  }
  if (has(['connection refused', 'connection reset', 'errno=111', 'errno=104'])) {
    return const OvpnDiagnosis('端口连接', '端口被拒/重置：服务未开或被防火墙拦截。',
        '探测排序换 remote；TCP 公开时优先 TCP；或 WARP→OpenVPN 绕行。', 'antiblock');
  }
  if (has(['tls error', 'tls handshake', 'certificate', 'verify error', 'expired'])) {
    return const OvpnDiagnosis('TLS握手', '证书/TLS 校验失败或系统时间偏差。',
        '校准系统时间；证书过期只能换新配置，Buff 修不了。', 'stable');
  }
  if (has(['comp-lzo', 'compress', 'bad compression'])) {
    return const OvpnDiagnosis('压缩兼容', '服务器强制压缩而本地已去压缩（或反之）。',
        '关掉「去压缩」重试。', 'stable');
  }
  if (has([
    'add_route', 'route add', 'cannot add route', 'ipconfig', 'ifconfig',
    'route.exe',
  ])) {
    return const OvpnDiagnosis('路由下发', '路由/TUN 配置失败（权限或残留路由）。',
        '重连让引擎回收 TUN；关 redirect-gateway 跟随配置。', 'stable');
  }
  if (has(['replay', 'packet id', 'auth packet'])) {
    return const OvpnDiagnosis('数据通道', '重放窗口/包序异常，网络抖动或中间设备改包。',
        'replay-window 已开；降 MTU 1280 试。', 'antiblock');
  }
  if (has(['inactivity timeout', 'ping-restart', 'connection timed out', 'handshake timeout'])) {
    return const OvpnDiagnosis('端口连接', '握手超时：UDP 被封/丢包或服务器无响应。',
        '探测排序+抗封锁预设（小 MTU/激进保活）；TCP 公开时切 TCP。', 'antiblock');
  }
  if (has(['initialization sequence completed'])) {
    return const OvpnDiagnosis('数据通道', '日志显示已连通，慢多半是 MTU/缓冲/线路问题。',
        '套速度预设（大缓冲+DCO+去压缩），MTU 按探测建议。', 'speed');
  }
  return const OvpnDiagnosis('未知阶段', '日志未命中已知模式。',
      'verb 调 4 重连，贴最后 30 行再诊断；先套全方面综合。', 'allround');
}

// ---------------------------------------------------------------------------
// 错误指南（错误中心）
// ---------------------------------------------------------------------------

abstract final class ErrorFixAction {
  static const String tutorial = 'tutorial';
  static const String clearCache = 'clear_cache';
  static const String openDiagnostics = 'open_diagnostics';
  static const String openOpenVpn = 'open_openvpn';
  static const String openAdvanced = 'open_advanced';
}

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
  final String fixActionId;
  final String fixLabel;
  final List<String> steps;

  bool get hasOneTapFix => fixActionId != ErrorFixAction.tutorial;
}

const List<ErrorGuide> errorGuides = <ErrorGuide>[
  ErrorGuide(
    id: 'system_proxy_mismatch',
    title: '系统代理不一致（开了没生效 / 关了还在走代理）',
    cause: '保存的系统代理开关与系统实际设置对不上，常见于其他代理软件改过系统代理、或异常退出没还原。',
    fixActionId: ErrorFixAction.openDiagnostics,
    fixLabel: '去诊断页核对',
    steps: <String>[
      '打开完整诊断，看「系统代理」是否提示不一致。',
      '不一致就把系统代理开关关掉再打开，重新写入。',
      '检查其他代理软件是否也在改系统代理，先退出它们。',
      '改完重启浏览器再试。',
    ],
  ),
  ErrorGuide(
    id: 'kill_switch_blocking',
    title: 'Kill Switch 拦截导致断网',
    cause: 'Kill Switch 在隧道未连通时阻断全部流量防泄漏，隧道断开时看起来像连上 Wi-Fi 却没网。',
    fixActionId: ErrorFixAction.tutorial,
    fixLabel: '看教程',
    steps: <String>[
      '先看首页状态：隧道断开/重连中时拦截是预期行为。',
      '点连接等隧道恢复，网络自动放行。',
      '急需上网可临时关 Kill Switch，恢复后记得打开。',
    ],
  ),
  ErrorGuide(
    id: 'dns_bypass_leak',
    title: 'DNS 跳过隧道（泄漏 / 解析与出口不一致）',
    cause: 'DNS 查询没走隧道而从本地运营商出去，会暴露域名，解析地区也可能与出口不一致。',
    fixActionId: ErrorFixAction.openAdvanced,
    fixLabel: '去高级设置改 DNS',
    steps: <String>[
      '高级设置 DNS 区确认不是系统/明文本地 DNS。',
      '推荐 DoH 预设（如 Cloudflare），加密且经隧道解析。',
      '安卓私人 DNS 若设了第三方 DoT 可能绕过，改回自动。',
      '改完跑完整诊断确认 DNS 不再报警。',
    ],
  ),
  ErrorGuide(
    id: 'cache_corrupt',
    title: '缓存损坏（界面数据错乱 / 列表不刷新）',
    cause: '本地缓存损坏或与新版本不兼容。清缓存只删缓存类数据，不动账号和设置。',
    fixActionId: ErrorFixAction.clearCache,
    fixLabel: '一键清缓存',
    steps: <String>[
      '点一键清缓存，确认范围（只清缓存）。',
      '清完重启应用让缓存重新生成。',
    ],
  ),
  ErrorGuide(
    id: 'endpoint_unreachable_udp_blocked',
    title: '端点不可达 / UDP 被封（一直连接中）',
    cause: 'WARP 端点连不上或网络封 UDP（校园网/公司网常见），MASQUE/QUIC 依赖 UDP。',
    fixActionId: ErrorFixAction.openOpenVpn,
    fixLabel: '去 OpenVPN 优化',
    steps: <String>[
      '先换网络（如热点）确认是不是当前网络问题。',
      '若 .ovpn 公开了 TCP remote，可走 WARP→OpenVPN(TCP) 链式出口绕过 UDP 封锁；没公开 TCP 就没有，不猜。',
      '高级设置换传输策略/端点预设再连。',
      '检查系统时间，偏差也会握手失败。',
    ],
  ),
  ErrorGuide(
    id: 'openvpn_connect_fail',
    title: 'OpenVPN 出口连不上',
    cause: '常见于凭据缺失、服务器强制压缩、tls-crypt 密钥不匹配，或配置只公开 UDP 而网络封 UDP。',
    fixActionId: ErrorFixAction.openOpenVpn,
    fixLabel: '去 OpenVPN 优化',
    steps: <String>[
      '需账号密码的配置到链式出口页补凭据。',
      'Buff 里关掉「去压缩」重试（服务器强制 comp 时）。',
      '确认 remote/端口/协议是配置已公开的，不改猜。',
      '看 verb 日志最后几行定位握手失败原因。',
    ],
  ),
  ErrorGuide(
    id: 'tun_residue',
    title: 'TUN 残留（断开后仍无网 / 路由错乱）',
    cause: '异常退出后虚拟网卡或路由没清干净，流量还导向已不存在的 TUN。',
    fixActionId: ErrorFixAction.tutorial,
    fixLabel: '看教程',
    steps: <String>[
      '重新打开应用，连接一次再正常断开，让它回收 TUN。',
      'Windows 设备管理器残留虚拟网卡可禁用再启用。',
      '安卓系统 VPN 设置确认无残留常开 VPN。',
    ],
  ),
];

/// v2.5 remote 排名可解释：复述 rankProbes 的真实档位与加权——
/// 可达优先、链式时直连不可达不判死、抗封锁档 UDP/非标准端口
/// 惩罚、协议未写明不猜。只解释已公开 remote，不生成新 remote。
String remoteProbeExplanation(
  RemoteProbe p, {
  bool china = false,
  bool chainViaWarp = false,
}) {
  final parts = <String>[];
  if (p.proto.isEmpty) {
    parts.add('协议未写明（不猜 TCP/UDP，未探测）');
  } else {
    parts.add('${p.proto.toUpperCase()} 为配置已公开协议');
  }
  switch (p.reachable) {
    case true:
      parts.add('直连可达 ${p.latencyMs ?? '-'}ms（排在不确定/不可达前）');
      if (china && p.proto == 'udp') {
        parts.add('抗封锁档 UDP +120ms 惩罚（易被 QoS/封）');
      }
      if (china && !_chinaPreferredPorts.contains(p.remote.port)) {
        parts.add('抗封锁档非标准端口 ${p.remote.port} +40ms 惩罚');
      }
    case null:
      parts.add('探测不确定（tls-crypt/auth 可能丢弃探测包，不判死）');
    case false:
      parts.add(chainViaWarp
          ? '直连不可达（链式经 WARP 可能绕过，不判死、与不确定同级）'
          : '直连不可达（排在最后）');
  }
  if (p.dnsMs != null) parts.add('DNS ${p.dnsMs}ms');
  return parts.join(' · ');
}
