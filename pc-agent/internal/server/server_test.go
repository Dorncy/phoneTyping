package server

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"math/rand"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"

	"phonetyping/pc-agent/internal/auth"
	"phonetyping/pc-agent/internal/protocol"
)

type mockInjector struct {
	texts      []string
	keys       []string
	clipboards []string
}

func (m *mockInjector) InjectText(text, _ string, _ bool) error {
	m.texts = append(m.texts, text)
	return nil
}

func (m *mockInjector) InjectKeyAction(action string, _ int) error {
	m.keys = append(m.keys, action)
	return nil
}

func (m *mockInjector) PushClipboard(text string) error {
	m.clipboards = append(m.clipboards, text)
	return nil
}

type detRand struct{ rng *rand.Rand }

func (d *detRand) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = byte(d.rng.Intn(256))
	}
	return len(p), nil
}

func dialPinned(t *testing.T, addr, expectedSHA256 string) *websocket.Conn {
	t.Helper()
	dialer := websocket.Dialer{
		TLSClientConfig: &tls.Config{
			InsecureSkipVerify: true, // Verified strictly via VerifyPeerCertificate below.
			VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
				if len(rawCerts) == 0 {
					return errors.New("no_peer_cert")
				}
				got := auth.ComputeCertSHA256Hex(rawCerts[0])
				if got != expectedSHA256 {
					return errors.New("cert_pin_mismatch")
				}
				return nil
			},
		},
	}
	conn, _, err := dialer.Dial("wss://"+addr+"/ws", nil)
	if err != nil {
		t.Fatalf("dialPinned failed: %v", err)
	}
	return conn
}

func TestWSSServerAuthGuardAndDedup(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 7, 15, 0, 0, 0, time.UTC)
	authMgr, err := auth.NewManager(dir, "TestHost", &detRand{rng: rand.New(rand.NewSource(101))}, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewManager failed: %v", err)
	}

	inj := &mockInjector{}
	dedup := protocol.NewDedupCache(10, 60*time.Second, func() time.Time { return now })
	srv := NewWSSServer(authMgr, inj, dedup, 0, true)
	if err := srv.Start(); err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	defer func() {
		_ = srv.Stop(context.Background())
	}()

	// 1. Unauthenticated text_commit as first frame must be rejected and NOT injected.
	c1 := dialPinned(t, srv.Addr(), authMgr.CertSHA256())
	badEnv, _ := protocol.NewEnvelope(protocol.TypeTextCommit, "unauth-1", now.UnixMilli(), protocol.TextCommitPayload{Text: "evil"})
	if err := c1.WriteJSON(badEnv); err != nil {
		t.Fatalf("write unauth frame failed: %v", err)
	}
	var resp1 protocol.Envelope
	if err := c1.ReadJSON(&resp1); err != nil {
		t.Fatalf("read auth_error failed: %v", err)
	}
	if resp1.Type != protocol.TypeAuthError {
		t.Fatalf("expected auth_error, got %s", resp1.Type)
	}
	_ = c1.Close()
	if len(inj.texts) != 0 {
		t.Fatalf("unauthenticated text must never be injected, got %v", inj.texts)
	}

	// 2. Authenticated session: inject text once, then replay same msg_id -> must dedup.
	c2 := dialPinned(t, srv.Addr(), authMgr.CertSHA256())
	defer c2.Close()

	authFrame, _ := protocol.NewEnvelope(protocol.TypeAuth, "a-1", now.UnixMilli(), protocol.AuthPayload{
		ClientID:   "android-1",
		ClientName: "Pixel",
		Token:      authMgr.PairingToken(),
		Channel:    protocol.ChannelUSB,
	})
	if err := c2.WriteJSON(authFrame); err != nil {
		t.Fatalf("write auth failed: %v", err)
	}
	var authResp protocol.Envelope
	if err := c2.ReadJSON(&authResp); err != nil || authResp.Type != protocol.TypeAuthOK {
		t.Fatalf("expected auth_ok, got %+v err=%v", authResp, err)
	}

	txtFrame, _ := protocol.NewEnvelope(protocol.TypeTextCommit, "dup-msg-1", now.UnixMilli(), protocol.TextCommitPayload{
		Text: "繁體中文測試🚀",
		Mode: protocol.ModeUnicode,
	})
	if err := c2.WriteJSON(txtFrame); err != nil {
		t.Fatalf("write text failed: %v", err)
	}
	var ack1 protocol.Envelope
	if err := c2.ReadJSON(&ack1); err != nil {
		t.Fatalf("read ack1 failed: %v", err)
	}
	var ackPayload1 protocol.AckPayload
	_ = json.Unmarshal(ack1.Payload, &ackPayload1)
	if ackPayload1.Status != protocol.AckOK {
		t.Fatalf("expected ack ok, got %+v", ackPayload1)
	}

	// Send duplicate msg_id.
	if err := c2.WriteJSON(txtFrame); err != nil {
		t.Fatalf("write duplicate text failed: %v", err)
	}
	var ack2 protocol.Envelope
	if err := c2.ReadJSON(&ack2); err != nil {
		t.Fatalf("read ack2 failed: %v", err)
	}
	var ackPayload2 protocol.AckPayload
	_ = json.Unmarshal(ack2.Payload, &ackPayload2)
	if ackPayload2.Status != protocol.AckDedup {
		t.Fatalf("expected ack dedup, got %+v", ackPayload2)
	}

	if len(inj.texts) != 1 || inj.texts[0] != "繁體中文測試🚀" {
		t.Fatalf("expected text injected exactly once, got %v", inj.texts)
	}
}

func TestLocalUIServerStatusQRAndSecurityGuards(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 7, 15, 0, 0, 0, time.UTC)
	authMgr, err := auth.NewManager(dir, "TestHost", &detRand{rng: rand.New(rand.NewSource(202))}, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewManager failed: %v", err)
	}
	inj := &mockInjector{}
	srv := NewWSSServer(authMgr, inj, nil, 17890, true)
	ui := NewLocalUIServer(17892, 17890, 17891, authMgr, srv, nil, nil)
	handler := ui.Handler()

	// 1. DNS rebinding protection: non-127.0.0.1 Host must be forbidden (403).
	evilHostReq := httptest.NewRequest(http.MethodGet, "http://evil.rebind:17892/api/status", nil)
	evilHostRec := httptest.NewRecorder()
	handler.ServeHTTP(evilHostRec, evilHostReq)
	if evilHostRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for forged Host header, got %d", evilHostRec.Code)
	}

	// 2. CSRF protection: POST without X-PhoneTyping-UI header must be forbidden (403).
	csrfReq := httptest.NewRequest(http.MethodPost, "http://127.0.0.1:17892/api/token/rotate", nil)
	csrfRec := httptest.NewRecorder()
	handler.ServeHTTP(csrfRec, csrfReq)
	if csrfRec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for POST missing CSRF header, got %d", csrfRec.Code)
	}

	// 3. Valid /api/status with expected localhost Host succeeds.
	req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17892/api/status", nil)
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on /api/status, got %d", rec.Code)
	}
	var body map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatalf("invalid status json: %v", err)
	}
	if body["usb_only"] != true {
		t.Fatalf("expected usb_only=true, got %v", body["usb_only"])
	}

	// 4. Valid /api/qr.png returns PNG binary.
	reqQR := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17892/api/qr.png", nil)
	recQR := httptest.NewRecorder()
	handler.ServeHTTP(recQR, reqQR)
	if recQR.Code != http.StatusOK {
		t.Fatalf("expected 200 on /api/qr.png, got %d", recQR.Code)
	}
	pngBytes := recQR.Body.Bytes()
	if len(pngBytes) < 8 || string(pngBytes[:4]) != "\x89PNG" {
		t.Fatalf("expected valid PNG payload from /api/qr.png, len=%d", len(pngBytes))
	}

	// 5. Embedded brand assets (/favicon.ico and /assets/logo.png) respond cleanly.
	reqFav := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17892/favicon.ico", nil)
	recFav := httptest.NewRecorder()
	handler.ServeHTTP(recFav, reqFav)
	if recFav.Code != http.StatusOK || recFav.Body.Len() < 32 {
		t.Fatalf("expected valid /favicon.ico response, code=%d len=%d", recFav.Code, recFav.Body.Len())
	}

	reqLogo := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17892/assets/logo.png", nil)
	recLogo := httptest.NewRecorder()
	handler.ServeHTTP(recLogo, reqLogo)
	logoBytes := recLogo.Body.Bytes()
	if recLogo.Code != http.StatusOK || len(logoBytes) < 8 || string(logoBytes[:4]) != "\x89PNG" {
		t.Fatalf("expected valid PNG from /assets/logo.png, code=%d len=%d", recLogo.Code, len(logoBytes))
	}

	// 6. Console HTML defaults to warm beige light theme and includes theme toggle button.
	reqIdx := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17892/", nil)
	recIdx := httptest.NewRecorder()
	handler.ServeHTTP(recIdx, reqIdx)
	if recIdx.Code != http.StatusOK {
		t.Fatalf("expected 200 on /, got %d", recIdx.Code)
	}
	html := recIdx.Body.String()
	if !strings.Contains(html, `<html lang="zh-Hant" data-theme="light">`) || !strings.Contains(html, `id="btnTheme"`) || !strings.Contains(html, `#f5f0e6`) {
		t.Fatal("expected index HTML to default to warm beige light theme with theme toggle")
	}
}
