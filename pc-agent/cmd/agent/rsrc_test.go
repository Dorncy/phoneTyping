package main

import (
	"encoding/binary"
	"os"
	"testing"
)

func TestWindowsIconResourceSYSO(t *testing.T) {
	raw, err := os.ReadFile("rsrc_windows_amd64.syso")
	if err != nil {
		t.Fatalf("expected rsrc_windows_amd64.syso to exist: %v", err)
	}
	if len(raw) < 60 {
		t.Fatalf("rsrc_windows_amd64.syso too short: %d bytes", len(raw))
	}

	machine := binary.LittleEndian.Uint16(raw[0:2])
	if machine != 0x8664 {
		t.Fatalf("expected IMAGE_FILE_MACHINE_AMD64 (0x8664), got 0x%04x", machine)
	}
	numSections := binary.LittleEndian.Uint16(raw[2:4])
	if numSections < 1 {
		t.Fatalf("expected at least 1 COFF section, got %d", numSections)
	}

	secName := string(raw[20:25])
	if secName != ".rsrc" {
		t.Fatalf("expected .rsrc section header, got %q", secName)
	}
	sizeOfRawData := binary.LittleEndian.Uint32(raw[36:40])
	ptrToRawData := binary.LittleEndian.Uint32(raw[40:44])
	numRelocs := binary.LittleEndian.Uint16(raw[52:54])
	if int(ptrToRawData+sizeOfRawData) > len(raw) || sizeOfRawData < 32 {
		t.Fatalf("invalid .rsrc bounds: ptr=%d size=%d fileLen=%d", ptrToRawData, sizeOfRawData, len(raw))
	}
	if numRelocs < 2 {
		t.Fatalf("expected at least 2 ADDR32NB relocations for RT_ICON and RT_GROUP_ICON, got %d", numRelocs)
	}

	rsrc := raw[ptrToRawData : ptrToRawData+sizeOfRawData]
	numIDEntries := binary.LittleEndian.Uint16(rsrc[14:16])
	if numIDEntries < 2 {
		t.Fatalf("expected at least 2 root resource types (RT_ICON, RT_GROUP_ICON), got %d", numIDEntries)
	}

	var hasIcon, hasGroupIcon bool
	for i := 0; i < int(numIDEntries); i++ {
		off := 16 + i*8
		if off+8 > len(rsrc) {
			break
		}
		resType := binary.LittleEndian.Uint32(rsrc[off : off+4])
		if resType == 3 {
			hasIcon = true
		}
		if resType == 14 {
			hasGroupIcon = true
		}
	}
	if !hasIcon || !hasGroupIcon {
		t.Fatalf("expected both RT_ICON(3) and RT_GROUP_ICON(14) in .rsrc, got hasIcon=%v hasGroupIcon=%v", hasIcon, hasGroupIcon)
	}
}
