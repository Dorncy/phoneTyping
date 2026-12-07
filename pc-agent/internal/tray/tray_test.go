//go:build windows

package tray

import (
	"sync"
	"testing"
)

func TestFormatAutostartCommand(t *testing.T) {
	if got := FormatAutostartCommand(`C:\Program Files\phoneTyping\phoneTyping.exe`); got != `"C:\Program Files\phoneTyping\phoneTyping.exe"` {
		t.Fatalf("unexpected quoted autostart command: %q", got)
	}
	if got := FormatAutostartCommand("   "); got != "" {
		t.Fatalf("expected empty string for blank path, got %q", got)
	}
}

func TestDispatchMenuCommands(t *testing.T) {
	var wg sync.WaitGroup
	opened := false
	toggledUSB := false
	refreshedADB := false

	wg.Add(3)
	icon := NewTrayIcon(Callbacks{
		OnOpenUI: func() {
			opened = true
			wg.Done()
		},
		OnToggleUSBOnly: func() {
			toggledUSB = true
			wg.Done()
		},
		OnRefreshADB: func() {
			refreshedADB = true
			wg.Done()
		},
	})

	icon.dispatchMenuCommand(menuOpenUI)
	icon.dispatchMenuCommand(menuToggleUSBOnly)
	icon.dispatchMenuCommand(menuRefreshADB)
	wg.Wait()

	if !opened || !toggledUSB || !refreshedADB {
		t.Fatalf("expected all callbacks invoked, got opened=%v usb=%v adb=%v", opened, toggledUSB, refreshedADB)
	}
}
