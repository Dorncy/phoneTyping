package server

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"phonetyping/pc-agent/internal/auth"
	"phonetyping/pc-agent/internal/protocol"
	"phonetyping/pc-agent/internal/updater"
)

type stubUpdater struct {
	status       updater.Status
	checkCalled  int
	checkReturns updater.Status
}

func (s *stubUpdater) Status() updater.Status {
	return s.status
}

func (s *stubUpdater) CheckNow(_ context.Context) (updater.Status, error) {
	s.checkCalled++
	s.status = s.checkReturns
	return s.checkReturns, nil
}

type noopUpdateTestInjector struct{}

func (n *noopUpdateTestInjector) InjectText(string, string, bool) error { return nil }
func (n *noopUpdateTestInjector) InjectKeyAction(string, int) error     { return nil }
func (n *noopUpdateTestInjector) PushClipboard(string) error            { return nil }

func TestLocalUIUpdateEndpointsAndCSRF(t *testing.T) {
	mgr, err := auth.NewManager(t.TempDir(), "test-pc", nil, nil)
	if err != nil {
		t.Fatalf("NewManager failed: %v", err)
	}
	dedup := protocol.NewDedupCache(32, 0, nil)
	wss := NewWSSServer(mgr, &noopUpdateTestInjector{}, dedup, 0, true)
	ui := NewLocalUIServer(17892, 17890, 17891, mgr, wss, nil, nil)

	stub := &stubUpdater{
		status: updater.Status{
			CurrentVersion:  "2.0.0",
			LatestVersion:   "2.0.0",
			UpdateAvailable: false,
			ReleaseURL:      "https://github.com/Dorncy/phoneTyping/releases",
		},
		checkReturns: updater.Status{
			CurrentVersion:  "2.0.0",
			LatestVersion:   "2.1.0",
			UpdateAvailable: true,
			ReleaseURL:      "https://github.com/Dorncy/phoneTyping/releases/tag/v2.1.0",
			ReleaseNotes:    "New update",
		},
	}
	ui.SetUpdater(stub)
	handler := ui.Handler()

	// GET /api/update returns cached status.
	reqGet := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17892/api/update", nil)
	reqGet.Host = "127.0.0.1:17892"
	recGet := httptest.NewRecorder()
	handler.ServeHTTP(recGet, reqGet)
	if recGet.Code != http.StatusOK {
		t.Fatalf("GET /api/update status = %d, want 200", recGet.Code)
	}
	var gotGet updater.Status
	if err := json.Unmarshal(recGet.Body.Bytes(), &gotGet); err != nil {
		t.Fatalf("decode GET /api/update failed: %v", err)
	}
	if gotGet.UpdateAvailable {
		t.Fatalf("expected UpdateAvailable=false initially")
	}

	// POST /api/update/check without CSRF header must be blocked.
	reqNoCSRF := httptest.NewRequest(http.MethodPost, "http://127.0.0.1:17892/api/update/check", nil)
	reqNoCSRF.Host = "127.0.0.1:17892"
	recNoCSRF := httptest.NewRecorder()
	handler.ServeHTTP(recNoCSRF, reqNoCSRF)
	if recNoCSRF.Code != http.StatusForbidden {
		t.Fatalf("POST /api/update/check without CSRF = %d, want 403", recNoCSRF.Code)
	}
	if stub.checkCalled != 0 {
		t.Fatalf("expected updater not called when CSRF blocked")
	}

	// POST /api/update/check with CSRF header succeeds.
	reqPost := httptest.NewRequest(http.MethodPost, "http://127.0.0.1:17892/api/update/check", nil)
	reqPost.Host = "127.0.0.1:17892"
	reqPost.Header.Set(csrfHeaderName, "1")
	recPost := httptest.NewRecorder()
	handler.ServeHTTP(recPost, reqPost)
	if recPost.Code != http.StatusOK {
		t.Fatalf("POST /api/update/check status = %d, want 200", recPost.Code)
	}
	var gotPost updater.Status
	if err := json.Unmarshal(recPost.Body.Bytes(), &gotPost); err != nil {
		t.Fatalf("decode POST /api/update/check failed: %v", err)
	}
	if !gotPost.UpdateAvailable || gotPost.LatestVersion != "2.1.0" || stub.checkCalled != 1 {
		t.Fatalf("unexpected POST /api/update/check result: %+v calls=%d", gotPost, stub.checkCalled)
	}
}
