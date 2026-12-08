//go:build windows

package tray

import (
	_ "embed"
	"encoding/binary"
	"errors"
	"unsafe"
)

//go:embed assets/app.ico
var embeddedAppICO []byte

type icoEntry struct {
	width  int
	height int
	data   []byte
}

/**
 * extractBestICOEntry parses a Windows ICO container and selects the image closest
 * to targetSize (breaking equal-distance ties deterministically in favor of larger width).
 */
func extractBestICOEntry(raw []byte, targetSize int) ([]byte, error) {
	if len(raw) < 6 {
		return nil, errors.New("ico_header_too_short")
	}
	reserved := binary.LittleEndian.Uint16(raw[0:2])
	imgType := binary.LittleEndian.Uint16(raw[2:4])
	count := int(binary.LittleEndian.Uint16(raw[4:6]))
	if reserved != 0 || imgType != 1 || count <= 0 {
		return nil, errors.New("invalid_ico_header")
	}
	dirEnd := 6 + count*16
	if len(raw) < dirEnd {
		return nil, errors.New("ico_directory_truncated")
	}

	var best icoEntry
	bestScore := 1 << 30
	found := false

	for i := 0; i < count; i++ {
		off := 6 + i*16
		w := int(raw[off])
		if w == 0 {
			w = 256
		}
		h := int(raw[off+1])
		if h == 0 {
			h = 256
		}
		bytesInRes := int(binary.LittleEndian.Uint32(raw[off+8 : off+12]))
		imgOffset := int(binary.LittleEndian.Uint32(raw[off+12 : off+16]))
		if bytesInRes <= 0 || imgOffset < dirEnd || imgOffset+bytesInRes > len(raw) {
			continue
		}

		diff := w - targetSize
		if diff < 0 {
			diff = -diff
		}
		if !found || diff < bestScore || (diff == bestScore && w > best.width) {
			best = icoEntry{
				width:  w,
				height: h,
				data:   raw[imgOffset : imgOffset+bytesInRes],
			}
			bestScore = diff
			found = true
		}
	}

	if !found {
		return nil, errors.New("no_valid_ico_entry")
	}
	return best.data, nil
}

var procCreateIconFromResourceEx = user32.NewProc("CreateIconFromResourceEx")
var procDestroyIcon = user32.NewProc("DestroyIcon")

/**
 * loadEmbeddedTrayIcon creates a Win32 HICON from the embedded multi-size ICO asset.
 */
func loadEmbeddedTrayIcon() (uintptr, bool) {
	entry, err := extractBestICOEntry(embeddedAppICO, 32)
	if err != nil || len(entry) == 0 {
		return 0, false
	}
	hIcon, _, _ := procCreateIconFromResourceEx.Call(
		uintptr(unsafe.Pointer(&entry[0])),
		uintptr(len(entry)),
		1,          // fIcon = TRUE
		0x00030000, // dwVer = 0x00030000 (standard Win32 icon version)
		32,
		32,
		0,
	)
	if hIcon == 0 {
		return 0, false
	}
	return hIcon, true
}
