// Copy shared by the exit picker, the VPN Gate country mode and Home. Locale
// identifiers match the other catalogs.
const kExitChoiceCatalogs = <String, Map<String, String>>{
  'en': {
    'exit_chain_notice':
        "The selected node relays your traffic. Its operator can see the addresses you visit and any unencrypted content.",
    'exit_switch_connected': "Choosing reconnects right away.",
    'exit_nodes_count': "Nodes: {n}",
    'exit_manage_chain': "Manage chain proxy",
    'exit_add_profile': "Add a configuration",
    'exit_gate_country_hint':
        "Starts with the nodes that passed a test most recently. If one cannot connect, the next is used.",
    'exit_unconfirmed': "Exit location not confirmed",
    'exit_change': "Choose another exit",
    'exit_gate_no_nodes':
        "No VPN Gate node is available in this country. Choose another country or exit.",
  },
  'zh_CN': {
    'exit_chain_notice': "流量将由所选节点转发，节点运营者可以看到你访问的地址和未加密的内容。",
    'exit_switch_connected': "选择后会立即重新连接。",
    'exit_nodes_count': "{n} 个节点",
    'exit_manage_chain': "管理链式代理",
    'exit_add_profile': "添加配置",
    'exit_gate_country_hint': "优先使用最近实测成功的节点，连接失败时自动切换到下一个。",
    'exit_unconfirmed': "出口位置未确认",
    'exit_change': "更换出口",
    'exit_gate_no_nodes': "该国家暂无可用的 VPN Gate 节点，请选择其他国家或出口。",
  },
  'zh_TW': {
    'exit_chain_notice': "流量將由所選節點轉送，節點營運者可以看到你造訪的位址和未加密的內容。",
    'exit_switch_connected': "選擇後會立即重新連線。",
    'exit_nodes_count': "{n} 個節點",
    'exit_manage_chain': "管理鏈式代理",
    'exit_add_profile': "新增設定",
    'exit_gate_country_hint': "優先使用最近實測成功的節點，連線失敗時自動切換到下一個。",
    'exit_unconfirmed': "出口位置未確認",
    'exit_change': "更換出口",
    'exit_gate_no_nodes': "此國家目前沒有可用的 VPN Gate 節點，請選擇其他國家或出口。",
  },
  'zh_HK': {
    'exit_chain_notice': "流量將由所選節點轉發，節點營運者可以看到你瀏覽的地址和未加密的內容。",
    'exit_switch_connected': "選擇後會立即重新連線。",
    'exit_nodes_count': "{n} 個節點",
    'exit_manage_chain': "管理鏈式代理",
    'exit_add_profile': "新增設定",
    'exit_gate_country_hint': "優先使用最近實測成功的節點，連線失敗時自動切換到下一個。",
    'exit_unconfirmed': "出口位置未確認",
    'exit_change': "更換出口",
    'exit_gate_no_nodes': "此國家暫時沒有可用的 VPN Gate 節點，請選擇其他國家或出口。",
  },
  'ja': {
    'exit_chain_notice':
        "通信は選択したノードを経由します。ノードの運営者は、アクセス先のアドレスと暗号化されていない内容を見ることができます。",
    'exit_switch_connected': "選択するとすぐに再接続します。",
    'exit_nodes_count': "ノード {n} 台",
    'exit_manage_chain': "チェーンプロキシを管理",
    'exit_add_profile': "設定を追加",
    'exit_gate_country_hint': "直近のテストに成功したノードから使用し、接続できない場合は次のノードに切り替えます。",
    'exit_unconfirmed': "出口の場所は未確認",
    'exit_change': "別の出口を選択",
    'exit_gate_no_nodes': "この国で利用できる VPN Gate ノードがありません。別の国または出口を選択してください。",
  },
  'ko': {
    'exit_chain_notice':
        "선택한 노드가 트래픽을 중계합니다. 노드 운영자는 접속하는 주소와 암호화되지 않은 내용을 볼 수 있습니다.",
    'exit_switch_connected': "선택하면 바로 다시 연결합니다.",
    'exit_nodes_count': "노드 {n}개",
    'exit_manage_chain': "체인 프록시 관리",
    'exit_add_profile': "구성 추가",
    'exit_gate_country_hint':
        "가장 최근 테스트에 성공한 노드부터 사용하고, 연결할 수 없으면 다음 노드로 바꿉니다.",
    'exit_unconfirmed': "출구 위치 미확인",
    'exit_change': "다른 출구 선택",
    'exit_gate_no_nodes':
        "이 국가에서 사용할 수 있는 VPN Gate 노드가 없습니다. 다른 국가나 출구를 선택하세요.",
  },
};
