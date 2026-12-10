# 更新日誌（Changelog）

本專案遵循 [Keep a Changelog](https://keepachangelog.com/zh-TW/1.1.0/) 格式，並採用 [語意化版本 2.0.0（Semantic Versioning）](https://semver.org/lang/zh-TW/) 規範管理版本號。

---

## [Unreleased]

### 規劃中（Planned）
- 多電腦快速切換與目標裝置管理。
- 進階自訂快捷鍵列與手勢操作擴充。
- 跨平台桌面端與更豐富的雙向狀態同步能力。

---

## [3.0.2] - 2026-12-10

為 Android「待傳送清單」新增**長按向上懸浮預覽**（高清照片縮圖、影片封面＋時長膠囊、一般檔案完整名稱），鬆開即收起；同步完成 8 項獨立程式碼審查修補、1 項併發邊界修復與 2 項核心邏輯變異驗證。

### 新增功能與體驗改進（Added & Changed）
- **Android 待傳送清單長按向上懸浮預覽（原畫質不變、零阻塞上傳）**：
  - 原生橋接 `com.phonetyping.phone_typing/media` 新增 `loadMediaPreview(uri, kind, maxSizePx)` 方法，配置獨立 `previewExecutor`（與背景上傳分塊讀取 `ioExecutor` 隔離，不互相排隊阻塞），嚴格檢核 `content://` scheme 與 `maxSizePx` 區間 `[64, 1024]`（預設 `720`）；照片於 API 29+ 優先以 `ContentResolver.loadThumbnail` 載入並自動轉換 `Bitmap.Config.HARDWARE` 為軟體 `ARGB_8888`，失敗時降級至 `BitmapFactory` `inSampleSize` 降採樣＋`ExifInterface` 方向校正；影片透過 `MediaMetadataRetriever` 擷取正值 `durationMs` 與縮放關鍵影格（失敗時 API 29+ 降級 `loadThumbnail`）並隔離縮圖編碼異常以保留影片時長。
  - `TransferService` 新增 `MediaPreviewData`、非可空 24 筆 LRU 記憶體快取（`peekStagedItemPreview` 同步命中零閃爍）與併發 `Completer` 去重（`loadStagedItemPreview`）；非媒體檔案絕不呼叫原生，失敗／空結果絕不負快取以便重試，並於移除、清空、送出與 `dispose()` 時自動清理快取與結束未完請求。
  - `TransferPage` 於待傳送清單頂部加上精簡提示「長按項目向上預覽內容，鬆開即收起」，長按觸發震動回饋與 140 ms 向上彈出淡入浮層卡片：照片顯示高清縮圖與解析度、影片顯示封面＋中央播放標記＋右下角 `MM:SS`／`H:MM:SS` 時長膠囊、一般檔案顯示未截斷完整檔名與 MIME；浮層優先向上懸浮於手指上方並依空間於 `184–260 dp` 自適應縮放，整層包覆 `IgnorePointer` 並維護單一活躍擁有者，鬆開、取消、視窗尺寸變化或元件卸載一律執行 `entry.remove()`＋`entry.dispose()` 零洩漏。
- **版本號升級**：同步更新雙端與打包腳本預設版號至 `3.0.2`（Android `3.0.2+5`）。

### 測試與審查（Testing & Review）
- **雙端回歸驗證**：PC 端 `go vet ./...` 0 問題、12 個 Go 測試套件全數通過；Android 端 `flutter analyze` 0 issues、`flutter test` 擴增至 **79 / 79 全數通過**（涵蓋時長格式化、自適應與超矮視窗定位、LRU 淘汰與不負快取、併發去重與 `dispose()` 喚醒、照片／影片／檔案長按懸浮預覽與鬆開／取消收起）。
- **獨立程式碼審查與變異驗證**：完成 1 High（`H1`）、4 Medium（`M2`–`M5`）與 3 Low（`L6`–`L8`）共 8 項審查發現之全數修補，並同步修復由邊界測試捕獲之 `dispose()` 首筆請求者喚醒問題；於測試全綠後針對 2 項核心互動與定位判斷邏輯（`onLongPressEnd` 鬆開收起、`computeFloatingPreviewPlacement` 向上懸浮定位）執行變異驗證，**2 / 2 全數成功擊殺**並還原複測通過。

---

## [3.0.1] - 2026-12-10

優化 PC 獨立桌面視窗外框與前景啟動體驗，並為 Android 媒體／檔案傳輸新增「待傳送清單」與明確「送出」確認步驟；同步完成 10 項獨立程式碼審查修補與 3 項變異驗證。

### 優化與體驗改進（Changed & Fixed）
- **PC 端無邊框獨立桌面視窗重設計與啟動前景顯示修正**：
  - 啟用 Wails v2 `Frameless: true`（保留 Windows 11 原生圓角、陰影與邊緣縮放），預設視窗調整為 `1000 × 680`（最小 `840 × 560`），啟動背景色依深／淺色主題動態匹配避免閃屏。
  - 前端改採 214 px 貫通左側欄（含可拖曳／雙擊最大化品牌頂欄與停用原生圖片拖曳）＋單層 46 px 整合自訂標題列，內建 Windows 11 SVG 最小化（縮至工作列）／最大化（含 `resize` 100 ms 防抖同步圖示）／關閉（縮至系統匣）視窗控制鈕與深淺色主題切換鈕。
  - 啟用 Wails `SingleInstanceLock` 並將網路監聽、系統匣與背景監控延後至 `OnStartup` 確認取得單實例鎖後執行，重複啟動 `phoneTyping.exe` 將直接喚醒既有視窗至前景，不再搶埠閃退；喚醒時僅於最小化狀態呼叫 `WindowUnminimise`，避免誤還原已最大化視窗。
  - 強化 `TrayIcon` 生命週期同步：補上 `quitRequested` 初始化競態防護與 `trayDone`（上限 500 ms）同步等待 `NIM_DELETE`，並調整 `SIGINT`/`SIGTERM` 退出順序，消除退出時殘留幽靈系統匣圖示。
- **Android 端媒體／檔案待傳送清單與明確送出確認流程**：
  - `TransferService` 與 `TransferPage` 導入「**待傳送清單**」暫存階段（依 URI 去重並忽略空 URI），無論由「選照片／影片」、「選任意檔案」或冷／溫啟動 Android Share Sheet 進入，皆先集中於待傳送清單卡片顯示項目與總容量，支援逐筆移除、清空與「繼續新增」（底部選單可續選照片／影片或任意檔案）。
  - 需由使用者明確點擊「**送出（N）**」才開始上傳；未連線時自動停用按鈕並保留清單，已連線提交採單次通知原子入隊，確保導覽列徽章計數（含待傳送數）連貫不歸零閃爍。
  - 針對 360 dp 窄螢幕調整操作鈕比例與單行省略避免溢位、設定內層清單 `primary: false` 避免捲動衝突，並靜默忽略原生重複點擊選擇器回傳之 `PlatformException(code: 'PICKER_BUSY')`。

### 測試與審查（Testing & Review）
- **雙端回歸驗證**：Go `go vet ./...` 0 問題、12 個測試套件全數通過（含新增 `TestDesktopAppWindowLifecycleVisibility`）且 Wails `-tags 'desktop,production'` 建置通過；Flutter `flutter analyze` 0 issues、`flutter test` 擴增至 **76 / 76 全數通過**。
- **獨立程式碼審查與變異驗證**：完成 0 High / 5 Medium / 5 Low 共 10 項審查發現之全數修補，並於測試全綠後針對 3 項核心判斷邏輯（Go `ShouldShowOnReady`、Dart `pickMediaToStage` 暫存行為與 `commitStagedItems` 離線防線）執行變異驗證，**3 / 3 全數成功擊殺**並還原複測通過。

---

## [3.0.0] - 2026-12-10

全面升級 PC 端為 **Wails v2 獨立 Windows 桌面軟體**（告別外部瀏覽器控制台），並新增 **USB 與 Wi-Fi 雙通道加密媒體與檔案傳輸**（手機 → 電腦預設開啟、電腦 → 手機雙端預設關閉），同步完成 15 項獨立程式碼審查修補與 5 項核心邏輯變異驗證。

### 升級注意事項（Upgrade Notes）
- **自 v2.0.0 原地覆蓋升級**：Android 端沿用與 `v2.0.0` 相同的正式 Release Keystore，可直接於 App 內檢查更新並原地覆蓋安裝，完整保留配對紀錄與個人偏好；PC 端直接替換 `phoneTyping.exe` 即可，既有設定與自訂接收路徑將透過 `%APPDATA%\phoneTyping\config.json` 永久保留。
- **PC 端移除外部瀏覽器控制台**：`v3.0.0` 不再開啟 `http://127.0.0.1:17892`（移除 `-open-ui` 與 `-ui-port` 參數），改由獨立桌面視窗提供所有管理、配對、傳檔與設定功能，並新增 `-hidden` 啟動參數（直接縮小常駐於系統匣）。

### 新增功能（Added）
- **Windows 獨立桌面軟體（Wails v2 + Microsoft Edge WebView2）**：
  - 以純 Go（`CGO_ENABLED=0`）搭配 `-tags 'desktop,production'` 編譯為單一 `phoneTyping.exe`，內嵌暖米淺色（Warm Linen）／深邃極光（Midnight Precision）雙主題三頁側邊欄介面（「總覽與配對」、「媒體與傳檔」、「設定與更新」）。
  - 視窗關閉鈕（`×`）自動隱藏至 Windows 系統匣常駐；系統匣選單升級為「開啟 phoneTyping 主視窗」與新增「開啟媒體接收資料夾」。
  - 整合桌面原生能力：原生資料夾挑選對話框（變更媒體接收目錄）、原生多選檔案對話框、以及 **大檔零拷貝原生拖放（`OnFileDrop`）** 直接取得實體路徑傳送至手機。
  - 新增 `pc-agent/internal/config` 模組，以 `.tmp → Rename` 原子寫入持久化 `%APPDATA%\phoneTyping\config.json` 並維護 `media_receive_dir_customized` 旗標，確保自訂接收目錄於跨版本更新、重啟或外接磁碟暫時離線時絕不重設，且即時同步顯示於手機設定頁。
- **USB / Wi-Fi 雙通道雙向媒體與檔案傳輸（`protocol/schema.json` v2）**：
  - 共用既有 TCP `17890` TLS 伺服器（ECDSA P-256 + SHA-256 指紋釘選）與 USB `adb reverse` 隧道，免開新防火牆埠；採控制平面（WSS `transfer_policy_sync`／`transfer_offer`／`transfer_decision`／`transfer_status`）與資料平面（HTTPS `/api/v1/transfer/*`）分離架構，傳輸大影片零阻塞毫秒級打字。
  - 實作 **2 MB 分塊串流斷點續傳**、**強制 SHA-256 完整性校驗**、單檔預設 4 GB 上限、磁碟 500 MB 保留緩衝與 24 小時孤立 `.part` 清理。
  - **手機 → 電腦（預設開啟）**：Android `MainActivity.kt` 新增原生媒體橋接（`com.phonetyping.phone_typing/media`），支援系統 Photo Picker 多選照片影片、SAF 多選任意檔案、O(1) `FileChannel` 分段串流讀取，並於 `AndroidManifest.xml` 註冊 `ACTION_SEND`／`ACTION_SEND_MULTIPLE` 支援相簿一鍵「分享 → phoneTyping」原畫質送至電腦（預設同層存放於 `Downloads\phoneTyping`）。
  - **電腦 → 手機（雙端預設關閉）**：PC 端（`allow_pc_to_phone`）與 Android 端（`allowReceiveFromPc`）雙端預設皆為關閉；未開啟時手機「傳檔」頁自動隱藏傳入介面並拒收 Offer。雙端皆開啟後支援「收到時先跳確認再下載（預設）」或「自動接收」，並透過 Android 原生 MediaStore API 寫入 `Pictures/phoneTyping`、`Movies/phoneTyping`、`Downloads/phoneTyping`。
- **打包腳本與 CI/CD 升級**：
  - 更新 `scripts/build-release.ps1` 與 `.github/workflows/release.yml`，以 `-tags 'desktop,production'` 建置單一 Wails v2 `phoneTyping.exe` 並同步更新預設目標版號至 `3.0.0`。

### 安全性強化與審查修復（Security & Review Fixes）
完成涵蓋 5 項高風險（`H-1`–`H-5`）、6 項中風險（`M-1`–`M-6`）與 4 項低風險（`L-1`–`L-4`）共 **15 項獨立程式碼審查修補**：
- **斷點續傳鍵值對齊（`H-1`）**：Go 端同時以 `transferID` 與 `(clientID, resume_id)`（`uploadByResume`）索引上傳工作；Dart 端優先送出 `transferId`、否則送出穩定的 `resumeId`，確保斷線續傳準確恢復偏移。
- **檔案句柄洩漏與過期工作清理（`H-2`）**：實作 `PruneExpiredSessions()`、5 分鐘背景定時清理、程式關閉時 `Manager.Close()` 全量釋放、單裝置並行上限（8 筆）、已承諾寫入磁碟配額計算與完整失敗事件通知。
- **關閉雙向開關即時中止串流（`H-3`）**：新增 `policyGuardReadSeeker` 於每次 `Read` 檢查下載狀態與策略，PC 端關閉 `pc_to_phone` 時即時撤銷並廣播取消下載；Android 端落實雙閘道檢查（`isBidirectionalEnabled`）並於策略同步關閉時立即清除待確認 Offer（`_revokeIncomingTransfers`）。
- **檔案落地 TOCTOU、符號連結與多點保留字防護（`H-4`）**：保留裝置名檢核擴充至首個 `.` 前段落（阻擋 `CON.tar.gz` 類名稱），以 `os.Lstat` + `EvalSymlinks` 阻擋符號連結，並於鎖內以 `O_CREATE|O_EXCL` 原子預留與改名前二次核對。
- **遠端狀態擁有權與 Range 續傳保留（`H-5`）**：`HandleRemoteDecision`／`HandleRemoteStatus` 嚴格驗證 `clientID` 擁有權、方向、合法狀態列舉與 `BytesDone` 邊界，且於 `StateFailed` 保留下載白名單項目以支援後續 `HTTP Range` 續傳。
- **Android MediaStore MIME 相容與串流強韌性（`M-1`–`M-6`）**：補強 `.heic`/`.mkv` 等格式 MIME 映射與 `Downloads/phoneTyping` 自動降級；修正取消排隊項目誤關執行中 HTTP 連線之問題；PC 桌面進度推播節流（200 ms）與 QR Data URL 快取；`OnFileDrop` 雜湊運算移出 UI 執行緒與目錄驗證；修補空白自訂路徑解析、`206 Content-Range` 校驗、超長 `.part` 重置與 O(1) `FileChannel` 定位。
- **資料平面與體驗細節強化（`L-1`–`L-4`）**：資料平面 HTTPS 請求強制 `followRedirects = false`、`WriteChunk` 鎖後重驗 Ticket 與選填 `X-Client-ID` 核對；PC 桌面端繁體中文錯誤訊息轉換；修正系統匣 `OnExit` 執行順序與早期退出保護；更新所有預設版號字串至 `3.0.0`。

### 測試與品質（Testing & Quality）
- **Go 靜態檢查與單元測試**：`go vet ./...` 0 問題，`go test -count=1 ./...` 全部 **12 / 12 套件通過**（涵蓋 `internal/config`、`internal/desktop`、`internal/transfer` 等新增模組）。
- **Flutter 與 Kotlin 驗證**：`flutter analyze` 0 問題，`flutter test` 全部 **70 / 70 通過**（既有 60 項零退化 + 新增 10 項傳檔與策略測試）；Kotlin `:app:compileDebugKotlin` 編譯通過。
- **變異驗證**：針對 5 項核心安全與持久化判斷邏輯（Go：`config.Load` 自訂路徑保護、`ResolveDownload` 雙向開關守衛、`CompleteUpload` SHA-256 比對阻擋；Dart：`_handleIncomingOffer` 雙向開關守衛、`_processInboundDownload` SHA-256 不符拒收）執行變異驗證，**5 / 5 全部成功擊殺**並還原複測全綠。

---

## [2.0.0] - 2026-12-09

新增雙端自動檢查更新、Android App 內 SHA-256 完整性驗證安裝與 GitHub Actions 雲端自動發佈管線，並正式導入 Android Release Keystore 簽章與多層安全強化。

### 升級注意事項（Upgrade Notes）
- **一次性簽章遷移（v1.0.0 → v2.0.0）**：`v1.0.0` 採用本機 debug 金鑰簽署；`v2.0.0` 起改採正式 Release Keystore 簽署。由於 Android 禁止以不同簽章覆蓋相同 `applicationId`，已安裝 `v1.0.0` 的手機首次升級至 `v2.0.0` 時需先手動解除安裝舊版一次，再安裝 `v2.0.0` 並重新掃碼配對。自 `v2.0.0` 起本機與 GitHub Actions 共用同一把正式金鑰，未來升級皆可直接於 App 內原地覆蓋安裝並保留配對設定。

### 新增功能（Added）
- **PC 端更新檢查與動態介面（Go）**：
  - 新增 `pc-agent/internal/version` 模組，支援建置期透過 `-ldflags "-X phonetyping/pc-agent/internal/version.Version=..."` 注入語意化版本號，並同步由 WSS `auth_ok` 回傳正確伺服器版本。
  - 新增 `pc-agent/internal/updater` 模組，提供確定性 SemVer 解析與比較、併發請求合併（coalescing）、啟動延遲 3 秒背景非同步檢查（逾時 8 秒不阻塞主流程）。
  - 本機控制台（`http://127.0.0.1:17892`）新增 `GET /api/update` 與 `POST /api/update/check` 端點，並於雙主題網頁介面加入目前版本顯示、「軟體版本與更新」卡片、新版本提示橫幅與純文字更新日誌。
  - Windows 系統匣右鍵選單新增動態更新項目（平時顯示 `檢查更新（v2.0.0）`，偵測到新版時顯示 `發現新版本 vX.Y.Z（前往更新）`），點擊後驗證官方 Release 網址並開啟瀏覽器下載（採不自我覆寫執行檔設計以降低防毒誤報風險）。
- **Android 端 App 內檢查、驗證與安裝（Flutter + Kotlin，零新增第三方套件）**：
  - 於 `MainActivity.kt` 建立 `com.phonetyping.phone_typing/updater` 原生 `MethodChannel`，實作版本查詢、裝置 `Build.SUPPORTED_ABIS` 讀取、更新暫存目錄管理、`REQUEST_INSTALL_PACKAGES` 未知來源安裝權限檢查與跳轉、`FileProvider` 呼叫系統安裝器與過期暫存檔清理。
  - 新增 `lib/core/update_service.dart` 更新引擎，支援冷啟動自動清理舊暫存檔與 6 小時節流靜默檢查、依裝置 ABI 優先序挑選 `phoneTyping-android-arm64.apk` 或 `phoneTyping-android-armeabi-v7a.apk`、串流下載進度回報與 `UpdateCancelToken` 協作式取消、忽略版本持久化（`StorageService`）。
  - 新增 `lib/features/update/update_dialog.dart` 更新對話框，整合首頁可收合更新橫幅與設定頁「軟體更新」卡片，完整呈現版本變化、更新日誌、未知來源權限引導、下載進度條、SHA-256 驗證狀態與取消／重試操作。
- **GitHub Actions 自動發佈與打包腳本升級（CI/CD）**：
  - 新增 `.github/workflows/release.yml`：推送 `v*` Tag（或手動 `workflow_dispatch` 試建）自動於雲端平行執行 `build-pc`（`windows-latest`）與 `build-android`（`ubuntu-latest`），通過雙端靜態檢查與單元測試後，由 `publish-release` 產生確定性 `SHA256SUMS.txt` 並發佈 GitHub Release。
  - 升級 `scripts/build-release.ps1`：新增 `-Version` 參數（預設讀取 `android-app/pubspec.yaml`）、自動注入 Go `ldflags` 與 Flutter `--build-name`，並同步輸出 `dist/SHA256SUMS.txt`（UTF-8 無 BOM）。

### 安全性強化（Security）
- **嚴格 HTTPS 白名單與逐跳 Redirect 防護**：雙端僅允許 `https`、預設 443 埠、無 userinfo 之官方 GitHub 網域（`github.com`、`api.github.com`、`objects.githubusercontent.com`、`release-assets.githubusercontent.com`），並限制 `github.com`／`api.github.com` 必須符合 `Dorncy/phoneTyping` 路徑前綴；Go `CheckRedirect` 與 Dart 手動 Redirect 迴圈皆逐跳驗證目標 URL（最多 5 跳），防範協定降級與 SSRF。
- **強制 SHA-256 完整性驗證**：Android 端下載 APK 前先驗證並解析 `SHA256SUMS.txt`，串流寫入 `.part` 檔同步計算增量雜湊；若缺少校驗檔、找不到對應項目、檔案超過 150 MB 上限或雜湊不符，一律拒裝並立即刪除暫存檔。
- **原生安裝路徑隔離與防注入**：`update_file_paths.xml` 僅暴露 `cacheDir/updates/` 最小路徑範圍，`MainActivity.kt` 以 `canonicalFile` 前綴檢查防止路徑穿越並強制 `.apk` 副檔名；PC 端外部開啟連結經由 `IsAllowedReleasePageURL` 正則鎖定官方 Releases 頁面，控制台以 `textContent` 渲染更新日誌防禦 XSS，且 `POST /api/update/check` 受 Host 與 `X-PhoneTyping-UI` CSRF 中介層防護。
- **正式簽章 Fail-Fast 與金鑰隔離**：`android-app/android/app/build.gradle.kts` 支援環境變數與本機 `key.properties` 雙路徑載入，設定 `REQUIRE_RELEASE_SIGNING=true`（Tag 正式發佈）或簽章組態不完整時立即以 `GradleException` 失敗，杜絕誤發 debug 簽章包；CI 透過 `if: always()` 清除暫存 keystore。

### 測試與品質（Testing & Quality）
- **Go 單元測試**：涵蓋 9 個套件（新增 `internal/updater` 與 `localui_update_test.go`），`go vet ./...` 與 `go test -count=1 ./...` 全數通過。
- **Flutter 分析與測試**：`flutter analyze` 0 問題，`flutter test` 擴增至 60/60 全數通過（涵蓋 SemVer、URL 白名單、重定向攔截、ABI 挑選、SHA-256 不符刪檔、取消下載與 UI 元件互動）。
- **變異驗證**：針對 5 項核心判斷邏輯（Go SemVer 正式版優先、HTTPS 強制、Redirect 攔截；Dart 非 443 埠攔截、SHA-256 比對拒裝）執行變異驗證，均成功擊殺並還原複測全綠。

---

## [v1.0.0] - 2026-12-08

phoneTyping 首個正式發行版本，完成 Windows 電腦端與 Android 手機端雙通道加密輸入工具的完整核心功能、安全防護、雙主題視覺體驗與瘦身打包流程。

### 新增功能（Added）
- **Windows 電腦端常駐代理（Go）**：
  - 採用純 Go（`CGO_ENABLED=0`）建置，無須安裝 MSVC／CGO 建置鏈，支援 Windows 系統匣常駐、左鍵連點開控制台、右鍵選單與開機自啟切換。
  - 透過 Win32 `SendInput` 與 `KEYEVENTF_UNICODE` 穩定注入 UTF-16 文字，完整支援中文與超 BMP Emoji（高／低代理對拆解），並將換行統一轉為 `VK_RETURN`。
  - 內建安全剪貼簿貼上備援模式：貼上前檢查並備份既有純文字內容，若剪貼簿含非純文字資料（圖片／檔案）則保留原剪貼簿並自動降級為分批 `SendInput`。
  - 支援 ADB 路徑彈性探測（使用者設定 → `PATH` → `%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe`）與自動維護 `adb reverse` 埠轉發。
- **Android 手機端常駐 App（Flutter）**：
  - 透過 Android 前景服務（Foreground Service）搭配低干擾常駐通知維持背景偵測與連線，並支援從通知一鍵返回輸入畫面。
  - 提供「草稿確認送出（預設）」與「即時同步」雙輸入模式，相容注音、倉頡、手寫、語音辨識與剪貼簿貼上。
  - 首頁維持極簡聚焦輸入；設定頁提供「顯示控制鍵與快捷鍵」開關（預設關閉），開啟後顯示 Enter／Backspace／常用快捷鍵，並可展開 Tab、Esc 與方向鍵面板。
- **雙通道加密連線與自動切換**：
  - 同時支援 **USB 有線直連（`adb reverse`）** 與 **區域網 Wi-Fi（WSS，預設埠 `17890`）**，支援斷線自動重連與通道切換。
  - PC 端生成並持久化自簽 ECDSA P-256 憑證，手機端以 **SHA-256 指紋釘選（Certificate Pinning）** 驗證；搭配區域網 UDP 探索（預設埠 `17891`）與虛擬網卡過濾，即使路由器重配 DHCP 浮動 IP 亦無須重新掃碼配對。
- **雙端雙主題視覺與品牌識別**：
  - 電腦端本機控制台與手機端 App 同步支援「**暖米紙韻（Warm Linen）淺色預設**」與「**深邃極光（Midnight Precision）深色**」即時切換主題。
  - 雙端換裝專屬品牌應用程式圖示與系統匣圖示。
- **建置與環境自動化腳本**：
  - 新增一鍵瘦身打包腳本 `scripts/build-release.ps1`（支援 `-PCOnly`、`-AndroidOnly`、`-SkipPC`、`-SkipAndroid`、`-RunTests`、`-InstallAndroid`，產物集中輸出至 `dist/`）。
  - 新增可重複執行（Idempotent）之 Windows 防火牆設定腳本 `scripts/setup-firewall.ps1`，僅於「私人網路」設定檔放行 TCP `17890` 與 UDP `17891`。

### 安全性與品質（Security & Quality）
- **首包強制 Token 認證**：無論 USB 或 Wi-Fi 通道，WebSocket 建立後首個封包必須通過高熵 Pairing Token 驗證，未驗證連線一律拒絕文字注入與按鍵操作。
- **訊息去重與回執**：導入 `msg_id` 短期去重快取（容量 500、TTL 60 秒）與 `ack` 回執機制，防止網路抖動重送導致重複輸入。
- **信任撤銷同步輪換**：於電腦端控制台撤銷已信任裝置時，自動輪換 Pairing Token，確保已撤銷裝置無法再連入。
- **本機控制台縱深防護**：控制台僅綁定 `127.0.0.1`（預設埠 `17892`），實作 Host 標頭檢查防範 DNS Rebinding、POST 請求防護防範 CSRF，前端全面使用純 DOM API 繪製防範 XSS。
- **隔離系統根憑證**：手機端 WSS 連線不信任系統預設憑證清單，僅接受與已配對裝置相符之 SHA-256 憑證指紋。
- **零歷史隱私保護**：手機端首頁不留存輸入與發送歷史紀錄，並設定 `android:allowBackup="false"` 防止敏感配對資訊遭系統自動備份。
- **僅 USB 隔離模式**：開啟後伺服器僅監聽 `127.0.0.1` 並關閉區域網 UDP 探索。

### 修正與最佳化（Fixed & Optimized）
- **修正即時模式空欄 Backspace 無反應**：實作零寬空白（`\u200B`）哨兵機制，於即時模式輸入框空白時維持游標於哨兵後方，按下軟鍵盤清除鍵即可正確送出 `BACKSPACE` 並自動重裝哨兵，切換回草稿模式時即時清除。
- **修正掃碼頁相機生命週期競態**：修復於掃描 QR Code 與手動輸入分頁間切換時之相機啟動／停用競態，切換分頁自動暫停相機以節省電量。
- **Gradle 記憶體與行程最佳化**：於 `android-app/android/gradle.properties` 設定 `-Xmx3G` 並停用背景 Daemon（`org.gradle.daemon=false`），建置結束立即釋放 JVM 記憶體。
- **建置產物瘦身**：Android 端啟用 R8 程式碼壓縮、資源裁剪與 `--split-per-abi` 分包（`arm64-v8a` APK 由約 65 MB 縮減至 **24.26 MB**）；Windows 端啟用 `-trimpath` 與 `-ldflags "-H windowsgui -s -w"` 去除符號與偵錯資訊（執行檔縮減至 **8.04 MB**）。
