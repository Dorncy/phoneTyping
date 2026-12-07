package server

import (
	"context"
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
	_, _ = w.Write([]byte(localUIHTML))
}

const localUIHTML = `<!DOCTYPE html>
<html lang="zh-Hant">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>phoneTyping — 配對與狀態控制台</title>
  <style>
    :root {
      --bg: #0d1117;
      --surface: #161b22;
      --surface-alt: #1c222b;
      --border: #30363d;
      --text: #e6edf3;
      --muted: #9da7b3;
      --accent: #58a6ff;
      --green: #3fb950;
      --yellow: #d29922;
      --red: #f85149;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: 28px 18px 56px;
      background: var(--bg);
      color: var(--text);
      font-family: "Segoe UI", "Microsoft JhengHei", sans-serif;
      line-height: 1.6;
      text-align: left;
    }
    .container { max-width: 920px; margin: 0 auto; }
    .card {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 22px 24px;
      margin-bottom: 18px;
    }
    .alert-warn {
      background: rgba(248,81,73,0.14);
      border: 1px solid var(--red);
      border-radius: 8px;
      padding: 12px 16px;
      margin-bottom: 16px;
      color: #ffb4ae;
      display: none;
    }
    h1 { margin: 0 0 6px; font-size: 1.55rem; color: #fff; }
    h2 { margin: 0 0 12px; font-size: 1.15rem; color: #fff; border-bottom: 1px solid var(--border); padding-bottom: 8px; }
    .grid { display: grid; grid-template-columns: 300px 1fr; gap: 20px; align-items: start; }
    @media (max-width: 760px) { .grid { grid-template-columns: 1fr; } }
    .qr-box {
      background: #fff;
      padding: 12px;
      border-radius: 10px;
      display: inline-block;
    }
    .qr-box img { display: block; width: 260px; height: 260px; }
    code {
      background: #0b0f14;
      border: 1px solid var(--border);
      border-radius: 5px;
      padding: 2px 6px;
      font-family: Consolas, monospace;
      font-size: 0.88rem;
      color: #79c0ff;
      word-break: break-all;
    }
    .row { margin-bottom: 10px; }
    .label { color: var(--muted); font-size: 0.88rem; display: block; }
    .btn {
      background: #21262d;
      color: var(--text);
      border: 1px solid var(--border);
      border-radius: 6px;
      padding: 7px 14px;
      cursor: pointer;
      font-size: 0.9rem;
      margin-right: 8px;
      margin-top: 6px;
    }
    .btn:hover { border-color: var(--accent); color: #fff; }
    .btn-primary { background: #1f6feb; border-color: #388bfd; color: #fff; }
    .btn-danger { background: rgba(248,81,73,0.16); border-color: var(--red); color: #ff938b; }
    .badge {
      display: inline-block;
      padding: 2px 9px;
      border-radius: 999px;
      font-size: 0.8rem;
      font-weight: 600;
      margin-right: 6px;
    }
    .b-green { background: rgba(63,185,80,0.18); color: var(--green); }
    .b-blue { background: rgba(88,166,255,0.18); color: var(--accent); }
    .b-yellow { background: rgba(210,153,34,0.2); color: var(--yellow); }
    table { width: 100%; border-collapse: collapse; font-size: 0.9rem; }
    th, td { border: 1px solid var(--border); padding: 8px 10px; text-align: left; }
    th { background: var(--surface-alt); }
  </style>
</head>
<body>
  <div class="container">
    <div class="card">
      <h1>phoneTyping 電腦端控制台</h1>
      <p style="color: var(--muted); margin: 0;">本頁僅綁定 <code>127.0.0.1</code> 本機存取。手機端掃描下方 QR Code 即可完成安全配對（支援浮動 IP 憑證釘選與 USB 自動連線）。</p>
    </div>

    <div id="injectWarn" class="alert-warn"></div>

    <div class="card">
      <h2>配對 QR Code 與連線模式</h2>
      <div class="grid">
        <div>
          <div class="qr-box"><img id="qrImg" src="/api/qr.png" alt="配對 QR Code" /></div>
          <div style="margin-top: 10px;">
            <button id="btnRotate" class="btn">重新產生配對碼</button>
          </div>
        </div>
        <div>
          <div class="row">
            <span class="label">目前連線模式</span>
            <span id="modeBadge" class="badge b-blue">載入中...</span>
            <div>
              <button id="btnDual" class="btn btn-primary">雙通道模式（USB + Wi-Fi）</button>
              <button id="btnUSBOnly" class="btn">僅 USB 有線模式</button>
            </div>
          </div>
          <div class="row">
            <span class="label">電腦名稱 / Device ID</span>
            <code id="pcInfo">-</code>
          </div>
          <div class="row">
            <span class="label">區域網 IPv4 與埠號（已過濾虛擬網卡）</span>
            <code id="ipList">-</code>
          </div>
          <div class="row">
            <span class="label">WSS 憑證 SHA-256 指紋</span>
            <code id="certFp">-</code>
          </div>
          <div class="row">
            <span class="label">目前配對 Token</span>
            <code id="pairToken">-</code>
          </div>
        </div>
      </div>
    </div>

    <div class="card">
      <h2>USB (ADB) 與目前連線狀態</h2>
      <div class="row">
        <span class="label">ADB 偵測狀態</span>
        <span id="adbStatus">載入中...</span>
        <button id="btnRefreshADB" class="btn">立即重新偵測 USB</button>
      </div>
      <div class="row">
        <span class="label">線上已認證手機</span>
        <div id="activeClients">目前無連線裝置</div>
      </div>
    </div>

    <div class="card">
      <h2>已信任裝置管理</h2>
      <table>
        <thead>
          <tr><th>裝置名稱</th><th>Client ID</th><th>最後通道</th><th>最後連線時間</th><th>操作</th></tr>
        </thead>
        <tbody id="trustedBody">
          <tr><td colspan="5">尚無已配對裝置</td></tr>
        </tbody>
      </table>
    </div>

    <div class="card">
      <h2>Windows 防火牆（僅私人網路放行 Wi-Fi）</h2>
      <p style="color: var(--muted); margin-top: 0;">若區域網 Wi-Fi 無法連線，請以系統管理員身分在 PowerShell 執行以下指令（僅開放私人網路）：</p>
      <code id="fwCmd"></code>
    </div>
  </div>

  <script>
    const UI_HEADERS = {
      'Content-Type': 'application/json',
      'X-PhoneTyping-UI': '1'
    };

    function createBadge(text, cls) {
      const span = document.createElement('span');
      span.className = 'badge ' + cls;
      span.textContent = text;
      return span;
    }

    async function loadStatus() {
      const res = await fetch('/api/status');
      const data = await res.json();
      const p = data.pairing;

      const warnBox = document.getElementById('injectWarn');
      if (data.last_inject_error) {
        warnBox.style.display = 'block';
        warnBox.textContent = '輸入注入警告（可能因前景視窗為系統管理員權限受 Windows UIPI 限制）：' + data.last_inject_error;
      } else {
        warnBox.style.display = 'none';
      }

      const modeBadge = document.getElementById('modeBadge');
      if (data.usb_only) {
        modeBadge.className = 'badge b-yellow';
        modeBadge.textContent = '僅 USB 模式（僅監聽 127.0.0.1）';
      } else {
        modeBadge.className = 'badge b-green';
        modeBadge.textContent = '雙通道模式（USB + 區域網 Wi-Fi）';
      }

      document.getElementById('pcInfo').textContent = p.pc_name + ' / ' + p.device_id;
      document.getElementById('ipList').textContent = (p.ips.length ? p.ips.join(', ') : '未偵測到區域網 IP') + ' : ' + p.port;
      document.getElementById('certFp').textContent = p.cert_sha256;
      document.getElementById('pairToken').textContent = p.token;

      const discPort = data.discovery_port || 17891;
      document.getElementById('fwCmd').textContent =
        'New-NetFirewallRule -DisplayName "phoneTyping WSS" -Direction Inbound -Protocol TCP -LocalPort ' + p.port +
        ' -Profile Private -Action Allow; New-NetFirewallRule -DisplayName "phoneTyping Discovery" -Direction Inbound -Protocol UDP -LocalPort ' + discPort +
        ' -Profile Private -Action Allow';

      const adb = data.adb || {};
      const rev = (adb.reversed_serials || []);
      const adbContainer = document.getElementById('adbStatus');
      adbContainer.replaceChildren();
      if (!adb.available) {
        adbContainer.appendChild(createBadge('未找到 adb.exe', 'b-yellow'));
      } else if (rev.length > 0) {
        adbContainer.appendChild(createBadge('USB 轉發已就緒：' + rev.join(', '), 'b-green'));
      } else {
        adbContainer.appendChild(createBadge('ADB 就緒，等待手機插線', 'b-blue'));
      }

      const active = data.active_clients || [];
      const activeEl = document.getElementById('activeClients');
      activeEl.replaceChildren();
      if (active.length === 0) {
        activeEl.textContent = '目前無連線裝置';
      } else {
        for (const c of active) {
          activeEl.appendChild(createBadge(c.client_name + ' (' + String(c.channel || '').toUpperCase() + ')', 'b-green'));
        }
      }

      const trusted = data.trusted_devices || [];
      const tbody = document.getElementById('trustedBody');
      tbody.replaceChildren();
      if (trusted.length === 0) {
        const tr = document.createElement('tr');
        const td = document.createElement('td');
        td.colSpan = 5;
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
          tdSeen.textContent = d.last_seen_at || '-';
          tr.appendChild(tdSeen);

          const tdAct = document.createElement('td');
          const btn = document.createElement('button');
          btn.className = 'btn btn-danger';
          btn.textContent = '撤銷授權';
          btn.addEventListener('click', () => revokeDevice(d.client_id));
          tdAct.appendChild(btn);
          tr.appendChild(tdAct);

          tbody.appendChild(tr);
        }
      }
    }

    async function setMode(usbOnly) {
      await fetch('/api/mode', {
        method: 'POST',
        headers: UI_HEADERS,
        body: JSON.stringify({usb_only: usbOnly})
      });
      await loadStatus();
    }

    async function rotateToken() {
      await fetch('/api/token/rotate', {method: 'POST', headers: UI_HEADERS});
      document.getElementById('qrImg').src = '/api/qr.png?t=' + Date.now();
      await loadStatus();
    }

    async function revokeDevice(clientID) {
      await fetch('/api/devices/revoke', {
        method: 'POST',
        headers: UI_HEADERS,
        body: JSON.stringify({client_id: clientID})
      });
      document.getElementById('qrImg').src = '/api/qr.png?t=' + Date.now();
      await loadStatus();
    }

    async function refreshADB() {
      await fetch('/api/adb/refresh', {method: 'POST', headers: UI_HEADERS});
      setTimeout(loadStatus, 600);
    }

    document.getElementById('btnRotate').addEventListener('click', rotateToken);
    document.getElementById('btnDual').addEventListener('click', () => setMode(false));
    document.getElementById('btnUSBOnly').addEventListener('click', () => setMode(true));
    document.getElementById('btnRefreshADB').addEventListener('click', refreshADB);

    loadStatus();
    setInterval(loadStatus, 3000);
  </script>
</body>
</html>`
