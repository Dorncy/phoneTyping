# phoneTyping

讓 Android 手機透過 **USB 有線直連**或**區域網加密 Wi-Fi（WSS）**，將手機端輸入法（注音、倉頡、手寫、語音輸入、剪貼簿）穩定注入 Windows 電腦前景視窗的工具。

---

## 專案特色

- **雙通道高穩定連線**：同時支援 **USB 有線直連（`adb reverse`）** 與 **區域網 Wi-Fi（WSS）**，斷線自動重連並可切換偏好通道。
- **浮動 IP 相容加密傳輸**：PC 端持久化自簽 ECDSA P-256 憑證，手機端停用系統預設信任根並以 **SHA-256 指紋釘選（Certificate Pinning）** 驗證，搭配區域網 UDP 自動探索，路由器重配 DHCP IP 亦無需重掃配對。
- **雙端背景常駐偵測**：
  - PC 端常駐 Windows 系統匣，背景自動偵測 USB 裝置插拔並建立 `adb reverse` 埠轉發，同時監聽區域網探索封包。
  - Android 端透過前景服務（Foreground Service）常駐低干擾通知，維持背景偵測與一鍵開啟輸入介面。
- **彈性輸入體驗**：預設採「**草稿確認送出模式**」（適合中文組字與語音辨識校對），亦可切換為「**即時同步模式**」；首頁維持精簡聚焦輸入，設定頁提供「**顯示控制鍵與快捷鍵**」開關（預設關閉，開啟後提供 Enter／Backspace／常用快捷鍵與可展開的 Tab／Esc／方向鍵），完整支援中文與 Emoji（UTF-16 代理對）。
- **本機安全隔離**：提供「僅 USB 有線模式」（僅綁定 `127.0.0.1` 並關閉 UDP 探索），本機控制台限定 `127.0.0.1` 存取並具備 Host／CSRF 防護。

---

## PC 端啟動與使用方式（Windows）

### 1. 直接啟動執行檔

執行已建置完成的常駐程式：

```powershell
.\pc-agent\bin\phoneTyping.exe
```

啟動後程式會常駐於 Windows 右下角系統匣，持久化憑證與信任裝置設定會儲存於 `%APPDATA%\phoneTyping`。

常用選用參數（供 CLI 或除錯使用）：

| 參數 | 說明 |
| --- | --- |
| `-open-ui` | 啟動時自動開啟本機配對與設定控制台 |
| `-usb-only` | 啟動時強制進入僅 USB 有線模式（僅監聽 `127.0.0.1`） |
| `-headless` | 無系統匣介面模式（CLI／測試用） |
| `-wss-port <port>` | 覆寫 WSS 服務埠（預設 `17890`） |
| `-discovery-port <port>` | 覆寫 UDP 探索埠（預設 `17891`） |
| `-ui-port <port>` | 覆寫本機控制台埠（預設 `17892`） |
| `-data-dir <path>` | 覆寫設定與憑證儲存目錄 |

### 2. 系統匣選單功能

於右下角系統匣圖示點右鍵（或左鍵連點直接開控制台），提供以下操作：

- **開啟配對與設定控制台（QR Code）**：開啟本機控制台 `http://127.0.0.1:17892`（檢視連線狀態、掃描配對 QR Code、管理與撤銷已信任裝置、檢視 UIPI 等系統警示）。
- **僅 USB 有線模式（關閉區域網）**：切換是否關閉區域網監聽與 UDP 探索，僅允許本機 loopback 與 USB `adb reverse`。
- **立即重新偵測 USB（ADB）**：手動觸發重新掃描已連線的 Android 裝置並建立埠轉發。
- **開機自動啟動**：切換 Windows 登入自動啟動。
- **結束 phoneTyping**：安全停止伺服器、清理系統匣圖示並退出。

### 3. 設定區域網防火牆（Wi-Fi 連線必備）

若需透過區域網 Wi-Fi 連線，請以**系統管理員身分**開啟 PowerShell 並執行以下腳本（可重複執行，僅開放「私人網路」設定檔之 TCP `17890` 與 UDP `17891`）：

```powershell
.\scripts\setup-firewall.ps1
```

> 若只使用 USB 有線模式，則無需開放防火牆規則。

---

## 手機端建置與配對方式（Android）

### 1. 環境前置檢查（首次建置）

建置 Android APK 前，請確認已安裝 Android SDK `cmdline-tools` 並完成授權同意：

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

若手機已以 USB 連接電腦並開啟偵錯，也可直接部署：

```powershell
cd android-app
flutter run
```

### 3. 開啟 USB 偵錯與掃碼配對

1. **開啟 USB 偵錯（使用 USB 通道時）**：於手機「設定 → 關於手機」連點「版本號碼」開啟開發人員選項，進入「開發人員選項」開啟 **USB 偵錯**，接上電腦後於手機跳出的「允許 USB 偵錯」視窗點選永遠允許。
2. **掃描配對 QR Code**：
   - 於 PC 端開啟本機配對控制台 `http://127.0.0.1:17892`。
   - 開啟手機端 **phoneTyping** App，點選掃描配對 QR Code，對準控制台上的 QR Code 完成信任配對。
   - 配對完成後即可依需求切換「草稿確認送出」或「即時同步」開始輸入；若需於首頁使用控制鍵／快捷鍵面板，可至 App「設定」開啟「**顯示控制鍵與快捷鍵**」（預設關閉以保持首頁簡潔）；若要撤銷裝置，可於 PC 控制台撤銷信任（會同步輪換配對 Token）。

---

## 開發指令

### 一鍵瘦身建置（PC + Android）

於專案根目錄執行建置腳本，可一次產出精簡版 `pc-agent\bin\phoneTyping.exe`（去除符號表與偵錯資訊）與 `--split-per-abi` 瘦身 Android APK（現代 Android 手機建議安裝 `app-arm64-v8a-release.apk`）：

```powershell
.\scripts\build-release.ps1
# 僅建置單邊時可加上 -SkipAndroid 或 -SkipPC
.\scripts\build-release.ps1 -SkipAndroid
.\scripts\build-release.ps1 -SkipPC
```

### PC 端（Go，`pc-agent\` 目錄）

```powershell
cd pc-agent
go test -v ./...
go vet ./...
go build -trimpath -ldflags "-H windowsgui -s -w" -o bin\phoneTyping.exe .\cmd\agent
```

### Android 端（Flutter，`android-app\` 目錄）

```powershell
cd android-app
flutter analyze
flutter test
flutter build apk --release --split-per-abi
```

> `android-app\android\gradle.properties` 已預設 `org.gradle.daemon=false` 與 `-Xmx3G`，編譯結束即自動釋放記憶體。

### ADB 常用檢查

```powershell
adb devices
adb reverse tcp:17890 tcp:17890
adb reverse --list
```

---

## 常見排錯

### 1. Windows 系統管理員視窗無法輸入（UIPI 權限限制）
- **原因**：Windows 安全機制（UIPI）禁止一般權限程式透過 `SendInput` 對「以系統管理員身分執行」的目標視窗（如系統管理員終端機、工作管理員、部分安裝程式）送出按鍵。
- **現象**：PC 控制台與手機首頁皆會顯示 `inject_failed`／UIPI 權限提示橫幅。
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
