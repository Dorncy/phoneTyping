package desktop

import (
	"context"
	"errors"
	"path/filepath"
	"testing"

	"phonetyping/pc-agent/internal/auth"
	"phonetyping/pc-agent/internal/config"
	"phonetyping/pc-agent/internal/protocol"
	"phonetyping/pc-agent/internal/server"
	"phonetyping/pc-agent/internal/transfer"
)

type noopDesktopInjector struct{}

func (noopDesktopInjector) InjectText(string, string, bool) error { return nil }
func (noopDesktopInjector) InjectKeyAction(string, int) error     { return nil }
func (noopDesktopInjector) PushClipboard(string) error            { return nil }

func TestDesktopAppCustomReceiveDirAndPCToPhoneGuard(t *testing.T) {
	dataDir := t.TempDir()
	cfgPath := filepath.Join(dataDir, "config.json")
	defaultDir := filepath.Join(dataDir, "Downloads", "phoneTyping")
	cfg := config.Default(defaultDir)

	authMgr, err := auth.NewManager(dataDir, "test-pc", nil, nil)
	if err != nil {
		t.Fatalf("auth.NewManager failed: %v", err)
	}
	wss := server.NewWSSServer(authMgr, noopDesktopInjector{}, protocol.NewDedupCache(16, 0, nil), 0, true)
	trMgr := transfer.NewManager(transfer.Policy{
		ReceiveDir:     cfg.MediaReceiveDir,
		OrganizeByType: cfg.MediaOrganizeByType,
		AllowPCToPhone: cfg.AllowPCToPhone,
	}, nil, nil, nil)
	wss.SetTransferManager(trMgr)

	app := NewApp(context.Background(), cfgPath, defaultDir, cfg, authMgr, wss, nil, nil, nil, trMgr)

	// Verify PC -> Phone is refused by default.
	if _, err := app.SendFilePathsToPhone("", []string{"C:\\dummy.txt"}); !errors.Is(err, transfer.ErrPCToPhoneDisabled) {
		t.Fatalf("expected ErrPCToPhoneDisabled by default, got %v", err)
	}

	// Set custom receive directory and verify atomic persistence + policy update.
	customDir := filepath.Join(dataDir, "CustomMediaBox")
	savedDir, err := app.SetReceiveDir(customDir)
	if err != nil {
		t.Fatalf("SetReceiveDir failed: %v", err)
	}
	if savedDir != filepath.Clean(customDir) {
		t.Fatalf("savedDir=%q want %q", savedDir, customDir)
	}

	// Reload config with a different defaultDir; customized directory must be preserved.
	reloaded, existed, err := config.Load(cfgPath, filepath.Join(dataDir, "OtherDefault"))
	if err != nil || !existed {
		t.Fatalf("reload config failed: existed=%v err=%v", existed, err)
	}
	if reloaded.MediaReceiveDir != filepath.Clean(customDir) || !reloaded.MediaReceiveDirCustomized {
		t.Fatalf("custom receive dir not preserved: %+v", reloaded)
	}

	// Verify dashboard snapshot includes QR data URL and updated policy.
	st := app.GetDashboardState()
	if st.TransferPolicy.ReceiveDir != filepath.Clean(customDir) {
		t.Fatalf("dashboard ReceiveDir=%q want %q", st.TransferPolicy.ReceiveDir, customDir)
	}
	if st.TransferPolicy.AllowPCToPhone {
		t.Fatal("expected AllowPCToPhone=false initially")
	}
	if st.QRDataURL == "" {
		t.Fatal("expected non-empty embedded QR data URL")
	}
}

func TestDesktopAppWindowLifecycleVisibility(t *testing.T) {
	app := NewApp(context.Background(), "", "", config.Default(""), nil, nil, nil, nil, nil, nil)

	// Default launch must surface in foreground on the taskbar (never hidden in tray).
	if !app.ShouldShowOnReady() {
		t.Fatal("expected ShouldShowOnReady=true on default launch")
	}
	if !app.ShouldHideOnClose() {
		t.Fatal("expected ShouldHideOnClose=true before quit is requested")
	}
	if !app.BeforeClose(nil) {
		t.Fatal("expected BeforeClose=true (intercept close to hide in tray) when not quitting")
	}

	// Explicit --hidden launch suppresses initial foreground surfacing.
	app.SetStartHidden(true)
	if app.ShouldShowOnReady() {
		t.Fatal("expected ShouldShowOnReady=false when startHidden is enabled")
	}
	app.SetStartHidden(false)
	if !app.ShouldShowOnReady() {
		t.Fatal("expected ShouldShowOnReady=true once startHidden is cleared")
	}

	// RequestQuit allows BeforeClose to terminate and stops DomReady surfacing.
	app.RequestQuit()
	if app.ShouldShowOnReady() {
		t.Fatal("expected ShouldShowOnReady=false after RequestQuit")
	}
	if app.ShouldHideOnClose() {
		t.Fatal("expected ShouldHideOnClose=false after RequestQuit")
	}
	if app.BeforeClose(nil) {
		t.Fatal("expected BeforeClose=false after RequestQuit so process terminates cleanly")
	}
}
