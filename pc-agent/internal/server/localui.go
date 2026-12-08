package server

import (
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"strings"
	"time"

	qrcode "github.com/skip2/go-qrcode"

	"phonetyping/pc-agent/internal/adb"
	"phonetyping/pc-agent/internal/auth"
	"phonetyping/pc-agent/internal/discovery"
	"phonetyping/pc-agent/internal/protocol"
)

const csrfHeaderName = "X-PhoneTyping-UI"

//go:embed assets/favicon.ico
var embeddedFaviconICO []byte

//go:embed assets/logo.png
var embeddedLogoPNG []byte

/**
 * ModeController allows the local configuration UI to toggle USB-only vs Dual mode.
 */
type ModeController interface {
	SetUSBOnlyMode(ctx context.Context, usbOnly bool) error
	IsUSBOnlyMode() bool
}

/**
 * LocalUIServer exposes a localhost-only (127.0.0.1) pairing QR and device management web UI.
 */
type LocalUIServer struct {
	uiPort        int
	wssPort       int
	discoveryPort int
	authMgr       *auth.Manager
	wss           *WSSServer
	adbMon        *adb.Monitor
	modeCtl       ModeController

	httpServer *http.Server
	listener   net.Listener
}

/**
 * NewLocalUIServer builds a localhost-bound pairing and settings server.
 */
func NewLocalUIServer(
	uiPort int,
	wssPort int,
	discoveryPort int,
	authMgr *auth.Manager,
	wss *WSSServer,
	adbMon *adb.Monitor,
	modeCtl ModeController,
) *LocalUIServer {
	if discoveryPort <= 0 {
		discoveryPort = protocol.DefaultDiscoveryPort
	}
	return &LocalUIServer{
		uiPort:        uiPort,
		wssPort:       wssPort,
		discoveryPort: discoveryPort,
		authMgr:       authMgr,
		wss:           wss,
		adbMon:        adbMon,
		modeCtl:       modeCtl,
	}
}

/**
 * Handler constructs the hardened HTTP handler with Host (DNS rebinding) and CSRF protection.
 */
func (u *LocalUIServer) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/", u.handleIndex)
	mux.HandleFunc("/favicon.ico", u.handleFavicon)
	mux.HandleFunc("/assets/logo.png", u.handleLogoPNG)
	mux.HandleFunc("/api/status", u.handleStatus)
	mux.HandleFunc("/api/qr.png", u.handleQRPNG)
	mux.HandleFunc("/api/mode", u.handleMode)
	mux.HandleFunc("/api/token/rotate", u.handleRotateToken)
	mux.HandleFunc("/api/devices/revoke", u.handleRevokeDevice)
	mux.HandleFunc("/api/adb/refresh", u.handleADBRefresh)
	return u.securityMiddleware(mux)
}

/**
 * Start binds strictly to 127.0.0.1 and serves the pairing page and local JSON API.
 */
func (u *LocalUIServer) Start() error {
	addr := fmt.Sprintf("127.0.0.1:%d", u.uiPort)
	ln, err := net.Listen("tcp4", addr)
	if err != nil {
		return fmt.Errorf("listen_local_ui(%s): %w", addr, err)
	}
	u.listener = ln

	u.httpServer = &http.Server{
		Handler:           u.Handler(),
		ReadHeaderTimeout: 5 * time.Second,
	}

	log.Printf("local pairing UI listening on http://%s", ln.Addr().String())
	go func() {
		if err := u.httpServer.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) && !errors.Is(err, net.ErrClosed) {
			log.Printf("local UI server error: %v", err)
		}
	}()
	return nil
}

/**
 * Stop shuts down the localhost UI server.
 */
func (u *LocalUIServer) Stop(ctx context.Context) error {
	if u.httpServer != nil {
		return u.httpServer.Shutdown(ctx)
	}
	return nil
}

/**
 * URL returns the browser URL for the local pairing dashboard.
 */
func (u *LocalUIServer) URL() string {
	return "http://" + u.expectedHost()
}

func (u *LocalUIServer) expectedHost() string {
	if u.listener != nil {
		return u.listener.Addr().String()
	}
	return fmt.Sprintf("127.0.0.1:%d", u.uiPort)
}

func (u *LocalUIServer) securityMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		expectedHost := u.expectedHost()
		if !strings.EqualFold(strings.TrimSpace(r.Host), expectedHost) {
			http.Error(w, "forbidden host", http.StatusForbidden)
			return
		}

		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			if r.Header.Get(csrfHeaderName) != "1" {
				http.Error(w, "missing csrf header", http.StatusForbidden)
				return
			}
			origin := strings.TrimSpace(r.Header.Get("Origin"))
			if origin != "" && !strings.EqualFold(origin, "http://"+expectedHost) {
				http.Error(w, "forbidden origin", http.StatusForbidden)
				return
			}
		}

		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		next.ServeHTTP(w, r)
	})
}

func (u *LocalUIServer) handleFavicon(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	w.Header().Set("Content-Type", "image/x-icon")
	w.Header().Set("Cache-Control", "public, max-age=3600")
	_, _ = w.Write(embeddedFaviconICO)
}

func (u *LocalUIServer) handleLogoPNG(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	w.Header().Set("Content-Type", "image/png")
	w.Header().Set("Cache-Control", "public, max-age=3600")
	_, _ = w.Write(embeddedLogoPNG)
}

func (u *LocalUIServer) buildPairingPayload() protocol.PairingQRPayload {
	ips, _ := discovery.ListLANIPv4s()
	if ips == nil {
		ips = []string{}
	}
	return protocol.PairingQRPayload{
		Version:    1,
		DeviceID:   u.authMgr.DeviceID(),
		PCName:     u.authMgr.PCName(),
		Port:       u.wssPort,
		Token:      u.authMgr.PairingToken(),
		CertSHA256: u.authMgr.CertSHA256(),
		IPs:        ips,
	}
}

func (u *LocalUIServer) handleStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	pairing := u.buildPairingPayload()
	var adbSnap adb.Snapshot
	if u.adbMon != nil {
		adbSnap = u.adbMon.Snapshot()
	}
	usbOnly := u.wss.IsUSBOnly()
	if u.modeCtl != nil {
		usbOnly = u.modeCtl.IsUSBOnlyMode()
	}
	resp := map[string]any{
		"server_version":    ServerVersion,
		"usb_only":          usbOnly,
		"discovery_port":    u.discoveryPort,
		"pairing":           pairing,
		"active_clients":    u.wss.ActiveClients(),
		"trusted_devices":   u.authMgr.ListTrustedDevices(),
		"adb":               adbSnap,
		"last_inject_error": u.wss.LastInjectError(),
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(resp)
}

func (u *LocalUIServer) handleQRPNG(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	payloadBytes, err := json.Marshal(u.buildPairingPayload())
	if err != nil {
		http.Error(w, "encode error", http.StatusInternalServerError)
		return
	}
	png, err := qrcode.Encode(string(payloadBytes), qrcode.Medium, 280)
	if err != nil {
		http.Error(w, "qr encode error", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "image/png")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(png)
}

func (u *LocalUIServer) handleMode(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		USBOnly bool `json:"usb_only"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, "invalid json", http.StatusBadRequest)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	var err error
	if u.modeCtl != nil {
		err = u.modeCtl.SetUSBOnlyMode(ctx, req.USBOnly)
	} else {
		err = u.wss.SetUSBOnly(ctx, req.USBOnly)
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_, _ = w.Write([]byte(`{"ok":true}`))
}

func (u *LocalUIServer) handleRotateToken(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	tok, err := u.authMgr.RotatePairingToken()
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "token": tok})
}

func (u *LocalUIServer) handleRevokeDevice(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		ClientID string `json:"client_id"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.ClientID == "" {
		http.Error(w, "invalid client_id", http.StatusBadRequest)
		return
	}
	removed, err := u.authMgr.RevokeDevice(req.ClientID)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	u.wss.DisconnectClient(req.ClientID)
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "removed": removed})
}

func (u *LocalUIServer) handleADBRefresh(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if u.adbMon != nil {
		u.adbMon.TriggerRefresh()
	}
	w.Header().Set("Content-Type", "application/json")
	_, _ = w.Write([]byte(`{"ok":true}`))
}

func (u *LocalUIServer) handleIndex(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write([]byte(localUIHTML))
}

const localUIHTML = `<!DOCTYPE html>
<html lang="zh-Hant">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>phoneTyping — 電腦端控制台</title>
  <link rel="icon" href="/favicon.ico" />
  <style>
    :root {
      --bg: #0b0f17;
      --surface: #131a26;
      --surface-alt: #1a2333;
      --border: #263247;
      --text: #e6edf3;
      --muted: #94a3b8;
      --accent: #38bdf8;
      --indigo: #6366f1;
      --green: #22c55e;
      --yellow: #f59e0b;
      --red: #f43f5e;
      --radius: 14px;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: 28px 18px 56px;
      background:
        radial-gradient(640px 360px at 14% 0%, rgba(56,189,248,0.12), transparent 60%),
        radial-gradient(560px 340px at 88% 6%, rgba(99,102,241,0.14), transparent 60%),
        var(--bg);
      color: var(--text);
      font-family: "Segoe UI", "Microsoft JhengHei", -apple-system, sans-serif;
      line-height: 1.6;
      text-align: left;
    }
    .container { max-width: 920px; margin: 0 auto; }

    .hero {
      display: flex;
      justify-content: space-between;
      align-items: center;
      flex-wrap: wrap;
      gap: 16px;
      background: linear-gradient(135deg, rgba(19,26,38,0.96), rgba(26,35,51,0.92));
      border: 1px solid var(--border);
      border-radius: var(--radius);
      padding: 20px 24px;
      margin-bottom: 18px;
      box-shadow: 0 12px 32px rgba(0,0,0,0.32);
    }
    .brand { display: flex; align-items: center; gap: 14px; }
    .brand img {
      width: 44px;
      height: 44px;
      border-radius: 11px;
      box-shadow: 0 4px 16px rgba(56,189,248,0.28);
    }
    .brand h1 { margin: 0; font-size: 1.38rem; color: #fff; letter-spacing: 0.2px; }
    .brand p { margin: 2px 0 0; font-size: 0.86rem; color: var(--muted); }

    .segmented {
      display: inline-flex;
      background: #0b0f17;
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 4px;
      gap: 4px;
    }
    .seg-btn {
      border: none;
      background: transparent;
      color: var(--muted);
      padding: 7px 14px;
      border-radius: 7px;
      font-size: 0.88rem;
      font-weight: 600;
      cursor: pointer;
      transition: all 0.15s ease;
    }
    .seg-btn:hover { color: #fff; }
    .seg-btn.active {
      background: linear-gradient(135deg, #0284c7, #4f46e5);
      color: #fff;
      box-shadow: 0 2px 10px rgba(56,189,248,0.25);
    }

    .alert-warn {
      background: rgba(244,63,94,0.14);
      border: 1px solid rgba(244,63,94,0.6);
      border-radius: 10px;
      padding: 12px 16px;
      margin-bottom: 16px;
      color: #fda4af;
      display: none;
      font-size: 0.92rem;
    }

    .main-grid {
      display: grid;
      grid-template-columns: 310px 1fr;
      gap: 18px;
      margin-bottom: 18px;
      align-items: start;
    }
    @media (max-width: 780px) { .main-grid { grid-template-columns: 1fr; } }

    .card {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: var(--radius);
      padding: 20px 22px;
      margin-bottom: 18px;
    }
    .main-grid .card { margin-bottom: 0; }

    h2 {
      margin: 0 0 14px;
      font-size: 1.05rem;
      color: #fff;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
    }

    .qr-panel { text-align: center; }
    .qr-frame {
      display: inline-block;
      background: #ffffff;
      padding: 12px;
      border-radius: 14px;
      box-shadow: 0 10px 26px rgba(0,0,0,0.45);
      margin-bottom: 12px;
    }
    .qr-frame img { display: block; width: 236px; height: 236px; }
    .qr-hint {
      color: var(--muted);
      font-size: 0.84rem;
      margin: 0 0 12px;
      text-align: left;
    }
    .qr-actions {
      display: flex;
      gap: 8px;
      justify-content: center;
      flex-wrap: wrap;
    }

    .stat-grid {
      display: grid;
      grid-template-columns: 1fr 1fr;
      gap: 12px;
      margin-bottom: 14px;
    }
    @media (max-width: 560px) { .stat-grid { grid-template-columns: 1fr; } }
    .stat-tile {
      background: var(--surface-alt);
      border: 1px solid var(--border);
      border-radius: 11px;
      padding: 12px 14px;
    }
    .stat-label { color: var(--muted); font-size: 0.8rem; margin-bottom: 6px; display: block; }
    .stat-val { font-size: 0.94rem; font-weight: 600; color: #fff; }

    .kv-list { display: flex; flex-direction: column; gap: 10px; }
    .kv-row {
      background: var(--surface-alt);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 10px 13px;
    }
    .kv-head {
      display: flex;
      justify-content: space-between;
      align-items: center;
      margin-bottom: 4px;
    }
    .label { color: var(--muted); font-size: 0.8rem; }

    code {
      background: #090d14;
      border: 1px solid rgba(38,50,71,0.9);
      border-radius: 6px;
      padding: 2px 7px;
      font-family: "Cascadia Code", Consolas, monospace;
      font-size: 0.84rem;
      color: #7dd3fc;
      word-break: break-all;
      display: inline-block;
    }

    .btn {
      background: var(--surface-alt);
      color: var(--text);
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 7px 12px;
      cursor: pointer;
      font-size: 0.85rem;
      font-weight: 600;
      transition: border-color 0.15s ease, background 0.15s ease;
    }
    .btn:hover { border-color: var(--accent); color: #fff; }
    .btn-sm { padding: 4px 9px; font-size: 0.78rem; }
    .btn-danger {
      background: rgba(244,63,94,0.14);
      border-color: rgba(244,63,94,0.55);
      color: #fda4af;
    }
    .btn-danger:hover { border-color: var(--red); color: #fff; }

    .badge {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      padding: 3px 10px;
      border-radius: 999px;
      font-size: 0.8rem;
      font-weight: 600;
      margin: 2px 6px 2px 0;
    }
    .dot { width: 7px; height: 7px; border-radius: 50%; display: inline-block; }
    .b-green { background: rgba(34,197,94,0.15); color: #4ade80; }
    .b-green .dot { background: #22c55e; }
    .b-blue { background: rgba(56,189,248,0.15); color: #7dd3fc; }
    .b-blue .dot { background: #38bdf8; }
    .b-yellow { background: rgba(245,158,11,0.16); color: #fbbf24; }
    .b-yellow .dot { background: #f59e0b; }

    table { width: 100%; border-collapse: collapse; font-size: 0.88rem; }
    th, td { border-bottom: 1px solid var(--border); padding: 10px 8px; text-align: left; }
    th { color: var(--muted); font-weight: 600; font-size: 0.82rem; }
    tr:last-child td { border-bottom: none; }

    details {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: var(--radius);
      padding: 14px 20px;
    }
    summary {
      cursor: pointer;
      font-weight: 600;
      color: var(--text);
      font-size: 0.94rem;
      user-select: none;
    }
    .details-body { margin-top: 14px; display: flex; flex-direction: column; gap: 12px; }

    .toast {
      position: fixed;
      bottom: 22px;
      right: 22px;
      background: #1e293b;
      border: 1px solid var(--accent);
      color: #fff;
      padding: 9px 15px;
      border-radius: 10px;
      font-size: 0.86rem;
      box-shadow: 0 8px 24px rgba(0,0,0,0.45);
      opacity: 0;
      pointer-events: none;
      transition: opacity 0.2s ease;
    }
    .toast.show { opacity: 1; }
  </style>
</head>
<body>
  <div class="container">
    <header class="hero">
      <div class="brand">
        <img src="/assets/logo.png" alt="phoneTyping" />
        <div>
          <h1>phoneTyping 電腦端控制台</h1>
          <p id="subTitle">僅限本機 127.0.0.1 存取・安全 WSS 指紋釘選服務</p>
        </div>
      </div>
      <div class="segmented" role="group" aria-label="連線模式">
        <button id="btnDual" class="seg-btn">USB + Wi-Fi 雙通道</button>
        <button id="btnUSBOnly" class="seg-btn">僅 USB 有線</button>
      </div>
    </header>

    <div id="injectWarn" class="alert-warn"></div>

    <div class="main-grid">
      <section class="card qr-panel">
        <h2><span>掃碼配對手機</span><span id="modePill"></span></h2>
        <div class="qr-frame"><img id="qrImg" src="/api/qr.png" alt="配對 QR Code" /></div>
        <p class="qr-hint">打開手機 <strong>phoneTyping</strong> App 掃描此 QR Code 即可完成配對；日後若 Wi-Fi 浮動 IP 變動會自動重連，免重掃。</p>
        <div class="qr-actions">
          <button id="btnRotate" class="btn">重新產生配對碼</button>
          <button id="btnCopyToken" class="btn">複製配對碼</button>
        </div>
      </section>

      <section class="card">
        <h2><span>即時連線狀態</span><button id="btnRefreshADB" class="btn btn-sm">重整 USB</button></h2>
        <div class="stat-grid">
          <div class="stat-tile">
            <span class="stat-label">USB 有線轉發（ADB）</span>
            <div id="adbStatus" class="stat-val">偵測中...</div>
          </div>
          <div class="stat-tile">
            <span class="stat-label">線上已認證手機</span>
            <div id="activeClients" class="stat-val">等待連線</div>
          </div>
        </div>
        <div class="kv-list">
          <div class="kv-row">
            <div class="kv-head">
              <span class="label">區域網位址（已排除虛擬網卡）</span>
              <button id="btnCopyIP" class="btn btn-sm">複製 IP</button>
            </div>
            <code id="ipList">-</code>
          </div>
          <div class="kv-row">
            <div class="kv-head">
              <span class="label">電腦名稱 / Device ID</span>
            </div>
            <code id="pcInfo">-</code>
          </div>
          <div class="kv-row">
            <div class="kv-head">
              <span class="label">WSS 憑證指紋摘要（SHA-256）</span>
              <button id="btnCopyFp" class="btn btn-sm">複製完整指紋</button>
            </div>
            <code id="certFpShort">-</code>
          </div>
        </div>
      </section>
    </div>

    <section class="card">
      <h2><span>已信任裝置管理</span></h2>
      <table>
        <thead>
          <tr><th>裝置名稱</th><th>Client ID</th><th>最後通道</th><th>最後連線</th><th>操作</th></tr>
        </thead>
        <tbody id="trustedBody">
          <tr><td colspan="5" style="color: var(--muted);">尚無已配對裝置</td></tr>
        </tbody>
      </table>
    </section>

    <details>
      <summary>進階資訊與 Windows 防火牆設定（僅私人網路）</summary>
      <div class="details-body">
        <div>
          <div class="label" style="margin-bottom:4px;">完整配對 Token</div>
          <code id="pairToken">-</code>
        </div>
        <div>
          <div class="label" style="margin-bottom:4px;">完整憑證 SHA-256 指紋</div>
          <code id="certFp">-</code>
        </div>
        <div>
          <div class="kv-head">
            <span class="label">Windows 私人網路防火牆放行指令（以系統管理員 PowerShell 執行）</span>
            <button id="btnCopyFw" class="btn btn-sm">複製指令</button>
          </div>
          <code id="fwCmd"></code>
        </div>
      </div>
    </details>
  </div>

  <div id="toast" class="toast"></div>

  <script>
    const UI_HEADERS = {
      'Content-Type': 'application/json',
      'X-PhoneTyping-UI': '1'
    };

    let latestPairing = null;
    let latestFwCmd = '';
    let toastTimer = null;

    function showToast(msg) {
      const el = document.getElementById('toast');
      el.textContent = msg;
      el.classList.add('show');
      clearTimeout(toastTimer);
      toastTimer = setTimeout(() => el.classList.remove('show'), 2200);
    }

    async function copyText(val, label) {
      if (!val) return;
      try {
        await navigator.clipboard.writeText(val);
        showToast('已複製 ' + label);
      } catch (_) {
        showToast('瀏覽器拒絕存取剪貼簿，請手動選取複製');
      }
    }

    function createBadge(text, cls) {
      const span = document.createElement('span');
      span.className = 'badge ' + cls;
      const dot = document.createElement('span');
      dot.className = 'dot';
      span.appendChild(dot);
      span.appendChild(document.createTextNode(text));
      return span;
    }

    async function loadStatus() {
      const res = await fetch('/api/status');
      const data = await res.json();
      const p = data.pairing;
      latestPairing = p;

      const warnBox = document.getElementById('injectWarn');
      if (data.last_inject_error) {
        warnBox.style.display = 'block';
        warnBox.textContent = '輸入注入警告（可能因前景視窗為系統管理員權限受 Windows UIPI 限制）：' + data.last_inject_error;
      } else {
        warnBox.style.display = 'none';
      }

      const btnDual = document.getElementById('btnDual');
      const btnUSB = document.getElementById('btnUSBOnly');
      const modePill = document.getElementById('modePill');
      modePill.replaceChildren();
      if (data.usb_only) {
        btnDual.classList.remove('active');
        btnUSB.classList.add('active');
        modePill.appendChild(createBadge('僅 USB', 'b-yellow'));
      } else {
        btnDual.classList.add('active');
        btnUSB.classList.remove('active');
        modePill.appendChild(createBadge('雙通道', 'b-green'));
      }

      document.getElementById('pcInfo').textContent = p.pc_name + ' / ' + p.device_id;
      document.getElementById('ipList').textContent = (p.ips.length ? p.ips.join(', ') : '未偵測到區域網 IP') + ' : ' + p.port;
      document.getElementById('certFp').textContent = p.cert_sha256;
      document.getElementById('certFpShort').textContent =
        p.cert_sha256.length > 24 ? (p.cert_sha256.slice(0, 12) + ' ... ' + p.cert_sha256.slice(-12)) : p.cert_sha256;
      document.getElementById('pairToken').textContent = p.token;

      const discPort = data.discovery_port || 17891;
      latestFwCmd =
        'New-NetFirewallRule -DisplayName "phoneTyping WSS" -Direction Inbound -Protocol TCP -LocalPort ' + p.port +
        ' -Profile Private -Action Allow; New-NetFirewallRule -DisplayName "phoneTyping Discovery" -Direction Inbound -Protocol UDP -LocalPort ' + discPort +
        ' -Profile Private -Action Allow';
      document.getElementById('fwCmd').textContent = latestFwCmd;

      const adb = data.adb || {};
      const rev = (adb.reversed_serials || []);
      const adbContainer = document.getElementById('adbStatus');
      adbContainer.replaceChildren();
      if (!adb.available) {
        adbContainer.appendChild(createBadge('未找到 adb.exe', 'b-yellow'));
      } else if (rev.length > 0) {
        adbContainer.appendChild(createBadge('已就緒（' + rev.join(', ') + '）', 'b-green'));
      } else {
        adbContainer.appendChild(createBadge('等待手機插線', 'b-blue'));
      }

      const active = data.active_clients || [];
      const activeEl = document.getElementById('activeClients');
      activeEl.replaceChildren();
      if (active.length === 0) {
        activeEl.appendChild(createBadge('等待連線', 'b-blue'));
      } else {
        for (const c of active) {
          activeEl.appendChild(createBadge(c.client_name + ' · ' + String(c.channel || '').toUpperCase(), 'b-green'));
        }
      }

      const trusted = data.trusted_devices || [];
      const tbody = document.getElementById('trustedBody');
      tbody.replaceChildren();
      if (trusted.length === 0) {
        const tr = document.createElement('tr');
        const td = document.createElement('td');
        td.colSpan = 5;
        td.style.color = 'var(--muted)';
        td.textContent = '尚無已配對裝置';
        tr.appendChild(td);
        tbody.appendChild(tr);
      } else {
        for (const d of trusted) {
          const tr = document.createElement('tr');

          const tdName = document.createElement('td');
          tdName.textContent = d.client_name || '';
          tr.appendChild(tdName);

          const tdID = document.createElement('td');
          const codeEl = document.createElement('code');
          codeEl.textContent = d.client_id || '';
          tdID.appendChild(codeEl);
          tr.appendChild(tdID);

          const tdChan = document.createElement('td');
          tdChan.textContent = String(d.last_channel || '-').toUpperCase();
          tr.appendChild(tdChan);

          const tdSeen = document.createElement('td');
          tdSeen.textContent = d.last_seen_at ? String(d.last_seen_at).replace('T', ' ').replace('Z', '') : '-';
          tr.appendChild(tdSeen);

          const tdAct = document.createElement('td');
          const btn = document.createElement('button');
          btn.className = 'btn btn-sm btn-danger';
          btn.textContent = '撤銷授權';
          btn.addEventListener('click', () => revokeDevice(d.client_id));
          tdAct.appendChild(btn);
          tr.appendChild(tdAct);

          tbody.appendChild(tr);
        }
      }
    }

    async function postJSON(url, body) {
      const opts = { method: 'POST', headers: UI_HEADERS };
      if (body !== undefined) {
        opts.body = JSON.stringify(body);
      }
      const res = await fetch(url, opts);
      if (!res.ok) {
        const text = await res.text();
        throw new Error(text || ('HTTP ' + res.status));
      }
      return res;
    }

    async function setMode(usbOnly) {
      try {
        await postJSON('/api/mode', {usb_only: usbOnly});
        showToast(usbOnly ? '已切換為僅 USB 模式' : '已切換為 USB + Wi-Fi 雙通道');
        await loadStatus();
      } catch (err) {
        showToast('切換模式失敗：' + err.message);
      }
    }

    async function rotateToken() {
      try {
        await postJSON('/api/token/rotate');
        document.getElementById('qrImg').src = '/api/qr.png?t=' + Date.now();
        showToast('已產生全新配對碼與 QR Code');
        await loadStatus();
      } catch (err) {
        showToast('重新產生配對碼失敗：' + err.message);
      }
    }

    async function revokeDevice(clientID) {
      try {
        await postJSON('/api/devices/revoke', {client_id: clientID});
        document.getElementById('qrImg').src = '/api/qr.png?t=' + Date.now();
        showToast('已撤銷裝置授權');
        await loadStatus();
      } catch (err) {
        showToast('撤銷裝置失敗：' + err.message);
      }
    }

    async function refreshADB() {
      try {
        await postJSON('/api/adb/refresh');
        showToast('已觸發 USB 裝置重新偵測');
        setTimeout(loadStatus, 600);
      } catch (err) {
        showToast('重新偵測失敗：' + err.message);
      }
    }

    document.getElementById('btnRotate').addEventListener('click', rotateToken);
    document.getElementById('btnDual').addEventListener('click', () => setMode(false));
    document.getElementById('btnUSBOnly').addEventListener('click', () => setMode(true));
    document.getElementById('btnRefreshADB').addEventListener('click', refreshADB);
    document.getElementById('btnCopyToken').addEventListener('click', () => latestPairing && copyText(latestPairing.token, '配對碼'));
    document.getElementById('btnCopyFp').addEventListener('click', () => latestPairing && copyText(latestPairing.cert_sha256, '完整憑證指紋'));
    document.getElementById('btnCopyIP').addEventListener('click', () => latestPairing && copyText((latestPairing.ips || []).join(', '), '區域網 IP'));
    document.getElementById('btnCopyFw').addEventListener('click', () => copyText(latestFwCmd, '防火牆指令'));

    loadStatus();
    setInterval(loadStatus, 3000);
  </script>
</body>
</html>`
