package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"phonetyping/pc-agent/internal/protocol"
)

const (
	ThemeLight = "light"
	ThemeDark  = "dark"
)

/**
 * AgentConfig stores persistent user settings under %APPDATA%\phoneTyping\config.json.
 * Custom media receive paths are preserved across application upgrades and restarts.
 */
type AgentConfig struct {
	USBOnly                   bool   `json:"usb_only"`
	WSSPort                   int    `json:"wss_port"`
	DiscoveryPort             int    `json:"discovery_port"`
	UIPort                    int    `json:"ui_port"`
	ADBPath                   string `json:"adb_path,omitempty"`
	Theme                     string `json:"theme,omitempty"`
	MediaReceiveDir           string `json:"media_receive_dir,omitempty"`
	MediaReceiveDirCustomized bool   `json:"media_receive_dir_customized"`
	MediaOrganizeByType       bool   `json:"media_organize_by_type"`
	AllowPCToPhone            bool   `json:"allow_pc_to_phone"`
}

/**
 * DefaultReceiveDir resolves the default Windows Downloads\phoneTyping folder.
 */
func DefaultReceiveDir() string {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return filepath.Join(".", "phoneTyping-downloads")
	}
	return filepath.Join(home, "Downloads", "phoneTyping")
}

/**
 * Default returns a fresh AgentConfig populated with v3.0.0 safe defaults.
 */
func Default(defaultReceiveDir string) AgentConfig {
	if strings.TrimSpace(defaultReceiveDir) == "" {
		defaultReceiveDir = DefaultReceiveDir()
	}
	return AgentConfig{
		USBOnly:                   false,
		WSSPort:                   protocol.DefaultWSSPort,
		DiscoveryPort:             protocol.DefaultDiscoveryPort,
		UIPort:                    protocol.DefaultLocalUIPort,
		Theme:                     ThemeLight,
		MediaReceiveDir:           filepath.Clean(defaultReceiveDir),
		MediaReceiveDirCustomized: false,
		MediaOrganizeByType:       false,
		AllowPCToPhone:            false,
	}
}

/**
 * EffectiveReceiveDir returns the configured media receive directory without ever
 * silently resetting a user-customized path back to the default.
 */
func (c AgentConfig) EffectiveReceiveDir(defaultReceiveDir string) string {
	if strings.TrimSpace(c.MediaReceiveDir) != "" {
		return filepath.Clean(c.MediaReceiveDir)
	}
	if c.MediaReceiveDirCustomized {
		return ""
	}
	if strings.TrimSpace(defaultReceiveDir) != "" {
		return filepath.Clean(defaultReceiveDir)
	}
	return DefaultReceiveDir()
}

/**
 * SetCustomReceiveDir locks in a user-selected receive directory so upgrades never overwrite it.
 */
func (c *AgentConfig) SetCustomReceiveDir(dir string) error {
	trimmed := strings.TrimSpace(dir)
	if trimmed == "" {
		return errors.New("empty_receive_dir")
	}
	cleaned := filepath.Clean(trimmed)
	if !filepath.IsAbs(cleaned) {
		return errors.New("receive_dir_must_be_absolute")
	}
	c.MediaReceiveDir = cleaned
	c.MediaReceiveDirCustomized = true
	return nil
}

/**
 * Load reads config.json without blindly overwriting the file on startup or parse failure.
 * If the existing file is corrupted JSON, it creates a .bak copy and returns an error.
 */
func Load(path, defaultReceiveDir string) (AgentConfig, bool, error) {
	cfg := Default(defaultReceiveDir)
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return cfg, false, nil
		}
		return cfg, false, fmt.Errorf("read_config: %w", err)
	}

	var parsed AgentConfig
	if err := json.Unmarshal(data, &parsed); err != nil {
		_ = os.WriteFile(path+".bak", data, 0o600)
		return cfg, true, fmt.Errorf("corrupt_config_backed_up: %w", err)
	}

	if parsed.WSSPort > 0 {
		cfg.WSSPort = parsed.WSSPort
	}
	if parsed.DiscoveryPort > 0 {
		cfg.DiscoveryPort = parsed.DiscoveryPort
	}
	if parsed.UIPort > 0 {
		cfg.UIPort = parsed.UIPort
	}
	cfg.USBOnly = parsed.USBOnly
	cfg.ADBPath = strings.TrimSpace(parsed.ADBPath)
	if strings.EqualFold(strings.TrimSpace(parsed.Theme), ThemeDark) {
		cfg.Theme = ThemeDark
	} else {
		cfg.Theme = ThemeLight
	}

	// Preserve user-configured receive directory across version upgrades.
	trimmedDir := strings.TrimSpace(parsed.MediaReceiveDir)
	if trimmedDir != "" {
		cleaned := filepath.Clean(trimmedDir)
		if filepath.IsAbs(cleaned) {
			cfg.MediaReceiveDir = cleaned
			if parsed.MediaReceiveDirCustomized || !strings.EqualFold(cleaned, Default(defaultReceiveDir).MediaReceiveDir) {
				cfg.MediaReceiveDirCustomized = true
			}
		} else if parsed.MediaReceiveDirCustomized {
			cfg.MediaReceiveDir = ""
			cfg.MediaReceiveDirCustomized = true
		}
	} else if parsed.MediaReceiveDirCustomized {
		cfg.MediaReceiveDir = ""
		cfg.MediaReceiveDirCustomized = true
	}

	cfg.MediaOrganizeByType = parsed.MediaOrganizeByType
	cfg.AllowPCToPhone = parsed.AllowPCToPhone
	return cfg, true, nil
}

/**
 * SaveAtomic persists config.json via temp file + fsync + atomic rename.
 */
func SaveAtomic(path string, cfg AgentConfig) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return fmt.Errorf("mkdir_config_dir: %w", err)
	}
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal_config: %w", err)
	}
	data = append(data, '\n')

	tmpPath := path + ".tmp"
	f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return fmt.Errorf("open_tmp_config: %w", err)
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return fmt.Errorf("write_tmp_config: %w", err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return fmt.Errorf("sync_tmp_config: %w", err)
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("close_tmp_config: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("rename_config: %w", err)
	}
	return nil
}
