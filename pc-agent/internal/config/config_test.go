package config

import (
	"os"
	"path/filepath"
	"testing"
)

func TestConfigCustomReceiveDirPersistsAcrossUpgradesAndOfflineDrive(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "config.json")
	defaultDir := filepath.Join(dir, "Downloads", "phoneTyping")

	// Simulate an existing v2.0.0 config without media fields.
	v2Raw := `{"usb_only":true,"wss_port":17890,"discovery_port":17891,"ui_port":17892}`
	if err := os.WriteFile(cfgPath, []byte(v2Raw), 0o600); err != nil {
		t.Fatalf("write v2 config failed: %v", err)
	}

	cfg, existed, err := Load(cfgPath, defaultDir)
	if err != nil || !existed {
		t.Fatalf("Load v2 config failed: existed=%v err=%v", existed, err)
	}
	if cfg.MediaReceiveDir != filepath.Clean(defaultDir) || cfg.MediaReceiveDirCustomized {
		t.Fatalf("expected default non-customized receive dir on upgrade from v2, got %+v", cfg)
	}
	if cfg.AllowPCToPhone {
		t.Fatal("expected AllowPCToPhone=false by default")
	}
	if cfg.MediaOrganizeByType {
		t.Fatal("expected MediaOrganizeByType=false by default (flat receive directory)")
	}

	// User customizes receive directory to a non-existent/offline folder.
	offlineCustomDir := filepath.Join(dir, "OfflineExternalDrive", "MyPhonePhotos")
	if err := cfg.SetCustomReceiveDir(offlineCustomDir); err != nil {
		t.Fatalf("SetCustomReceiveDir failed: %v", err)
	}
	if err := SaveAtomic(cfgPath, cfg); err != nil {
		t.Fatalf("SaveAtomic failed: %v", err)
	}

	// Simulate a future v3.1.0 upgrade loading with a brand-new defaultDir; custom path MUST survive.
	newDefaultDir := filepath.Join(dir, "NewDefaultDownloads", "phoneTyping")
	reloaded, existed2, err := Load(cfgPath, newDefaultDir)
	if err != nil || !existed2 {
		t.Fatalf("reload failed: existed=%v err=%v", existed2, err)
	}
	if reloaded.MediaReceiveDir != filepath.Clean(offlineCustomDir) {
		t.Fatalf("custom receive dir was reset! got=%q want=%q", reloaded.MediaReceiveDir, offlineCustomDir)
	}
	if !reloaded.MediaReceiveDirCustomized {
		t.Fatal("expected MediaReceiveDirCustomized=true to remain set across upgrade")
	}
	if reloaded.EffectiveReceiveDir(newDefaultDir) != filepath.Clean(offlineCustomDir) {
		t.Fatalf("EffectiveReceiveDir ignored customized path: %q", reloaded.EffectiveReceiveDir(newDefaultDir))
	}
}

func TestCorruptConfigIsBackedUpAndNeverOverwritten(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "config.json")
	corrupt := `{"media_receive_dir": "D:\\Photos", BROKEN`
	if err := os.WriteFile(cfgPath, []byte(corrupt), 0o600); err != nil {
		t.Fatalf("write corrupt config failed: %v", err)
	}

	_, existed, err := Load(cfgPath, filepath.Join(dir, "default"))
	if err == nil || !existed {
		t.Fatalf("expected corrupt config error with existed=true, got existed=%v err=%v", existed, err)
	}
	bakData, err := os.ReadFile(cfgPath + ".bak")
	if err != nil {
		t.Fatalf("expected backup file config.json.bak: %v", err)
	}
	if string(bakData) != corrupt {
		t.Fatalf("backup content mismatch: %q", string(bakData))
	}
	origData, err := os.ReadFile(cfgPath)
	if err != nil || string(origData) != corrupt {
		t.Fatal("original corrupt config should not be blindly overwritten by Load")
	}
}

func TestEmptyCustomizedReceiveDirDoesNotBecomeDot(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "config.json")
	raw := `{"media_receive_dir":"","media_receive_dir_customized":true}`
	if err := os.WriteFile(cfgPath, []byte(raw), 0o600); err != nil {
		t.Fatalf("write config failed: %v", err)
	}
	cfg, existed, err := Load(cfgPath, filepath.Join(dir, "Downloads", "phoneTyping"))
	if err != nil || !existed {
		t.Fatalf("Load failed: existed=%v err=%v", existed, err)
	}
	if cfg.MediaReceiveDir != "" || cfg.EffectiveReceiveDir(filepath.Join(dir, "Downloads", "phoneTyping")) != "" {
		t.Fatalf("expected empty effective dir when customized path is blank, got %q", cfg.MediaReceiveDir)
	}
}
