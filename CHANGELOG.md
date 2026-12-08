# 更新日誌（Changelog）

本專案遵循 [Keep a Changelog](https://keepachangelog.com/zh-TW/1.1.0/) 格式，並採用 [語意化版本 2.0.0（Semantic Versioning）](https://semver.org/lang/zh-TW/) 規範管理版本號。

---

## [Unreleased]

### 規劃中（Planned for v2.0.0）
- 多電腦快速切換與目標裝置管理。
- 進階自訂快捷鍵列與手勢操作擴充。
- 跨平台桌面端與更豐富的雙向狀態同步能力。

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
