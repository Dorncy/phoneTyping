# phoneTyping 專案開發規範（GEMINI.md）

## 1. 專案總覽

**phoneTyping** 是一套讓 Android 手機直接連接 Windows 電腦並透過手機端輸入法（注音、倉頡、手寫、語音輸入、剪貼簿）將文字穩定注入電腦前景視窗的工具。

核心設計目標：
- **雙通道高穩定連線**：同時支援 **USB 有線直連（`adb reverse`）** 與 **區域網 Wi-Fi（WSS）**，並支援斷線重連與通道切換。
- **常駐後台自動偵測**：
  - PC 端常駐 Windows 系統匣，背景自動偵測 USB 裝置插拔並建立埠轉發，同時監聽區域網探索封包。
  - Android 端透過前景服務（Foreground Service）常駐低干擾通知，背景偵測連線並可一鍵叫出輸入介面。
- **相容浮動 IP 的加密傳輸（WSS）**：採用持久化自簽 ECDSA P-256 憑證 + **SHA-256 指紋釘選（Certificate Pinning）** + 區域網自動探索（UDP Broadcast / mDNS），即使路由器重新分配 DHCP IP 亦無需重掃配對。
- **輸入體驗**：預設採「**草稿確認送出模式**」（最適合中文組字與語音辨識修正），並提供「**即時同步模式**」切換開關。

---

## 2. 技術架構與目錄結構

本專案採 Monorepo 結構：

```text
f:\Project\phoneTyping\
├── GEMINI.md              # 本專案開發規範、架構與避坑紀錄
├── .gitignore             # 版控忽略清單（含私鑰與本機設定）
├── protocol\
│   └── schema.json        # 雙端共用 WebSocket JSON 協定規格
├── pc-agent\              # Go 電腦端常駐程式（純 Go 無 CGO，免 MSVC）
│   ├── cmd\agent\         # 主程式進入點
│   ├── internal\
│   │   ├── adb\           # ADB 路徑探測、裝置監控、adb reverse 管理
│   │   ├── auth\          # Pairing Token、信任裝置管理、憑證產生與指紋
│   │   ├── discovery\     # 區域網 UDP/mDNS 探索回應與虛擬網卡過濾
│   │   ├── injector\      # Windows SendInput (UTF-16/控制鍵) 與剪貼簿安全備援
│   │   ├── protocol\      # 訊息結構、編解碼與 msg_id 去重快取
│   │   ├── server\        # WSS WebSocket Server、本機配對 QR 頁面
│   │   └── tray\          # Windows 系統匣常駐 UI 與開機自啟設定
│   └── go.mod
└── android-app\           # Flutter Android 常駐偵測 App
    ├── lib\
    │   ├── core\          # 協定模型、WSS Pinning Client、通道管理、UDP/mDNS 探索
    │   ├── service\       # Foreground Service 常駐背景偵測與通知狀態管理
    │   ├── features\      # 輸入主頁、QR 掃描配對頁、設定頁
    │   └── main.dart
    └── pubspec.yaml
```

---

## 3. 環境與常用指令

### 3.1 開發環境（本機標準）
- **Go**：PC 端開發與建置（Windows amd64，純 Go `CGO_ENABLED=0`）
- **Flutter**：Android App 開發與建置（搭配 Android Studio + JDK 21 + Android SDK `android-35`）
- **Android SDK / ADB**：`C:\Users\zdc52\AppData\Local\Android\Sdk`（需設 `ANDROID_HOME` 並將 `platform-tools` 加入 `PATH`）

### 3.2 PC 端指令（於 `pc-agent\` 目錄）
```powershell
go test -v ./...
go vet ./...
go build -ldflags "-H windowsgui" -o bin\phoneTyping.exe .\cmd\agent
```

### 3.3 Android 端指令（於 `android-app\` 目錄）
```powershell
flutter doctor
flutter analyze
flutter test
flutter build apk --release
```

### 3.4 一鍵打包腳本（於專案根目錄）
```powershell
# 同時打包 PC 端瘦身 .exe 與 Android 瘦身分包 APK（產物集中複製至 dist\）
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1

# 只打包電腦端 / 只打包手機端 / 打包並透過 USB 自動安裝到手機 / 打包前先跑測試
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -PCOnly
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -AndroidOnly -InstallAndroid
powershell -ExecutionPolicy Bypass -File .\scripts\build-release.ps1 -RunTests
```

### 3.5 ADB 常用檢查指令
```powershell
adb devices
adb reverse tcp:17890 tcp:17890
adb reverse --list
```

---

## 4. 開發規範與品質要求

1. **語言規範**：
   - 所有使用者介面（PC 系統匣／設定頁、Android App 畫面與通知）一律使用**繁體中文**。
   - 程式內部日誌（log）、錯誤代碼、協定欄位與測試輸出訊息一律使用**英文**。
2. **安全與機密控管**：
   - 本機動態產生的 TLS 私鑰（`*.key`、`*.pem`）、信任裝置清單（`trusted_devices.json`）與配對 Token 必須存放在使用者資料目錄（如 `%APPDATA%\phoneTyping`），**嚴禁寫入或提交至版控**。
   - 無論 USB 或 Wi-Fi，WebSocket 連線後首包皆須完成 Token 認證，未通過驗證不得執行任何文字注入或按鍵操作。
   - 「僅 USB 模式」時伺服器僅綁定 `127.0.0.1`，不對外開啟區域網介面。
3. **確定性與測試規範**：
   - 測試涉及隨機數（Token、重連退避抖動）或時間（去重過期 TTL）時，必須注入固定種子或 mock clock。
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
