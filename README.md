# phoneTyping

讓 Android 手機透過 **USB 有線直連**或**區域網加密 Wi-Fi（WSS）**，將手機端輸入法（注音、倉頡、手寫、語音輸入、剪貼簿）穩定注入 Windows 電腦前景視窗，並整合**獨立 Windows 桌面軟體介面**與**雙通道加密照片／影片／檔案傳輸**的工具。

---

## 專案特色

- **獨立 Windows 桌面軟體（v3.0.0，告別瀏覽器）**：
  - PC 端以 **Wails v2 + Microsoft Edge WebView2** 打包為單一 `phoneTyping.exe`，徹底取代舊版外部瀏覽器控制台（不再開啟 `127.0.0.1:17892` HTTP 埠），採無邊框一體化現代桌面外框（貫通左側欄＋單層整合標題列與 Windows 11 視窗控制鈕），提供三頁側邊欄（總覽與配對、媒體與傳檔、設定與更新）。
  - 預設啟動即前景顯示於工作列並支援**單實例喚醒**（重複開啟 `.exe` 直接喚回既有視窗，不搶埠衝突）；最小化鍵（`─`）縮小至工作列，關閉視窗鍵（`×`）自動縮小至 Windows 系統匣常駐，並提供**原生資料夾挑選對話框**、**原生多選檔案視窗**與**大檔零拷貝拖放**（直接取得實體路徑，傳送大影片不經瀏覽器複製）。
- **USB / Wi-Fi 雙通道加密媒體與檔案傳輸（v3.0.0）**：
  - 與打字通道共用既有 TCP `17890` TLS 連線與 `adb reverse` 隧道，**免開新防火牆埠、免重新配對**，並將控制平面與資料平面（`/api/v1/transfer/*`）分離，邊傳 4K 影片邊打字依然流暢不卡頓。
  - 採用 **2 MB 分塊串流斷點續傳** 與 **強制 SHA-256 完整性校驗**，完整保留照片／影片原始畫質。
  - **手機 → 電腦（預設開啟）**：支援 App 內挑選照片／影片／檔案，以及在 Android 相簿與檔案管理員直接點「**分享 → phoneTyping**」；所選項目會先進入「**待傳送清單**」供預覽數量、總容量、增刪調整，支援長按清單項目向上懸浮預覽（照片高清縮圖、影片封面與時長、檔案完整名稱），鬆開即收起，確認後按下「**送出**」才開始原畫質傳輸（未連線時清單會安全保留）。
  - **電腦 → 手機（雙端預設關閉）**：須於 PC 端與 Android 端設定同時手動開啟後才啟用，支援確認後下載或自動接收，並透過 Android 原生 MediaStore 存入相簿／影片／下載。
- **自訂電腦接收路徑跨版本永久保留（v3.0.0）**：
  - PC 端預設儲存於 `Downloads\phoneTyping`（同層存放，可隨時透過原生資料夾視窗修改），變更後以原子寫入（`.tmp → Rename`）持久化儲存於 `%APPDATA%\phoneTyping\config.json`，跨版本升級、重啟或外接磁碟暫時離線皆**絕不重設回預設路徑**，並即時同步顯示於手機設定頁。
- **雙通道高穩定連線**：同時支援 **USB 有線直連（`adb reverse`）** 與 **區域網 Wi-Fi（WSS）**，斷線自動重連並可切換偏好通道。
- **浮動 IP 相容加密傳輸**：PC 端持久化自簽 ECDSA P-256 憑證，手機端停用系統預設信任根並以 **SHA-256 指紋釘選（Certificate Pinning）** 驗證，搭配區域網 UDP `17891` 自動探索，路由器重配 DHCP IP 亦無需重掃配對。
- **雙端背景常駐偵測**：
  - PC 端常駐 Windows 系統匣，背景自動偵測 USB 裝置插拔並建立 `adb reverse` 埠轉發，同時監聽區域網探索封包。
  - Android 端透過前景服務（Foreground Service）常駐低干擾通知，維持背景偵測、傳檔進度提示與一鍵返回介面。
- **彈性且極簡的輸入體驗**：
  - 預設採「**草稿確認送出模式**」（適合中文組字與語音辨識校對），亦可切換為「**即時同步模式**」（內建零寬空白哨兵機制，空輸入框按下軟鍵盤清除鍵亦可穩定送出電腦端 Backspace）。
  - 首頁維持極簡聚焦輸入且**不留存發送歷史紀錄**以保護隱私；設定頁提供「**顯示控制鍵與快捷鍵**」開關（預設關閉，開啟後提供 Enter／Backspace／常用快捷鍵與可展開的 Tab／Esc／方向鍵）。
  - 完整支援中文、換行與超 BMP Emoji（UTF-16 代理對），並附安全剪貼簿備援模式。
- **暖米淺色與深色雙主題**：電腦端獨立桌面軟體與手機端 App 皆預設採用「**暖米紙韻（Warm Linen）淺色**」主題，並支援一鍵即時切換「**深邃極光（Midnight Precision）深色**」主題。
- **雙端自動檢查更新與 App 內 SHA-256 驗證安裝**：
  - PC 端啟動後背景檢查 GitHub Releases，於桌面視窗與系統匣選單即時提示新版本並導向官方 Release 頁（不自我覆寫執行檔，避免防毒誤報）。
  - Android 端支援冷啟動靜默檢查（6 小時節流）與設定頁手動檢查，自動依裝置 ABI 挑選對應 APK、於 App 內顯示下載進度並強制通過 GitHub HTTPS 白名單與 `SHA256SUMS.txt` 完整性校驗後，透過 `FileProvider` 呼叫系統安裝器原地更新。
- **GitHub Actions 自動發佈管線**：推送 `v*` Tag（如 `v3.0.0`）即於雲端平行執行雙端測試、建置 Windows 獨立桌面執行檔與 Android 正式簽章分包 APK，自動產生 `SHA256SUMS.txt` 並建立 GitHub Release。
- **本機安全隔離**：首包強制 Token 認證、撤銷裝置自動輪換 Token、支援「僅 USB 有線模式」（僅綁定 `127.0.0.1` 並關閉 UDP 探索）；移除本機 HTTP 控制台後徹底消除瀏覽器跨站與 DNS Rebinding 攻擊面。

---

## PC 端啟動與使用方式（Windows）

### 1. 直接啟動獨立桌面軟體

執行已建置完成的獨立桌面應用程式（一鍵打包後亦可直接由 `dist\phoneTyping.exe` 啟動）：

```powershell
.\pc-agent\bin\phoneTyping.exe
```

啟動後會於前景置中開啟 **phoneTyping 無邊框獨立桌面視窗**（顯示於工作列）並同步常駐於 Windows 右下角系統匣；若程式已在背景或系統匣執行，再次啟動 `phoneTyping.exe` 會直接喚醒既有視窗至前景。視窗右上角最小化鍵（`─`）會縮小至工作列，關閉鍵（`×`）則會自動隱藏至系統匣，背景持續提供打字注入與檔案傳輸服務。持久化憑證、信任裝置與自訂接收路徑設定會儲存於 `%APPDATA%\phoneTyping`。

常用選用參數（供 CLI 或除錯使用）：

| 參數 | 說明 |
| --- | --- |
| `-hidden` | 啟動時直接隱藏縮小至 Windows 系統匣 |
| `-usb-only` | 啟動時強制進入僅 USB 有線模式（僅監聽 `127.0.0.1`） |
| `-headless` | 無桌面視窗與系統匣模式（CLI／測試用） |
| `-wss-port <port>` | 覆寫 WSS 與 HTTPS 傳檔服務埠（預設 `17890`） |
| `-discovery-port <port>` | 覆寫 UDP 探索埠（預設 `17891`） |
| `-data-dir <path>` | 覆寫設定與憑證儲存目錄 |

### 2. 系統匣選單功能

於右下角系統匣圖示點右鍵（或左鍵連點直接喚醒主視窗），提供以下操作：

- **開啟 phoneTyping 主視窗**：立即顯示並前置獨立桌面視窗（檢視連線狀態、掃描配對 QR Code、管理媒體與傳檔佇列、調整設定與檢查更新）。
- **開啟媒體接收資料夾**：直接以 Windows 檔案總管開啟目前的 PC 接收目錄。
- **僅 USB 有線模式（關閉區域網）**：切換是否關閉區域網監聽與 UDP 探索，僅允許本機 loopback 與 USB `adb reverse`。
- **立即重新偵測 USB（ADB）**：手動觸發重新掃描已連線的 Android 裝置並建立埠轉發。
- **開機自動啟動**：切換 Windows 登入自動啟動。
- **檢查軟體更新／發現新版本 `vX.Y.Z`（前往更新）**：手動觸發更新檢查；若背景已偵測到新版則直接開啟官方 GitHub Releases 頁面供下載。
- **結束 phoneTyping**：安全停止伺服器、清理傳輸暫存句柄與系統匣圖示並退出。

### 3. 設定區域網防火牆（Wi-Fi 連線必備）

若需透過區域網 Wi-Fi 進行打字或傳檔，請以**系統管理員身分**開啟 PowerShell 並執行以下腳本（可重複執行，僅開放「私人網路」設定檔之 TCP `17890` 與 UDP `17891`；v3.0.0 媒體與檔案傳輸共用 TCP `17890`，無需新增任何連接埠）：

```powershell
.\scripts\setup-firewall.ps1
```

> 若只使用 USB 有線模式，則無需開放防火牆規則。

---

## 手機端建置與配對方式（Android）

### 1. 環境前置檢查（首次建置）

建置 Android APK 前，請確認已安裝 Android SDK（預設位於 `%LOCALAPPDATA%\Android\Sdk`）的 `cmdline-tools` 並完成授權同意：

1. 於 Android Studio 的 **SDK Manager → SDK Tools** 勾選安裝 **Android SDK Command-line Tools (latest)**。
2. 於終端機同意授權並確認環境狀態：

```powershell
flutter doctor --android-licenses
flutter doctor
```

### 2. 建置或直接安裝至手機

建議使用 `--split-per-abi` 搭配 R8 壓縮產出瘦身安裝檔（已啟用混淆與資源裁剪）：

```powershell
cd android-app
flutter build apk --release --split-per-abi
```

產出的安裝檔位於 `android-app\build\app\outputs\flutter-apk\`，**現代 Android 手機建議安裝 `app-arm64-v8a-release.apk`**（較舊 32 位元裝置則選 `app-armeabi-v7a-release.apk`）。

> 專案 `android-app\android\gradle.properties` 已設定 `org.gradle.daemon=false` 與 `-Xmx3G`，編譯完成後會立即釋放背景 JVM 行程，不再常駐佔用大量記憶體。

若手機已以 USB 連接電腦並開啟偵錯，也可直接部署或透過一鍵腳本自動安裝：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -AndroidOnly -InstallAndroid
```

### 3. 開啟 USB 偵錯、掃碼配對與開始傳檔

1. **開啟 USB 偵錯（使用 USB 通道時）**：於手機「設定 → 關於手機」連點「版本號碼」開啟開發人員選項，進入「開發人員選項」開啟 **USB 偵錯**，接上電腦後於手機跳出的「允許 USB 偵錯」視窗點選永遠允許。
2. **掃描配對 QR Code**：
   - 啟動 PC 端 **phoneTyping** 獨立桌面視窗，切換至「**總覽與配對**」分頁。
   - 開啟手機端 **phoneTyping** App，點選掃描配對 QR Code，對準電腦視窗上的 QR Code 完成信任配對（亦可切換至手動輸入分頁填寫連線資訊）。
   - 配對完成後即可於「**輸入**」分頁開始打字，或切換至「**傳檔**」分頁（或從 Android 相簿直接「分享 → phoneTyping」）挑選照片、影片與檔案加入「**待傳送清單**」（支援長按清單項目向上懸浮預覽照片高清縮圖、影片封面與時長、檔案完整名稱，鬆開即收起），確認項目無誤後點選「**送出**」即原畫質傳至電腦。
   - 若需啟用「**電腦 → 手機**」雙向傳檔，請分別於 PC 端「設定與更新」與手機端「設定 → 媒體與檔案傳輸」開啟對應開關。詳見 [docs/v3.0.0.md](docs/v3.0.0.md)。

> **升級注意事項**：自 `v2.0.0` 起本機與 CI 皆採用同一把正式 Release Keystore，已安裝 `v2.0.0` 的手機可直接在 App 內覆蓋升級至 `v3.0.0` 並保留配對設定；若仍使用舊版 `v1.0.0`（debug 簽章），首次升級需先手動解除安裝舊版一次。PC 端直接替換新版 `phoneTyping.exe` 即可，既有設定與自訂接收路徑將完整保留。

---

## 開發指令

### 一鍵瘦身建置（PC + Android）

於專案根目錄執行建置腳本，可一次產出 Wails v2 獨立桌面版 `phoneTyping.exe`（注入版號並去除符號表與偵錯資訊）與 `--split-per-abi` 瘦身 Android APK，並自動將成品與 `SHA256SUMS.txt` 集中輸出至 `dist\`（`dist\phoneTyping.exe`、`dist\phoneTyping-android-arm64.apk`、`dist\phoneTyping-android-armeabi-v7a.apk`、`dist\SHA256SUMS.txt`）：

```powershell
# 同時打包 PC 端與 Android 端（預設自動讀取 pubspec.yaml 版號）
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1

# 指定發佈版本號 / 僅打包 PC 端 / 僅打包 Android 端
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -Version 3.0.0
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -PCOnly
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -AndroidOnly

# 打包 Android 並透過 USB 自動安裝到已連線手機
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -AndroidOnly -InstallAndroid

# 打包前先執行 Go vet/test 與 Flutter analyze/test
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -RunTests
```

### PC 端（Go + Wails v2，`pc-agent\` 目錄）

```powershell
cd pc-agent
go test -count=1 -v ./...
go vet ./...
go build -tags 'desktop,production' -trimpath -ldflags "-H windowsgui -s -w -X phonetyping/pc-agent/internal/version.Version=3.0.0" -o bin\phoneTyping.exe .\cmd\agent
```

### Android 端（Flutter，`android-app\` 目錄）

```powershell
cd android-app
flutter analyze
flutter test
flutter build apk --release --split-per-abi
```

### ADB 常用檢查

```powershell
adb devices
adb reverse tcp:17890 tcp:17890
adb reverse --list
```

---

## 版本紀錄與文件

- [CHANGELOG.md](CHANGELOG.md)：完整版本更新日誌與後續規劃。
- [docs/v3.0.0.md](docs/v3.0.0.md)：`v3.0.0` Windows 獨立桌面軟體（Wails v2）、USB／Wi-Fi 雙向媒體與檔案傳輸、安全模型與完整使用指南。
- [docs/v2.0.0.md](docs/v2.0.0.md)：`v2.0.0` 雙端自動檢查更新、Android App 內 SHA-256 驗證安裝、GitHub Actions 自動發佈與正式簽章升級指南。
- [docs/v1.0.0.md](docs/v1.0.0.md)：`v1.0.0` 第一版完整架構、功能、安全設計與實測數據快照文件。

---

## 常見排錯

### 1. Windows 系統管理員視窗無法輸入（UIPI 權限限制）
- **原因**：Windows 安全機制（UIPI）禁止一般權限程式透過 `SendInput` 對「以系統管理員身分執行」的目標視窗（如系統管理員終端機、工作管理員、部分安裝程式）送出按鍵。
- **現象**：PC 桌面視窗與手機首頁皆會顯示 `inject_failed`／UIPI 權限提示橫幅。
- **解法**：切換回一般權限視窗輸入；若確有需求對管理員視窗輸入，請改以系統管理員身分執行 `phoneTyping.exe`（僅於受信任環境下使用）。

### 2. Android 切到背景數分鐘後斷線（電池最佳化）
- **原因**：部分手機廠商 ROM（小米、三星、OPPO、vivo、華為等）預設會激進休眠背景服務。
- **解法**：
  1. 允許 phoneTyping 的通知權限，確保前景服務常駐通知正常顯示。
  2. 至手機「設定 → 應用程式 → phoneTyping → 電池」，調整為**不受限制**（關閉電池最佳化／背景限制）。

### 3. 插上 USB 線但偵測不到手機（純充電線或未授權）
- **原因**：使用僅支援充電、無資料傳輸線路的 USB 線，或尚未於手機端確認 USB 偵錯授權。
- **解法**：
  1. 更換確認支援資料傳輸的 USB 線，並重新插拔。
  2. 執行 `adb devices` 確認裝置狀態為 `device`（若顯示 `unauthorized`，請解鎖手機螢幕允許 USB 偵錯；若清單為空，請檢查 USB 驅動與傳輸線）。
  3. 透過系統匣選單點選「立即重新偵測 USB（ADB）」。

### 4. 同一個 Wi-Fi 下找不到電腦或連線逾時（AP Isolation／網路設定檔）
- **原因**：公共／訪客 Wi-Fi 或路由器開啟了 **AP Isolation（用戶端隔離）**，阻擋區域網裝置互通；或 Windows 將目前 Wi-Fi 歸類為「公用網路」，防火牆未放行規則。
- **解法**：
  1. 確認電腦與手機連接相同區域網，且路由器未啟用 AP Isolation。
  2. 於 Windows「設定 → 網路和網際網路」將該 Wi-Fi 網路設定檔切換為**私人網路**，並確認已以系統管理員執行 `scripts\setup-firewall.ps1`。
  3. 若網路環境嚴格限制區域網互通，建議直接切換為 **USB 有線模式**。
