# phoneTyping 專案開發規範（GEMINI.md）

## 1. 專案總覽

**phoneTyping** 是一套讓 Android 手機直接連接 Windows 電腦，透過手機端輸入法（注音、倉頡、手寫、語音輸入、剪貼簿）將文字穩定注入電腦前景視窗，並支援雙通道加密媒體與檔案傳輸的桌面整合工具。

核心設計目標：
- **雙通道高穩定連線**：同時支援 **USB 有線直連（`adb reverse`）** 與 **區域網 Wi-Fi（WSS）**，並支援斷線重連與通道切換。
- **獨立 Windows 桌面軟體介面（v3.0.0）**：
  - PC 端採用 **Wails v2 + Microsoft Edge WebView2** 建置為單一可執行檔 `phoneTyping.exe`（`CGO_ENABLED=0`，免 MSVC），徹底取代 v1/v2 的外部瀏覽器本機控制台（`127.0.0.1:17892`）。
  - 具備三頁式側邊欄（總覽與配對、媒體與傳檔、設定與更新）、關閉視窗縮小至系統匣常駐、原生資料夾挑選對話框、原生多選檔案對話框與大檔零拷貝拖放（`OnFileDrop`）。
  - Android 端透過前景服務（Foreground Service）常駐低干擾通知，背景偵測連線並支援一鍵叫出輸入或傳檔介面。
- **相容浮動 IP 的加密傳輸（WSS）**：採用持久化自簽 ECDSA P-256 憑證 + **SHA-256 指紋釘選（Certificate Pinning）** + 區域網自動探索（UDP Broadcast），即使路由器重新分配 DHCP IP 亦無需重掃配對。
- **雙通道加密媒體與檔案傳輸（v3.0.0）**：
  - 共用既有 TCP `17890` TLS 伺服器與 `adb reverse` 通道，將控制平面（`/ws`，`protocol/schema.json` v2）與資料平面（HTTPS `/api/v1/transfer/*`）分離，免開新防火牆埠且邊傳大檔不阻塞毫秒級打字。
  - 採用 **2 MB 分塊串流斷點續傳** 與 **強制 SHA-256 完整性驗證**；**手機 → 電腦**預設開啟（支援 App 內挑選與 Android 相簿 Share Sheet 分享，原畫質無損）；**電腦 → 手機**於**雙端預設關閉**，須於 PC 與 Android 雙邊手動開啟才開放，並透過 Android 原生 MediaStore 寫入相簿／下載。
  - **自訂 PC 接收路徑永久保留**：持久化儲存於 `%APPDATA%\phoneTyping\config.json`（`.tmp → Rename` 原子寫入並記錄 `media_receive_dir_customized`），跨版本更新、重啟或外接磁碟暫時離線皆絕不重設，並透過 `auth_ok` 與 `transfer_policy_sync` 即時同步顯示於手機設定頁。
- **輸入體驗**：預設採「**草稿確認送出模式**」（最適合中文組字與語音辨識修正），並提供「**即時同步模式**」切換開關。
- **雙端自動檢查更新與雲端自動發佈（v2.0.0+）**：
  - 透過公開倉庫 GitHub Releases API 進行確定性 SemVer 版本比對，強制 HTTPS 官方網域白名單與逐跳 Redirect 驗證。
  - Android 端內建 APK 串流下載、`SHA256SUMS.txt` 強制完整性驗證與 `FileProvider` 系統安裝橋接；PC 端於系統匣與獨立桌面視窗提示更新並導向官方 Release 頁（不自我覆寫執行檔）。
  - 透過 GitHub Actions（`.github/workflows/release.yml`）在推送 `v*` Tag 時平行建置 Windows 獨立桌面執行檔與正式簽章 Android 分包 APK，並自動產出 `SHA256SUMS.txt` 與發佈 Release。

---

## 2. 技術架構與目錄結構

本專案採 Monorepo 結構：

```text
f:\Project\phoneTyping\
├── GEMINI.md              # 本專案開發規範、架構與避坑紀錄
├── .gitignore             # 版控忽略清單（含私鑰、keystore 與本機設定）
├── .github\
│   └── workflows\
│       └── release.yml    # GitHub Actions 雲端建置、SHA256SUMS 與 Release 發佈管線
├── docs\                  # 公開版本規格與使用指南（v1.0.0.md、v2.0.0.md、v3.0.0.md）
├── scripts\               # 本機一鍵打包（build-release.ps1）與防火牆腳本
├── protocol\
│   └── schema.json        # 雙端共用 WebSocket 控制平面與 HTTPS 資料平面協定規格（v2）
├── pc-agent\              # Go + Wails v2 電腦端獨立桌面程式（純 Go 無 CGO，免 MSVC）
│   ├── wails.json         # Wails v2 應用程式組態
│   ├── cmd\agent\         # 主程式進入點、Windows 資源檔（.syso）與內嵌桌面前端
│   │   └── frontend\dist\ # 內嵌式獨立桌面前端資源（index.html、logo.png）
│   ├── internal\
│   │   ├── adb\           # ADB 路徑探測、裝置監控、adb reverse 管理
│   │   ├── auth\          # Pairing Token、信任裝置管理、憑證產生與指紋
│   │   ├── config\        # %APPDATA%\phoneTyping\config.json 原子讀寫與自訂接收路徑持久化
│   │   ├── desktop\       # Wails v2 Go↔UI Binding、節流事件推播、QR 快取、原生對話框與拖放
│   │   ├── discovery\     # 區域網 UDP 探索回應與虛擬網卡過濾
│   │   ├── injector\      # Windows SendInput (UTF-16/控制鍵) 與剪貼簿安全備援
│   │   ├── protocol\      # 訊息結構（含 transfer_* 訊息）、編解碼與 msg_id 去重快取
│   │   ├── server\        # 共用 TCP 17890 WSS + /api/v1/transfer/* 伺服器
│   │   ├── transfer\      # 雙向傳輸引擎、檔名消毒、O_EXCL 防護、TTL 清理、磁碟空間檢核
│   │   ├── tray\          # Windows 系統匣常駐 UI、喚醒主視窗、開啟接收目錄、動態更新與開機自啟
│   │   ├── updater\       # GitHub Releases 檢查器、SemVer 比較、Redirect 與 URL 白名單驗證
│   │   └── version\       # 建置期 ldflags 注入之版本號與官方 Release 端點常數
│   └── go.mod
└── android-app\           # Flutter Android 常駐偵測、輸入與雙向傳檔 App
    ├── android\app\src\main\
    │   ├── kotlin\...\MainActivity.kt   # MethodChannel 更新安裝橋接與原生媒體橋接（Photo Picker/SAF/Share/MediaStore）
    │   └── res\xml\update_file_paths.xml # 最小範圍暴露 cacheDir/updates/ 供系統安裝器讀取
    ├── lib\
    │   ├── core\          # 協定模型、WSS Pinning Client、通道管理、UDP 探索、UpdateService、TransferService
    │   ├── service\       # Foreground Service 常駐背景偵測與通知狀態管理
    │   ├── features\      # 輸入主頁、媒體傳檔頁（transfer/）、QR 掃描配對頁、設定頁、update/ 更新對話框
    │   └── main.dart
    └── pubspec.yaml
```

---

## 3. 環境與常用指令

### 3.1 開發環境（本機標準）
- **Go + Wails v2**：PC 端開發與建置（Windows amd64，純 Go `CGO_ENABLED=0`，免 MSVC；系統需具 Microsoft Edge WebView2 Runtime）
- **Flutter**：Android App 開發與建置（搭配 Android Studio + JDK 21 + Android SDK `android-35`）
- **Android SDK / ADB**：`C:\Users\zdc52\AppData\Local\Android\Sdk`（需設 `ANDROID_HOME` 並將 `platform-tools` 加入 `PATH`）

### 3.2 PC 端指令（於 `pc-agent\` 目錄）
```powershell
go test -count=1 -v ./...
go vet ./...
go build -tags 'desktop,production' -trimpath -ldflags "-H windowsgui -s -w -X phonetyping/pc-agent/internal/version.Version=3.0.0" -o bin\phoneTyping.exe .\cmd\agent
```

### 3.3 Android 端指令（於 `android-app\` 目錄）
```powershell
flutter doctor
flutter analyze
flutter test
flutter build apk --release --split-per-abi
```

### 3.4 一鍵打包腳本（於專案根目錄）
```powershell
# 同時打包 PC 端 Wails v2 獨立桌面 .exe 與 Android 瘦身分包 APK，並自動產生 dist\SHA256SUMS.txt
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1

# 指定版本號注入 / 只打包電腦端 / 只打包手機端 / 自動安裝至手機 / 打包前先跑測試
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -Version 3.0.0
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -PCOnly
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -AndroidOnly -InstallAndroid
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -RunTests
```

### 3.5 雲端自動發佈（由使用者親自推送 Tag 觸發 `.github/workflows/release.yml`）
- 推送符合 `v*` 格式的 Git Tag（如 `v3.0.0`）後，GitHub Actions 會平行執行 `build-pc`（使用 `-tags 'desktop,production'`）、`build-android` 與 `publish-release`，自動產出 `SHA256SUMS.txt` 並建立 GitHub Release。
- 亦可於 GitHub Actions 介面手動觸發 `workflow_dispatch` 進行試建（dry-run）。
- 代理人嚴禁執行 `git commit` 或 `git push`（包含推送 Tag）。

### 3.6 ADB 常用檢查指令
```powershell
adb devices
adb reverse tcp:17890 tcp:17890
adb reverse --list
```

---

## 4. 開發規範與品質要求

1. **語言規範**：
   - 所有使用者介面（PC 獨立桌面視窗／系統匣、Android App 畫面與通知）一律使用**繁體中文**。
   - 程式內部日誌（log）、錯誤代碼、協定欄位與測試輸出訊息一律使用**英文**。
2. **安全與機密控管**：
   - 本機動態產生的 TLS 私鑰（`*.key`、`*.pem`）、信任裝置清單（`trusted_devices.json`）、配對 Token，以及 Android 正式簽章金鑰（`*.jks`、`*.keystore`、`android-app\android\key.properties`）**嚴禁寫入或提交至版控**；CI 雲端建置僅透過 GitHub Actions Secrets 注入並於步驟結束（`if: always()`）強制刪除暫存檔案。
   - 無論 USB 或 Wi-Fi，WebSocket 連線後首包皆須完成 Token 認證，未通過驗證不得執行任何文字注入、按鍵操作或檔案傳輸。
   - 「僅 USB 模式」時伺服器僅綁定 `127.0.0.1`，不對外開啟區域網介面。
   - **獨立桌面移除本機 HTTP UI 攻擊面（v3.0.0）**：執行時期不再監聽 `127.0.0.1:17892` 瀏覽器 HTTP 控制台，避免本機跨站與 DNS Rebinding 探測。
   - **雙向傳輸縱深防禦（v3.0.0）**：
     - 資料平面 `/api/v1/transfer/*` 共用 TCP `17890` TLS 伺服器，使用短效 Bearer Transfer Ticket（綁定 `client_id`）且嚴禁重導向（`followRedirects = false`）。
     - **電腦 → 手機**於 PC 端（`allow_pc_to_phone`）與 Android 端（`allowReceiveFromPc`）皆預設關閉；關閉時不僅拒絕新 Offer，更透過 `policyGuardReadSeeker` 於串流讀取期間即時中止進行中下載，並撤銷待處理 Offer。
     - 強制 **SHA-256** 完整性比對（不符即刪 `.part` 並回報錯誤）、單檔上限 4 GB、磁碟 500 MB 保留緩衝、檔名與多點保留字消毒、符號連結與 `O_EXCL` 寫入防護；下載端點僅接受隨機 `transfer_id` 白名單，絕不暴露任意本機路徑。
     - 自訂 PC 接收路徑以 `.tmp → Rename` 原子寫入 `%APPDATA%\phoneTyping\config.json` 並標記 `media_receive_dir_customized`，啟動解析失敗絕不盲覆寫原檔，且跨版本升級或磁碟離線絕不重設回預設目錄。
   - 更新檢查與 APK 下載僅允許 `https`（預設 443 埠、無 userinfo）與官方 GitHub 網域白名單（並鎖定 `Dorncy/phoneTyping` 路徑前綴），所有 Redirect 逐跳檢核（最多 5 跳）；Android 端安裝前強制通過 `SHA256SUMS.txt` 驗證且 `MainActivity.kt` 須驗證 APK 位於 `cacheDir/updates/` 內。
3. **確定性與測試規範**：
   - 測試涉及隨機數（Token、重連退避抖動）或時間（去重過期 TTL、傳輸 Session 過期）時，必須注入固定種子或 mock clock。
   - Map / Set 迭代順序不可影響網路介面排序或平手決策，平手須具確定性排序鍵（例如按介面名稱或 IP 字串字典序）。
   - 新增或修改核心判斷邏輯後，必須於單元測試全綠後進行**變異驗證**（暫時還原修正確認測試確實失敗）。
4. **檔案與 Git 規範**：
   - 報告、計畫、審查文件統一輸出至 `F:\Project\RepoFile\phoneTyping\<改動資料夾>\`。
   - 代理人禁止執行 `git commit` 或 `git push`，僅由使用者親自提交。

---

## 5. 專案避坑紀錄（Pitfalls）

- **UTF-16 代理對（Emoji）處理**：Windows `SendInput` + `KEYEVENTF_UNICODE` 接收 UTF-16 code unit；對超過 BMP（`U+FFFF`）的字元（如大多數 Emoji），Go 端必須透過 `utf16.Encode([]rune(text))` 正確拆解為高／低代理對依序送出，不可直接轉型 `uint16(r)`。
- **換行字元處理**：`\r\n` 與 `\n` 應統一正規化並轉為虛擬鍵 `VK_RETURN`（而非 Unicode `0x000A`），避免部分桌面軟體或網頁編輯器忽略換行。
- **Windows UIPI 權限限制**：一般權限執行的 PC 端程式無法向系統管理員權限的前景視窗送出 `SendInput`。遇到注入失敗或權限不足時，於日誌明確記錄並於 UI 提示使用者。
- **剪貼簿備援安全**：長文本剪貼簿貼上備援模式，貼上前須先檢查並備份原純文字剪貼簿；若剪貼簿含非純文字內容（圖片／檔案）則不覆蓋，改降級回分批 `SendInput`。
- **虛擬網卡過濾**：PC 端列舉區域網 IPv4 位址時，須過濾 Loopback (`127.0.0.0/8`)、APIPA (`169.254.0.0/16`) 以及 WSL、Hyper-V、Docker、VirtualBox、VMware、Tailscale 等常見虛擬介面，並提供手動切換選項。
- **浮動 IP 與 WSS 校驗**：區域網 DHCP IP 會變動，Android 端 `HttpClient` 不得僅依賴預設主機名／IP SAN 檢核，而應使用自訂 `badCertificateCallback` 嚴格比對憑證 `SHA-256` 指紋是否符合已配對裝置的紀錄。
- **Android 省電殺後台**：背景維持偵測與 WebSocket 連線必須透過 Android Foreground Service（附帶低干擾常駐通知），避免切出畫面數分鐘即遭系統休眠斷線。
- **Android 軟鍵盤空輸入框 Backspace 無事件**：即時同步模式下，空 `TextField` 按下鍵盤清除鍵不會改變文字而無法觸發監聽器；須於即時模式空白時自動預載零寬空白哨兵（`\u200B`，游標維持在 offset 1），偵測哨兵被刪除即送出 `BACKSPACE` 並立即重裝哨兵，切回草稿模式時須清除哨兵。
- **ADB 路徑彈性探測**：PC 端不得硬編碼 `adb` 只在系統 `PATH`，須依序探測：使用者設定路徑 → `PATH` → `%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe`。
- **Windows 跨磁碟機 Kotlin 增量快取錯誤**：專案位於 `F:\` 而 Flutter Pub Cache 位於 `C:\` 時，Kotlin Gradle Plugin 增量快取會報 `Could not close incremental caches`；須於 `android-app\android\gradle.properties` 設定 `kotlin.incremental=false`。
- **新版 Android CLI (`cmdline-tools/latest`) 與 NDK 自動安裝**：Gradle 呼叫 `sdkmanager.bat` 傳入 `ndk;<ver>` 於 Windows 可能因分號拆分成兩個參數失敗；請直接以 `android.exe sdk install 'ndk;<ver>'` 安裝對應版本 NDK。
- **Windows Console CP950 相容**：CLI 與腳本輸出禁止使用 `✓`、`⚠` 等非 CP950 符號，改用 `[OK]`、`[WARN]`、`[ERR]`。
- **Ubuntu Bash 解析 Windows CRLF `pubspec.yaml`**：`android-app/pubspec.yaml` 含 `\r\n` 換行時，於 GitHub Actions `ubuntu-latest` 以 `grep`／`awk` 擷取 `version:` 會殘留 `\r`，導致後續 `flutter build apk --build-number` 失敗；必須加上 `tr -d '\r'` 清除 CR 字元。
- **Gradle `rootProject.file` vs `project.file` 簽章路徑與 Fail-Fast**：`android-app/android/app/build.gradle.kts` 位於 `app/` 子專案，直接以 `file("release-keystore.jks")` 解析相對路徑會指向 `android/app/` 而找不到放在 `android/` 的 keystore；須先檢查絕對路徑，再依序以 `rootProject.file(...)` 與 `project.file(...)` 解析。同時當設定 `REQUIRE_RELEASE_SIGNING=true`（Tag 正式發佈）或簽章設定不完整／檔案不存在時，必須直接 `throw GradleException(...)` 中止建置，嚴禁靜默退回 `debug` 簽章。
- **Android 首次由 v1.0.0（debug 簽章）升級至 v2.0.0+（正式 Release Keystore）**：Android 禁止以不同簽章金鑰覆蓋相同 `applicationId`；首次由 v1.0.0 升級至 v2.0.0 或 v3.0.0 必須先手動解除安裝舊版一次，自 v2.0.0 起本機與 CI 共用同一把正式金鑰，後續版本即可直接在 App 內原地覆蓋更新。
- **Go HTTP `CheckRedirect` 與 `IsAllowedReleasePageURL` 嚴格驗證**：Go `http.Client` 預設會無條件跟隨 Redirect，必須設定自訂 `CheckRedirect` 逐跳驗證 `IsAllowedReleaseURL` 並限制最大跳數（5 跳），防止協定降級與 SSRF；同時在 PC 端透過 `rundll32 url.dll,FileProtocolHandler` 開啟外部瀏覽器前，必須經由 `IsAllowedReleasePageURL` 以嚴格正則鎖定官方 Releases 頁面路徑，避免惡意字元或未授權網址被送入系統啟動器。
- **Go／Dart 斷點續傳鍵值對齊（v3.0.0）**：Phone → PC 續傳不可假設雙端只用單一 ID；Go 端須同時索引 `transferID` 與 `(clientID, resume_id)`（透過 `uploadByResume` 映射），Dart 端在已有 `transferId` 時傳遞 `transferId`、否則傳遞穩定的 `resumeId`，確保斷線或切換通道後確實命中既有 `.part` 偏移。
- **Go `uploadSession` 檔案句柄洩漏與過期清理（v3.0.0）**：長期未完成之上傳 session 會持有 OS 檔案句柄與暫存磁碟空間；必須實作 `PruneExpiredSessions()`、5 分鐘背景定時清理 ticker、關閉程式時呼叫 `Manager.Close()` 釋放全部句柄，並限制單一裝置最大並行上傳數（8 筆）與扣除已承諾寫入容量後再檢核剩餘磁碟空間。
- **檔案落地 `O_EXCL` TOCTOU、符號連結與多點保留字防護（v3.0.0）**：Windows 保留裝置名檢核須截取「第一個 `.` 之前」的段落（攔截 `CON.tar.gz` 類變形）；解析不重複目標路徑時必須使用 `os.Lstat` + `EvalSymlinks` 拒絕符號連結，並在鎖內以 `O_CREATE|O_EXCL` 原子預留與改名前二次核對，防範競態覆寫。
- **Android 10+ MediaStore MIME 降級（v3.0.0）**：對 `.heic`、`.mkv` 等媒體檔案若傳入 `application/octet-stream` 插入 `Images`/`Video` MediaStore 集合會拋出 `IllegalArgumentException`；Go 端須維護明確媒體 MIME 對照表，且 Android `MainActivity.kt` 須實作 `resolveMediaStoreMime` 並於不支援集合時自動降級寫入 `Downloads/phoneTyping`。
- **PC → 手機下載失敗保留項目以支援 Range 續傳（v3.0.0）**：收到遠端 `transfer_status` 為 `failed` 時，不可立即刪除 Go 端下載白名單項目，否則手機端重試 `HTTP Range` 斷點續傳會收到 404；應保留項目直到成功完成、明確取消或 TTL 過期。
- **資料平面 HTTPS 禁止自動重導向（v3.0.0）**：Android 端針對 `/api/v1/transfer/*` 的所有資料平面 HTTPS 請求必須顯式設定 `followRedirects = false`，避免短效 Transfer Ticket 或認證標頭在意外跳轉時外洩。
- **Wails v2 `SingleInstanceLock` 與背景服務延後至 `OnStartup`**：PC 端不可在 `wails.Run(...)` 之前就啟動 TCP `17890` 伺服器、系統匣或 UDP／ADB 背景監控；須將所有服務初始化註冊於 `OnStartup`（透過 `SetOnStarted`），待 Wails 確認本行程取得單實例鎖後再啟動，否則重複雙擊 `phoneTyping.exe` 會搶埠失敗閃退而無法平滑喚醒既有視窗。
- **Windows 最大化視窗 `WindowUnminimise` 誤觸 `SC_RESTORE`**：於 `bringToFront` 將視窗喚回前景時，不可無條件呼叫 `wailsruntime.WindowUnminimise(ctx)`，否則在 Windows 上會將原本已最大化的視窗誤還原成一般尺寸；必須先檢查 `wailsruntime.WindowIsMinimised(ctx)` 確認處於最小化狀態才還原。
- **`TrayIcon` `NIM_DELETE` 退出同步等待與早期 `Quit()` 競態**：系統匣圖示須在 `Run()` 建窗前後雙重檢查 `quitRequested` 旗標，防範 `Quit()` 早於 `hwnd` 建立時造成訊息迴圈卡死或漏刪圖示；主行程退出與訊號處理器須透過 `trayDone` channel（上限 500 ms）等待 `Shell_NotifyIconW(NIM_DELETE)` 完成，避免通知區殘留幽靈圖示。
- **Android `PICKER_BUSY` 靜默處理與待傳送清單送出確認流程**：Android 端點選「選照片／影片」、「選任意檔案」或由相簿 Share Sheet 分享進來的項目皆應先進入 `TransferService` 待傳送清單（依 URI 去重並忽略空 URI），須由使用者明確按下「送出」才呼叫 `commitStagedItems()` 入隊；離線時必須保留待傳送清單回傳 0、已連線時採單次通知原子切換以防導覽列徽章歸零閃爍；UI 層則應靜默忽略原生重複點擊拋出的 `PlatformException(code: 'PICKER_BUSY')`，避免誤彈錯誤提示。
- **Android 10+ `ContentResolver.loadThumbnail` `Bitmap.Config.HARDWARE` 轉軟體位圖與影片時長隔離（v3.0.2）**：API 29+ 透過 `loadThumbnail` 載入的縮圖可能為 `Bitmap.Config.HARDWARE`，直接進行 CPU 縮放或 JPEG 壓縮會拋出例外或失敗；必須先以 `ensureSoftwareBitmap` 複製為軟體 `ARGB_8888` 並回收原圖，且檢查 `compress(...)` 回傳值，失敗時降級至 `BitmapFactory` `inSampleSize`＋`ExifInterface` 方向校正；預覽解碼須使用獨立 `previewExecutor`（避免與背景分塊上傳 `ioExecutor` 互斥排隊，並於 `onDestroy()` 關閉且防範 `RejectedExecutionException`），影片預覽應先保存正值 `durationMs` 再以獨立受保護區塊編碼縮圖，確保縮圖失敗時仍保留影片時長。
- **Flutter 長按懸浮預覽 `OverlayEntry.remove()+dispose()`、`IgnorePointer` 防搶事件與 `Completer` 併發去重（v3.0.2）**：長按預覽浮層必須整層包覆 `IgnorePointer(ignoring: true)`，避免覆蓋層攔截觸控導致 `onLongPressEnd` 無法觸發，並維護單一活躍擁有者防止雙指疊加；鬆開、取消、視窗尺寸變化（`didChangeMetrics`）、`deactivate`、`dispose` 與項目移除時皆須同步呼叫 `entry.remove()` 與 `entry.dispose()` 避免資源洩漏；縮圖快取應採有上限之非可空 LRU（失敗／空結果絕不負快取），併發請求須讓所有呼叫者（包含首位請求者）共用同一個 `Completer.future`，確保 `TransferService.dispose()` 能主動以 `null` 喚醒全部未完等待者。
