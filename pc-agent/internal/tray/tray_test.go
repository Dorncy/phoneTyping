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
	openedFolder := false
	toggledUSB := false
	refreshedADB := false
	checkedUpdate := false

	wg.Add(5)
	icon := NewTrayIcon(Callbacks{
		OnOpenUI: func() {
			opened = true
			wg.Done()
		},
		OnOpenFolder: func() {
			openedFolder = true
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
		OnCheckUpdate: func() {
			checkedUpdate = true
			wg.Done()
		},
	})

	icon.dispatchMenuCommand(menuOpenUI)
	icon.dispatchMenuCommand(menuOpenFolder)
	icon.dispatchMenuCommand(menuToggleUSBOnly)
	icon.dispatchMenuCommand(menuRefreshADB)
	icon.dispatchMenuCommand(menuCheckUpdate)
	wg.Wait()

	if !opened || !openedFolder || !toggledUSB || !refreshedADB || !checkedUpdate {
		t.Fatalf("expected all callbacks invoked, got opened=%v folder=%v usb=%v adb=%v update=%v",
			opened, openedFolder, toggledUSB, refreshedADB, checkedUpdate)
	}
}

func TestEmbeddedAppICOExtraction(t *testing.T) {
	entry, err := extractBestICOEntry(embeddedAppICO, 32)
	if err != nil {
		t.Fatalf("expected valid embedded app.ico entry, got error: %v", err)
	}
	if len(entry) < 32 {
		t.Fatalf("expected non-trivial icon image payload, got %d bytes", len(entry))
	}
	if _, err := extractBestICOEntry([]byte("not-an-ico"), 32); err == nil {
		t.Fatal("expected error for malformed ICO bytes")
	}
	// Construct a well-formed 26-byte cursor container (imgType=2 instead of ICO imgType=1).
	curBytes := make([]byte, 26)
	curBytes[2] = 2  // imgType = 2 (CUR, not ICO)
	curBytes[4] = 1  // count = 1
	curBytes[6] = 32 // width = 32
	curBytes[7] = 32 // height = 32
	curBytes[14] = 4 // bytesInRes = 4
	curBytes[18] = 22 // imgOffset = 22
	if _, err := extractBestICOEntry(curBytes, 32); err == nil {
		t.Fatal("expected error for non-ICO imgType=2 header")
	}
}
