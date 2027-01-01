// Importing and exporting an upstream usque config.json. Error messages are
// fixed text; never interpolate file contents or backend diagnostics. The only
// placeholder, {scene}, is the name of the scene an import saved, which comes
// from the account name rather than from the file.
const kConfigTransferCatalogs = <String, Map<String, String>>{
  'en': {
    'cfg_import_title': "Import config.json",
    'cfg_import_subtitle':
        "Use an account file made by usque or another ZERO app.",
    'cfg_relogin_title': "Sign in again",
    'cfg_choose_file': "Choose config.json…",
    'cfg_change_file': "Choose another file…",
    'cfg_file_selected': "Selected file:",
    'cfg_file_none': "No file chosen.",
    'cfg_zero_trust_switch': "This is an organization (Zero Trust) account",
    'cfg_zero_trust_switch_hint':
        "Files from upstream usque do not say whether the account belongs to an organization. Files exported by this app do.",
    'cfg_note_consumer':
        "Custom endpoint addresses in the file are saved as a new scene bound to this account. The endpoint settings of your accounts do not change. Only import a file from a source you trust.",
    'cfg_note_zero_trust':
        "The endpoint addresses in the file are applied to this organization account only, without checking that they belong to Cloudflare. Only import a file from a source you trust.",
    'cfg_export_title': "Export config.json?",
    'cfg_export_body':
        "The file holds this account's private key and access token in plain text, in the format upstream usque reads, together with the endpoint addresses. Anyone who has it can use the account, so keep it private.",
    'cfg_export_body_zero_trust':
        "The file holds this device's organization-issued credentials in plain text, in the format upstream usque reads, together with the endpoint addresses. Anyone who has it can use the device. Removing the account here does not revoke it: ask your administrator to remove the device in the Zero Trust dashboard.",
    'cfg_export_action': "Export",
    'cfg_err_invalid':
        "This is not a usable usque config.json. It needs the account keys, the endpoint public key, an ID, an access token and both addresses.",
    'cfg_err_too_large':
        "The file is too large to be a config.json (the limit is 32 KiB).",
    'cfg_err_team_required': "Enter the organization team name for this file.",
    'cfg_err_zero_trust_endpoint':
        "An organization config.json must contain both endpoint_v4 and endpoint_v6.",
    'cfg_err_rejected':
        "Cloudflare rejected the credentials in this file. The device may have been removed.",
    'cfg_err_exists':
        "This account already has working sign-in information, so the file was not imported. Add a new account instead.",
    'cfg_err_unavailable': "This version cannot import a config.json.",
    'cfg_err_picker': "The file picker is unavailable or already open.",
    'cfg_err_read_failed': "The file could not be read.",
    'cfg_err_file_required': "Choose a config.json first.",
    'cfg_err_provider_mismatch':
        "The file's account type does not match this account. A WARP account and an organization account cannot replace each other.",
    'cfg_scene_library_full':
        "The scene library is full, so the file's endpoint addresses will not be saved as a scene. The account is still imported.",
    'cfg_scene_saved':
        "The file's endpoint addresses were saved as the scene “{scene}”.",
    'identity_provider_change_unsupported':
        "An account's type cannot be changed. A WARP account and an organization account cannot replace each other.",
  },
  'zh_CN': {
    'cfg_import_title': "导入 config.json",
    'cfg_import_subtitle': "使用 usque 或其他 ZERO 应用生成的账号文件。",
    'cfg_relogin_title': "重新登录",
    'cfg_choose_file': "选择 config.json…",
    'cfg_change_file': "选择其他文件…",
    'cfg_file_selected': "已选文件：",
    'cfg_file_none': "尚未选择文件。",
    'cfg_zero_trust_switch': "这是组织（Zero Trust）账号",
    'cfg_zero_trust_switch_hint': "上游 usque 生成的文件不会标明账号是否属于组织；本应用导出的文件会标明。",
    'cfg_note_consumer': "文件中的自定义端点地址会保存为绑定此账号的新场景，各账号的端点设置不会改变。请只导入来源可信的文件。",
    'cfg_note_zero_trust':
        "文件中的端点地址只应用于此组织账号，且不会检查它们是否属于 Cloudflare。请只导入来源可信的文件。",
    'cfg_export_title': "导出 config.json？",
    'cfg_export_body':
        "该文件以明文保存此账号的私钥和访问令牌（格式与上游 usque 一致），并附带端点地址。任何拿到它的人都可以使用此账号，请妥善保管。",
    'cfg_export_body_zero_trust':
        "该文件以明文保存此设备由组织签发的凭据（格式与上游 usque 一致），并附带端点地址。任何拿到它的人都可以使用此设备。在此删除账号并不会吊销该设备，请联系管理员在 Zero Trust 后台移除设备。",
    'cfg_export_action': "导出",
    'cfg_err_invalid': "这不是可用的 usque config.json。文件必须包含账号密钥、端点公钥、ID、访问令牌和两个地址。",
    'cfg_err_too_large': "文件过大，不是有效的 config.json（上限为 32 KiB）。",
    'cfg_err_team_required': "请输入此文件所属的组织团队名称。",
    'cfg_err_zero_trust_endpoint':
        "组织账号的 config.json 必须同时包含 endpoint_v4 和 endpoint_v6。",
    'cfg_err_rejected': "Cloudflare 拒绝了此文件中的凭据，该设备可能已被移除。",
    'cfg_err_exists': "此账号已有可用的 WARP 登录信息，因此未导入该文件。请改为添加新账号。",
    'cfg_err_unavailable': "当前版本无法导入 config.json。",
    'cfg_err_picker': "文件选择器不可用，或已经打开。",
    'cfg_err_read_failed': "无法读取该文件。",
    'cfg_err_file_required': "请先选择 config.json。",
    'cfg_err_provider_mismatch': "文件的账号类型与此账号不一致。WARP 账号与组织账号不能互相替换。",
    'cfg_scene_library_full': "场景库已满，文件中的端点地址不会保存为场景，账号仍会照常导入。",
    'cfg_scene_saved': "文件中的端点地址已保存为场景“{scene}”。",
    'identity_provider_change_unsupported': "账号类型无法更改。WARP 账号与组织账号不能互相替换。",
  },
  'zh_TW': {
    'cfg_import_title': "匯入 config.json",
    'cfg_import_subtitle': "使用 usque 或其他 ZERO 應用程式產生的帳號檔案。",
    'cfg_relogin_title': "重新登入",
    'cfg_choose_file': "選擇 config.json…",
    'cfg_change_file': "選擇其他檔案…",
    'cfg_file_selected': "已選檔案：",
    'cfg_file_none': "尚未選擇檔案。",
    'cfg_zero_trust_switch': "這是組織（Zero Trust）帳號",
    'cfg_zero_trust_switch_hint': "上游 usque 產生的檔案不會標明帳號是否屬於組織；本應用程式匯出的檔案會標明。",
    'cfg_note_consumer': "檔案中的自訂端點位址會儲存為綁定此帳號的新情境，各帳號的端點設定不會改變。請只匯入來源可信的檔案。",
    'cfg_note_zero_trust':
        "檔案中的端點位址只會套用於此組織帳號，且不會檢查它們是否屬於 Cloudflare。請只匯入來源可信的檔案。",
    'cfg_export_title': "匯出 config.json？",
    'cfg_export_body':
        "此檔案會以純文字儲存此帳號的私密金鑰與存取權杖（格式與上游 usque 相同），並附帶端點位址。任何取得它的人都能使用此帳號，請妥善保管。",
    'cfg_export_body_zero_trust':
        "此檔案會以純文字儲存此裝置由組織核發的憑證（格式與上游 usque 相同），並附帶端點位址。任何取得它的人都能使用此裝置。在此刪除帳號並不會撤銷該裝置，請聯絡管理員在 Zero Trust 後台移除裝置。",
    'cfg_export_action': "匯出",
    'cfg_err_invalid':
        "這不是可用的 usque config.json。檔案必須包含帳號金鑰、端點公開金鑰、ID、存取權杖與兩個位址。",
    'cfg_err_too_large': "檔案過大，不是有效的 config.json（上限為 32 KiB）。",
    'cfg_err_team_required': "請輸入此檔案所屬的組織團隊名稱。",
    'cfg_err_zero_trust_endpoint':
        "組織帳號的 config.json 必須同時包含 endpoint_v4 與 endpoint_v6。",
    'cfg_err_rejected': "Cloudflare 拒絕了此檔案中的憑證，該裝置可能已被移除。",
    'cfg_err_exists': "此帳號已有可用的 WARP 登入資訊，因此未匯入該檔案。請改為新增帳號。",
    'cfg_err_unavailable': "目前版本無法匯入 config.json。",
    'cfg_err_picker': "檔案選擇器無法使用，或已經開啟。",
    'cfg_err_read_failed': "無法讀取該檔案。",
    'cfg_err_file_required': "請先選擇 config.json。",
    'cfg_err_provider_mismatch': "檔案的帳號類型與此帳號不一致。WARP 帳號與組織帳號無法互相取代。",
    'cfg_scene_library_full': "情境庫已滿，檔案中的端點位址不會儲存為情境，帳號仍會照常匯入。",
    'cfg_scene_saved': "檔案中的端點位址已儲存為情境「{scene}」。",
    'identity_provider_change_unsupported': "帳號類型無法變更。WARP 帳號與組織帳號無法互相取代。",
  },
  'zh_HK': {
    'cfg_import_title': "匯入 config.json",
    'cfg_import_subtitle': "使用 usque 或其他 ZERO 應用程式產生的帳戶檔案。",
    'cfg_relogin_title': "重新登入",
    'cfg_choose_file': "選擇 config.json…",
    'cfg_change_file': "選擇其他檔案…",
    'cfg_file_selected': "已選檔案：",
    'cfg_file_none': "尚未選擇檔案。",
    'cfg_zero_trust_switch': "這是組織（Zero Trust）帳戶",
    'cfg_zero_trust_switch_hint': "上游 usque 產生的檔案不會註明帳戶是否屬於組織；本應用程式匯出的檔案會註明。",
    'cfg_note_consumer': "檔案中的自訂端點位址會儲存為綁定此帳戶的新情境，各帳戶的端點設定不會改變。請只匯入來源可信的檔案。",
    'cfg_note_zero_trust':
        "檔案中的端點位址只會套用於此組織帳戶，亦不會檢查它們是否屬於 Cloudflare。請只匯入來源可信的檔案。",
    'cfg_export_title': "匯出 config.json？",
    'cfg_export_body':
        "此檔案會以純文字儲存此帳戶的私人金鑰與存取權杖（格式與上游 usque 相同），並附帶端點位址。任何取得它的人都可使用此帳戶，請妥善保管。",
    'cfg_export_body_zero_trust':
        "此檔案會以純文字儲存此裝置由組織發出的憑證（格式與上游 usque 相同），並附帶端點位址。任何取得它的人都可使用此裝置。在此刪除帳戶並不會撤銷該裝置，請聯絡管理員在 Zero Trust 後台移除裝置。",
    'cfg_export_action': "匯出",
    'cfg_err_invalid':
        "這不是可用的 usque config.json。檔案必須包含帳戶金鑰、端點公開金鑰、ID、存取權杖及兩個位址。",
    'cfg_err_too_large': "檔案過大，不是有效的 config.json（上限為 32 KiB）。",
    'cfg_err_team_required': "請輸入此檔案所屬的組織團隊名稱。",
    'cfg_err_zero_trust_endpoint':
        "組織帳戶的 config.json 必須同時包含 endpoint_v4 與 endpoint_v6。",
    'cfg_err_rejected': "Cloudflare 拒絕了此檔案中的憑證，該裝置可能已被移除。",
    'cfg_err_exists': "此帳戶已有可用的 WARP 登入資料，因此未匯入該檔案。請改為新增帳戶。",
    'cfg_err_unavailable': "目前版本無法匯入 config.json。",
    'cfg_err_picker': "檔案選擇器無法使用，或已經開啟。",
    'cfg_err_read_failed': "無法讀取該檔案。",
    'cfg_err_file_required': "請先選擇 config.json。",
    'cfg_err_provider_mismatch': "檔案的帳戶類型與此帳戶不一致。WARP 帳戶與組織帳戶無法互相取代。",
    'cfg_scene_library_full': "情境庫已滿，檔案中的端點位址不會儲存為情境，帳戶仍會照常匯入。",
    'cfg_scene_saved': "檔案中的端點位址已儲存為情境「{scene}」。",
    'identity_provider_change_unsupported': "帳戶類型無法變更。WARP 帳戶與組織帳戶無法互相取代。",
  },
  'ja': {
    'cfg_import_title': "config.json をインポート",
    'cfg_import_subtitle': "usque または別の ZERO アプリで作成したアカウントファイルを使用します。",
    'cfg_relogin_title': "もう一度サインイン",
    'cfg_choose_file': "config.json を選択…",
    'cfg_change_file': "別のファイルを選択…",
    'cfg_file_selected': "選択したファイル：",
    'cfg_file_none': "ファイルが選択されていません。",
    'cfg_zero_trust_switch': "組織（Zero Trust）アカウントである",
    'cfg_zero_trust_switch_hint':
        "上流の usque が作成したファイルには、組織のアカウントかどうかが記録されません。このアプリが書き出したファイルには記録されます。",
    'cfg_note_consumer':
        "ファイル内のカスタムエンドポイントアドレスは、このアカウントに紐付いた新しいシーンとして保存されます。各アカウントのエンドポイント設定は変わりません。信頼できる提供元のファイルだけをインポートしてください。",
    'cfg_note_zero_trust':
        "ファイル内のエンドポイントアドレスは、Cloudflare のものか確認せずに、この組織アカウントにだけ適用されます。信頼できる提供元のファイルだけをインポートしてください。",
    'cfg_export_title': "config.json をエクスポートしますか？",
    'cfg_export_body':
        "このファイルには、アカウントの秘密鍵とアクセストークンが平文で（上流の usque が読める形式で）、エンドポイントアドレスとともに保存されます。ファイルを入手した人は誰でもこのアカウントを使えるため、厳重に保管してください。",
    'cfg_export_body_zero_trust':
        "このファイルには、組織が発行したこの端末の認証情報が平文で（上流の usque が読める形式で）、エンドポイントアドレスとともに保存されます。ファイルを入手した人は誰でもこの端末を使えます。ここでアカウントを削除しても端末は無効になりません。管理者に Zero Trust ダッシュボードで端末を削除してもらってください。",
    'cfg_export_action': "エクスポート",
    'cfg_err_invalid':
        "使用できる usque の config.json ではありません。アカウントキー、エンドポイントの公開鍵、ID、アクセストークン、2 つのアドレスが必要です。",
    'cfg_err_too_large': "ファイルが大きすぎて config.json として扱えません（上限は 32 KiB）。",
    'cfg_err_team_required': "このファイルの組織のチーム名を入力してください。",
    'cfg_err_zero_trust_endpoint':
        "組織アカウントの config.json には endpoint_v4 と endpoint_v6 の両方が必要です。",
    'cfg_err_rejected': "このファイルの認証情報は Cloudflare に拒否されました。端末が削除された可能性があります。",
    'cfg_err_exists':
        "このアカウントにはすでに有効な WARP ログイン情報があるため、ファイルをインポートしませんでした。代わりに新しいアカウントを追加してください。",
    'cfg_err_unavailable': "このバージョンでは config.json をインポートできません。",
    'cfg_err_picker': "ファイルピッカーを使用できないか、すでに開いています。",
    'cfg_err_read_failed': "ファイルを読み取れませんでした。",
    'cfg_err_file_required': "先に config.json を選択してください。",
    'cfg_err_provider_mismatch':
        "ファイルのアカウント種別がこのアカウントと一致しません。WARP アカウントと組織アカウントは互いに置き換えられません。",
    'cfg_scene_library_full':
        "シーンライブラリがいっぱいのため、ファイルのエンドポイントアドレスはシーンとして保存されません。アカウントは通常どおりインポートされます。",
    'cfg_scene_saved': "ファイルのエンドポイントアドレスをシーン「{scene}」として保存しました。",
    'identity_provider_change_unsupported':
        "アカウントの種別は変更できません。WARP アカウントと組織アカウントは互いに置き換えられません。",
  },
  'ko': {
    'cfg_import_title': "config.json 가져오기",
    'cfg_import_subtitle': "usque 또는 다른 ZERO 앱에서 만든 계정 파일을 사용합니다.",
    'cfg_relogin_title': "다시 로그인",
    'cfg_choose_file': "config.json 선택…",
    'cfg_change_file': "다른 파일 선택…",
    'cfg_file_selected': "선택한 파일:",
    'cfg_file_none': "선택한 파일이 없습니다.",
    'cfg_zero_trust_switch': "조직(Zero Trust) 계정입니다",
    'cfg_zero_trust_switch_hint':
        "업스트림 usque가 만든 파일에는 조직 계정인지 여부가 기록되지 않습니다. 이 앱에서 내보낸 파일에는 기록됩니다.",
    'cfg_note_consumer':
        "파일의 사용자 지정 엔드포인트 주소는 이 계정에 연결된 새 시나리오로 저장됩니다. 계정의 엔드포인트 설정은 바뀌지 않습니다. 신뢰할 수 있는 출처의 파일만 가져오세요.",
    'cfg_note_zero_trust':
        "파일의 엔드포인트 주소는 Cloudflare 소유인지 확인하지 않고 이 조직 계정에만 적용됩니다. 신뢰할 수 있는 출처의 파일만 가져오세요.",
    'cfg_export_title': "config.json을 내보낼까요?",
    'cfg_export_body':
        "이 파일에는 계정의 개인 키와 액세스 토큰이 일반 텍스트로(업스트림 usque가 읽는 형식) 엔드포인트 주소와 함께 저장됩니다. 파일을 가진 사람은 누구나 이 계정을 사용할 수 있으므로 안전하게 보관하세요.",
    'cfg_export_body_zero_trust':
        "이 파일에는 조직이 발급한 이 기기의 자격 증명이 일반 텍스트로(업스트림 usque가 읽는 형식) 엔드포인트 주소와 함께 저장됩니다. 파일을 가진 사람은 누구나 이 기기를 사용할 수 있습니다. 여기서 계정을 삭제해도 기기는 해지되지 않으므로, 관리자에게 Zero Trust 대시보드에서 기기를 제거해 달라고 요청하세요.",
    'cfg_export_action': "내보내기",
    'cfg_err_invalid':
        "사용할 수 있는 usque config.json이 아닙니다. 계정 키, 엔드포인트 공개 키, ID, 액세스 토큰, 두 주소가 필요합니다.",
    'cfg_err_too_large': "파일이 너무 커서 config.json으로 쓸 수 없습니다(최대 32 KiB).",
    'cfg_err_team_required': "이 파일의 조직 팀 이름을 입력하세요.",
    'cfg_err_zero_trust_endpoint':
        "조직 계정의 config.json에는 endpoint_v4와 endpoint_v6가 모두 있어야 합니다.",
    'cfg_err_rejected': "Cloudflare가 이 파일의 자격 증명을 거부했습니다. 기기가 제거되었을 수 있습니다.",
    'cfg_err_exists':
        "이 계정에는 이미 사용 가능한 WARP 로그인 정보가 있어 파일을 가져오지 않았습니다. 대신 새 계정을 추가하세요.",
    'cfg_err_unavailable': "이 버전에서는 config.json을 가져올 수 없습니다.",
    'cfg_err_picker': "파일 선택기를 사용할 수 없거나 이미 열려 있습니다.",
    'cfg_err_read_failed': "파일을 읽을 수 없습니다.",
    'cfg_err_file_required': "먼저 config.json을 선택하세요.",
    'cfg_err_provider_mismatch':
        "파일의 계정 유형이 이 계정과 일치하지 않습니다. WARP 계정과 조직 계정은 서로 바꿀 수 없습니다.",
    'cfg_scene_library_full':
        "시나리오 라이브러리가 가득 차서 파일의 엔드포인트 주소는 시나리오로 저장되지 않습니다. 계정은 그대로 가져옵니다.",
    'cfg_scene_saved': "파일의 엔드포인트 주소를 시나리오 “{scene}”(으)로 저장했습니다.",
    'identity_provider_change_unsupported':
        "계정 유형은 변경할 수 없습니다. WARP 계정과 조직 계정은 서로 바꿀 수 없습니다.",
  },
};
