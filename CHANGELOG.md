# 更新日誌（Changelog）

本專案遵循 [Keep a Changelog](https://keepachangelog.com/zh-TW/1.1.0/) 格式，並採用 [語意化版本 2.0.0（Semantic Versioning）](https://semver.org/lang/zh-TW/) 規範管理版本號。

---

## [Unreleased]

### 規劃中（Planned）
- 多電腦快速切換與目標裝置管理。
- 進階自訂快捷鍵列與手勢操作擴充。
- 跨平台桌面端與更豐富的雙向狀態同步能力。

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
