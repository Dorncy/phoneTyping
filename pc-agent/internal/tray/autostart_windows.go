//go:build windows

package tray

import (
	"fmt"
	"os"
	"strings"

	"golang.org/x/sys/windows/registry"
)

const (
	runRegistryPath = `Software\Microsoft\Windows\CurrentVersion\Run`
	runValueName    = "phoneTyping"
)

/**
 * FormatAutostartCommand formats the quoted executable command stored in Windows Run registry.
 */
func FormatAutostartCommand(exePath string) string {
	trimmed := strings.TrimSpace(exePath)
	if trimmed == "" {
		return ""
	}
	return fmt.Sprintf(`"%s"`, trimmed)
}

/**
 * IsAutostartEnabled reports whether phoneTyping is registered in HKCU Run.
 */
func IsAutostartEnabled() (bool, error) {
	k, err := registry.OpenKey(registry.CURRENT_USER, runRegistryPath, registry.QUERY_VALUE)
	if err != nil {
		return false, err
	}
	defer k.Close()

	val, _, err := k.GetStringValue(runValueName)
	if err == registry.ErrNotExist {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return strings.TrimSpace(val) != "", nil
}

/**
 * SetAutostartEnabled adds or removes phoneTyping from the current user's Windows startup entries.
 */
func SetAutostartEnabled(enabled bool) error {
	k, _, err := registry.CreateKey(registry.CURRENT_USER, runRegistryPath, registry.SET_VALUE)
	if err != nil {
		return fmt.Errorf("open_run_key: %w", err)
	}
	defer k.Close()

	if !enabled {
		err := k.DeleteValue(runValueName)
		if err == registry.ErrNotExist {
			return nil
		}
		return err
	}

	exe, err := os.Executable()
	if err != nil {
		return fmt.Errorf("resolve_executable: %w", err)
	}
	return k.SetStringValue(runValueName, FormatAutostartCommand(exe))
}
