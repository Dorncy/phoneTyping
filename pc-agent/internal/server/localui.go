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
	"sync"
	"time"

	qrcode "github.com/skip2/go-qrcode"

	"phonetyping/pc-agent/internal/adb"
	"phonetyping/pc-agent/internal/auth"
	"phonetyping/pc-agent/internal/discovery"
	"phonetyping/pc-agent/internal/protocol"
	"phonetyping/pc-agent/internal/updater"
	"phonetyping/pc-agent/internal/version"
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
 * UpdateController provides cached and on-demand release update checks to the local UI.
 */
type UpdateController interface {
	Status() updater.Status
	CheckNow(ctx context.Context) (updater.Status, error)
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
	updMu         sync.RWMutex
	upd           UpdateController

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
 * SetUpdater attaches an UpdateController to serve /api/update endpoints.
 */
func (u *LocalUIServer) SetUpdater(upd UpdateController) {
	u.updMu.Lock()
	u.upd = upd
	u.updMu.Unlock()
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
	mux.HandleFunc("/api/update", u.handleUpdateStatus)
	mux.HandleFunc("/api/update/check", u.handleUpdateCheck)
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
		"server_version":    version.Version,
		"usb_only":          usbOnly,
		"discovery_port":    u.discoveryPort,
		"pairing":           pairing,
		"active_clients":    u.wss.ActiveClients(),
		"trusted_devices":   u.authMgr.ListTrustedDevices(),
		"adb":               adbSnap,
		"last_inject_error": u.wss.LastInjectError(),
		"update":            u.currentUpdateStatus(),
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

func (u *LocalUIServer) currentUpdateStatus() updater.Status {
	u.updMu.RLock()
	upd := u.upd
	u.updMu.RUnlock()
	if upd != nil {
		return upd.Status()
	}
	return updater.Status{
		CurrentVersion: version.Version,
		ReleaseURL:     version.ReleasesPageURL,
	}
}

func (u *LocalUIServer) handleUpdateStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(u.currentUpdateStatus())
}

func (u *LocalUIServer) handleUpdateCheck(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	u.updMu.RLock()
	upd := u.upd
	u.updMu.RUnlock()
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	if upd == nil {
		_ = json.NewEncoder(w).Encode(u.currentUpdateStatus())
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()
	st, _ := upd.CheckNow(ctx)
	_ = json.NewEncoder(w).Encode(st)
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
<html lang="zh-Hant" data-theme="light">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>phoneTyping — 電腦端控制台</title>
  <link rel="icon" href="/favicon.ico" />
  <script>
    (function() {
      try {
        var saved = localStorage.getItem('phoneTyping_theme');
        document.documentElement.dataset.theme = (saved === 'dark') ? 'dark' : 'light';
      } catch (_) {
        document.documentElement.dataset.theme = 'light';
      }
    })();
  </script>
  <style>
    :root,
    :root[data-theme="light"] {
      --bg: #f5f0e6;
      --bg-glow-1: rgba(181, 101, 52, 0.08);
      --bg-glow-2: rgba(217, 178, 130, 0.16);
      --surface: #fdfbf7;
      --surface-alt: #efe9dc;
      --hero-bg: linear-gradient(135deg, #fdfbf7, #f8f3e9);
      --border: #ddd3c0;
      --text: #2b2620;
      --heading: #2b2620;
      --muted: #70665b;
      --accent: #b56534;
      --seg-active-bg: linear-gradient(135deg, #c2723f, #9e5327);
      --seg-active-shadow: rgba(158, 83, 39, 0.24);
      --code-bg: #fbf8f2;
      --code-border: #ddd3c0;
      --code-text: #7d441f;
      --card-shadow: 0 6px 20px rgba(74, 57, 36, 0.06);
      --qr-shadow: 0 6px 18px rgba(74, 57, 36, 0.09);
      --btn-bg: #fdfbf7;
      --btn-hover-text: #2b2620;
      --b-green-bg: rgba(43, 122, 84, 0.13);
      --b-green-text: #2b7a54;
      --b-green-dot: #2b7a54;
      --b-blue-bg: rgba(47, 107, 138, 0.13);
      --b-blue-text: #2f6b8a;
      --b-blue-dot: #2f6b8a;
      --b-yellow-bg: rgba(183, 121, 31, 0.15);
      --b-yellow-text: #975a16;
      --b-yellow-dot: #b7791f;
      --danger-bg: rgba(194, 65, 81, 0.10);
      --danger-border: rgba(194, 65, 81, 0.45);
      --danger-text: #b83243;
      --warn-bg: rgba(194, 65, 81, 0.10);
      --warn-border: rgba(194, 65, 81, 0.50);
      --warn-text: #9f2535;
      --toast-bg: #2b2620;
      --toast-text: #fdfbf7;
      --red: #c24151;
      --radius: 14px;
    }
    :root[data-theme="dark"] {
      --bg: #0b0f17;
      --bg-glow-1: rgba(56, 189, 248, 0.12);
      --bg-glow-2: rgba(99, 102, 241, 0.14);
      --surface: #131a26;
      --surface-alt: #1a2333;
      --hero-bg: linear-gradient(135deg, rgba(19,26,38,0.96), rgba(26,35,51,0.92));
      --border: #263247;
      --text: #e6edf3;
      --heading: #ffffff;
      --muted: #94a3b8;
      --accent: #38bdf8;
      --seg-active-bg: linear-gradient(135deg, #0284c7, #4f46e5);
      --seg-active-shadow: rgba(56, 189, 248, 0.25);
      --code-bg: #090d14;
      --code-border: rgba(38, 50, 71, 0.9);
      --code-text: #7dd3fc;
      --card-shadow: 0 12px 32px rgba(0, 0, 0, 0.32);
      --qr-shadow: 0 10px 26px rgba(0, 0, 0, 0.45);
      --btn-bg: #1a2333;
      --btn-hover-text: #ffffff;
      --b-green-bg: rgba(34, 197, 94, 0.15);
      --b-green-text: #4ade80;
      --b-green-dot: #22c55e;
      --b-blue-bg: rgba(56, 189, 248, 0.15);
      --b-blue-text: #7dd3fc;
      --b-blue-dot: #38bdf8;
      --b-yellow-bg: rgba(245, 158, 11, 0.16);
      --b-yellow-text: #fbbf24;
      --b-yellow-dot: #f59e0b;
      --danger-bg: rgba(244, 63, 94, 0.14);
      --danger-border: rgba(244, 63, 94, 0.55);
      --danger-text: #fda4af;
      --warn-bg: rgba(244, 63, 94, 0.14);
      --warn-border: rgba(244, 63, 94, 0.60);
      --warn-text: #fda4af;
      --toast-bg: #1e293b;
      --toast-text: #ffffff;
      --red: #f43f5e;
      --radius: 14px;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: 28px 18px 56px;
      background:
        radial-gradient(640px 360px at 14% 0%, var(--bg-glow-1), transparent 60%),
        radial-gradient(560px 340px at 88% 6%, var(--bg-glow-2), transparent 60%),
        var(--bg);
      color: var(--text);
      font-family: "Segoe UI", "Microsoft JhengHei", -apple-system, sans-serif;
      line-height: 1.6;
      text-align: left;
      transition: background-color 0.2s ease, color 0.2s ease;
    }
    .container { max-width: 940px; margin: 0 auto; }

    .hero {
      display: flex;
      justify-content: space-between;
      align-items: center;
      flex-wrap: wrap;
      gap: 14px;
      background: var(--hero-bg);
      border: 1px solid var(--border);
      border-radius: var(--radius);
      padding: 18px 22px;
      margin-bottom: 18px;
      box-shadow: var(--card-shadow);
    }
    .brand { display: flex; align-items: center; gap: 14px; }
    .brand img {
      width: 44px;
      height: 44px;
      border-radius: 11px;
      box-shadow: 0 4px 14px rgba(0,0,0,0.18);
    }
    .brand h1 { margin: 0; font-size: 1.38rem; color: var(--heading); letter-spacing: 0.2px; }
    .brand p { margin: 2px 0 0; font-size: 0.86rem; color: var(--muted); }
    .hero-controls { display: flex; align-items: center; flex-wrap: wrap; gap: 10px; }

    .theme-btn {
      background: var(--surface-alt);
      color: var(--text);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 8px 13px;
      font-size: 0.86rem;
      font-weight: 600;
      cursor: pointer;
      transition: border-color 0.15s ease, color 0.15s ease;
    }
    .theme-btn:hover { border-color: var(--accent); color: var(--heading); }

    .segmented {
      display: inline-flex;
      background: var(--surface-alt);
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
    .seg-btn:hover { color: var(--heading); }
    .seg-btn.active {
      background: var(--seg-active-bg);
      color: #fffdf9;
      box-shadow: 0 2px 10px var(--seg-active-shadow);
    }

    .alert-warn {
      background: var(--warn-bg);
      border: 1px solid var(--warn-border);
      border-radius: 10px;
      padding: 12px 16px;
      margin-bottom: 16px;
      color: var(--warn-text);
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
      box-shadow: var(--card-shadow);
    }
    .main-grid .card { margin-bottom: 0; }

    h2 {
      margin: 0 0 14px;
      font-size: 1.05rem;
      color: var(--heading);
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
      border: 1px solid var(--border);
      box-shadow: var(--qr-shadow);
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
    .stat-val { font-size: 0.94rem; font-weight: 600; color: var(--heading); }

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
      background: var(--code-bg);
      border: 1px solid var(--code-border);
      border-radius: 6px;
      padding: 2px 7px;
      font-family: "Cascadia Code", Consolas, monospace;
      font-size: 0.84rem;
      color: var(--code-text);
      word-break: break-all;
      display: inline-block;
    }

    .btn {
      background: var(--btn-bg);
      color: var(--text);
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 7px 12px;
      cursor: pointer;
      font-size: 0.85rem;
      font-weight: 600;
      transition: border-color 0.15s ease, background 0.15s ease;
    }
    .btn:hover { border-color: var(--accent); color: var(--btn-hover-text); }
    .btn-sm { padding: 4px 9px; font-size: 0.78rem; }
    .btn-danger {
      background: var(--danger-bg);
      border-color: var(--danger-border);
      color: var(--danger-text);
    }
    .btn-danger:hover { border-color: var(--red); color: var(--red); }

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
    .b-green { background: var(--b-green-bg); color: var(--b-green-text); }
    .b-green .dot { background: var(--b-green-dot); }
    .b-blue { background: var(--b-blue-bg); color: var(--b-blue-text); }
    .b-blue .dot { background: var(--b-blue-dot); }
    .b-yellow { background: var(--b-yellow-bg); color: var(--b-yellow-text); }
    .b-yellow .dot { background: var(--b-yellow-dot); }

    table { width: 100%; border-collapse: collapse; font-size: 0.88rem; }
    th, td { border-bottom: 1px solid var(--border); padding: 10px 8px; text-align: left; }
    th { color: var(--muted); font-weight: 600; font-size: 0.82rem; }
    tr:last-child td { border-bottom: none; }

    details {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: var(--radius);
      padding: 14px 20px;
      box-shadow: var(--card-shadow);
    }
    summary {
      cursor: pointer;
      font-weight: 600;
      color: var(--heading);
      font-size: 0.94rem;
      user-select: none;
    }
    .details-body { margin-top: 14px; display: flex; flex-direction: column; gap: 12px; }

    .toast {
      position: fixed;
      bottom: 22px;
      right: 22px;
      background: var(--toast-bg);
      border: 1px solid var(--accent);
      color: var(--toast-text);
      padding: 9px 15px;
      border-radius: 10px;
      font-size: 0.86rem;
      box-shadow: 0 8px 24px rgba(0,0,0,0.28);
      opacity: 0;
      pointer-events: none;
      transition: opacity 0.2s ease;
    }
    .toast.show { opacity: 1; }

    .update-banner {
      display: none;
      background: var(--surface);
      border: 1px solid var(--accent);
      border-radius: var(--radius);
      padding: 16px 20px;
      box-shadow: var(--card-shadow);
      gap: 12px;
      flex-direction: column;
    }
    .update-banner.show { display: flex; }
    .update-banner-head {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      flex-wrap: wrap;
    }
    .update-banner-title {
      font-weight: 700;
      color: var(--heading);
      font-size: 0.96rem;
    }
    .update-notes {
      margin: 0;
      color: var(--muted);
      font-size: 0.85rem;
      white-space: pre-wrap;
      max-height: 120px;
      overflow-y: auto;
      background: var(--surface-alt);
      border-radius: 8px;
      padding: 8px 12px;
    }
    .update-actions {
      display: flex;
      gap: 8px;
      align-items: center;
      flex-wrap: wrap;
    }
    .btn-accent {
      background: var(--accent);
      border-color: var(--accent);
      color: #ffffff;
      text-decoration: none;
      display: inline-flex;
      align-items: center;
    }
    .btn-accent:hover {
      opacity: 0.92;
    }
    .update-row {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      flex-wrap: wrap;
    }
    .update-meta {
      font-size: 0.88rem;
      color: var(--muted);
    }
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
      <div class="hero-controls">
        <button id="btnTheme" class="theme-btn" type="button" title="切換淺色（米色）與深色模式">切換深色模式</button>
        <div class="segmented" role="group" aria-label="連線模式">
          <button id="btnDual" class="seg-btn">USB + Wi-Fi 雙通道</button>
          <button id="btnUSBOnly" class="seg-btn">僅 USB 有線</button>
        </div>
      </div>
    </header>

    <div id="injectWarn" class="alert-warn"></div>

    <section id="updateBanner" class="update-banner" aria-live="polite">
      <div class="update-banner-head">
        <div id="updateBannerTitle" class="update-banner-title">發現新版本</div>
        <div class="update-actions">
          <a id="updateReleaseLink" class="btn btn-sm btn-accent" href="https://github.com/Dorncy/phoneTyping/releases" target="_blank" rel="noopener noreferrer">前往下載新版</a>
        </div>
      </div>
      <pre id="updateNotes" class="update-notes"></pre>
    </section>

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

    <section class="card">
      <h2><span>軟體版本與更新</span><button id="btnCheckUpdate" class="btn btn-sm" type="button">檢查更新</button></h2>
      <div class="update-row">
        <div id="updateSummary" class="update-meta">目前版本：載入中...</div>
        <a id="updateFooterLink" class="btn btn-sm" href="https://github.com/Dorncy/phoneTyping/releases" target="_blank" rel="noopener noreferrer">檢視 GitHub Releases</a>
      </div>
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

    function isTrustedGitHubUrl(raw) {
      if (!raw || typeof raw !== 'string') return false;
      try {
        const u = new URL(raw);
        if (u.protocol !== 'https:') return false;
        if (u.username || u.password) return false;
        if (u.port && u.port !== '443') return false;
        const h = u.hostname.toLowerCase();
        if (h !== 'github.com') return false;
        return /^\/Dorncy\/phoneTyping\/releases(\/tag\/[0-9A-Za-z._-]+)?$/.test(u.pathname);
      } catch (_) {
        return false;
      }
    }

    function formatUpdateErrorZh(rawErr) {
      const code = String(rawErr || '');
      if (code.includes('unexpected_http_status_403') || code.includes('unexpected_http_status_429')) {
        return 'GitHub API 存取次數已達上限，請稍後再試';
      }
      if (code.includes('request_failed') || code.includes('timeout') || code.includes('deadline')) {
        return '無法連線至 GitHub 更新伺服器，請確認網路狀態';
      }
      if (code.includes('disallowed_redirect')) {
        return '已阻擋不受信任的重導向來源';
      }
      if (code.includes('no_published_release')) {
        return '目前尚未發佈正式版本';
      }
      return '檢查更新時發生異常，請稍後再試';
    }

    function renderUpdateStatus(upd, serverVersion) {
      const curVer = (upd && upd.current_version) || serverVersion || '';
      const subTitle = document.getElementById('subTitle');
      if (curVer) {
        subTitle.textContent = '版本 v' + curVer + '・僅限本機 127.0.0.1 存取・安全 WSS 指紋釘選服務';
      }

      const banner = document.getElementById('updateBanner');
      const titleEl = document.getElementById('updateBannerTitle');
      const notesEl = document.getElementById('updateNotes');
      const linkEl = document.getElementById('updateReleaseLink');
      const summaryEl = document.getElementById('updateSummary');
      const footerLink = document.getElementById('updateFooterLink');

      const safeUrl = (upd && isTrustedGitHubUrl(upd.release_url))
        ? upd.release_url
        : 'https://github.com/Dorncy/phoneTyping/releases';
      linkEl.href = safeUrl;
      footerLink.href = safeUrl;

      if (upd && upd.update_available && upd.latest_version) {
        banner.classList.add('show');
        titleEl.textContent = '發現新版本 v' + upd.latest_version + '（目前為 v' + curVer + '）';
        if (upd.release_notes) {
          notesEl.style.display = 'block';
          notesEl.textContent = upd.release_notes;
        } else {
          notesEl.style.display = 'none';
          notesEl.textContent = '';
        }
        summaryEl.textContent = '目前版本：v' + curVer + '（有新版本 v' + upd.latest_version + ' 可供下載）';
      } else {
        banner.classList.remove('show');
        if (upd && upd.error) {
          summaryEl.textContent = '目前版本：v' + curVer + '（上次檢查失敗：' + formatUpdateErrorZh(upd.error) + '）';
        } else if (upd && upd.checked_at) {
          summaryEl.textContent = '目前版本：v' + curVer + '（已是最新版本）';
        } else {
          summaryEl.textContent = '目前版本：v' + curVer + '（尚未檢查更新）';
        }
      }
    }

    async function checkUpdateNow() {
      const btn = document.getElementById('btnCheckUpdate');
      btn.disabled = true;
      btn.textContent = '檢查中...';
      try {
        const res = await postJSON('/api/update/check');
        const upd = await res.json();
        renderUpdateStatus(upd, upd.current_version);
        if (upd.error) {
          showToast('檢查更新失敗：' + formatUpdateErrorZh(upd.error));
        } else if (upd.update_available) {
          showToast('發現新版本 v' + upd.latest_version);
        } else {
          showToast('目前已經是最新版本');
        }
      } catch (err) {
        showToast('檢查更新失敗，請稍後再試');
      } finally {
        btn.disabled = false;
        btn.textContent = '檢查更新';
      }
    }

    async function loadStatus() {
      const res = await fetch('/api/status');
      const data = await res.json();
      const p = data.pairing;
      latestPairing = p;
      renderUpdateStatus(data.update, data.server_version);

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

    function syncThemeButton() {
      const btn = document.getElementById('btnTheme');
      const isDark = document.documentElement.dataset.theme === 'dark';
      btn.textContent = isDark ? '☀ 淺色（米色）' : '🌙 切換深色';
    }

    function toggleTheme() {
      const isDark = document.documentElement.dataset.theme === 'dark';
      const next = isDark ? 'light' : 'dark';
      document.documentElement.dataset.theme = next;
      try {
        localStorage.setItem('phoneTyping_theme', next);
      } catch (_) {}
      syncThemeButton();
      showToast(next === 'dark' ? '已切換為深色模式' : '已切換為暖米淺色模式');
    }

    document.getElementById('btnTheme').addEventListener('click', toggleTheme);
    document.getElementById('btnCheckUpdate').addEventListener('click', checkUpdateNow);
    document.getElementById('btnRotate').addEventListener('click', rotateToken);
    document.getElementById('btnDual').addEventListener('click', () => setMode(false));
    document.getElementById('btnUSBOnly').addEventListener('click', () => setMode(true));
    document.getElementById('btnRefreshADB').addEventListener('click', refreshADB);
    document.getElementById('btnCopyToken').addEventListener('click', () => latestPairing && copyText(latestPairing.token, '配對碼'));
    document.getElementById('btnCopyFp').addEventListener('click', () => latestPairing && copyText(latestPairing.cert_sha256, '完整憑證指紋'));
    document.getElementById('btnCopyIP').addEventListener('click', () => latestPairing && copyText((latestPairing.ips || []).join(', '), '區域網 IP'));
    document.getElementById('btnCopyFw').addEventListener('click', () => copyText(latestFwCmd, '防火牆指令'));

    syncThemeButton();
    loadStatus();
    setInterval(loadStatus, 3000);
  </script>
</body>
</html>`
