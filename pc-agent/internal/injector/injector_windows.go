//go:build windows && amd64

package injector

import (
	"errors"
	"fmt"
	"sync"
	"syscall"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	inputKeyboard      uint32 = 1
	keyEventKeyUp      uint32 = 0x0002
	keyEventUnicode    uint32 = 0x0004
	cfUnicodeText      uint32 = 13
	cfText             uint32 = 1
	cfOEMText          uint32 = 7
	cfLocale           uint32 = 16
	gmemMoveable       uint32 = 0x0002
	sendInputChunkSize        = 64
)

var (
	user32                     = windows.NewLazySystemDLL("user32.dll")
	kernel32                   = windows.NewLazySystemDLL("kernel32.dll")
	procSendInput              = user32.NewProc("SendInput")
	procOpenClipboard          = user32.NewProc("OpenClipboard")
	procCloseClipboard         = user32.NewProc("CloseClipboard")
	procEmptyClipboard         = user32.NewProc("EmptyClipboard")
	procGetClipboardData       = user32.NewProc("GetClipboardData")
	procSetClipboardData       = user32.NewProc("SetClipboardData")
	procEnumClipboardFormats   = user32.NewProc("EnumClipboardFormats")
	procIsClipboardFormatAvail = user32.NewProc("IsClipboardFormatAvailable")
	procGlobalAlloc            = kernel32.NewProc("GlobalAlloc")
	procGlobalLock             = kernel32.NewProc("GlobalLock")
	procGlobalUnlock           = kernel32.NewProc("GlobalUnlock")
	procGlobalFree             = kernel32.NewProc("GlobalFree")
	procGlobalSize             = kernel32.NewProc("GlobalSize")
	procRtlMoveMemory          = kernel32.NewProc("RtlMoveMemory")
)

/**
 * winKeyboardInput mirrors the Win32 INPUT struct containing KEYBDINPUT (40 bytes on amd64).
 */
type winKeyboardInput struct {
	Type        uint32
	_pad0       uint32
	WVk         uint16
	WScan       uint16
	DwFlags     uint32
	Time        uint32
	_pad1       uint32
	DwExtraInfo uintptr
	_padUnion   [8]byte
}

/**
 * WindowsBackend implements Backend using pure-Go Win32 SendInput and Clipboard APIs.
 */
type WindowsBackend struct {
	mu sync.Mutex
}

/**
 * NewWindowsBackend returns a Windows OS input and clipboard backend.
 */
func NewWindowsBackend() *WindowsBackend {
	return &WindowsBackend{}
}

/**
 * SendSteps dispatches Unicode code units and virtual keys in bounded batches.
 */
func (b *WindowsBackend) SendSteps(steps []InputStep) error {
	b.mu.Lock()
	defer b.mu.Unlock()

	events := make([]winKeyboardInput, 0, len(steps)*2)
	for _, s := range steps {
		if s.IsVirtualKey {
			events = append(events,
				winKeyboardInput{Type: inputKeyboard, WVk: s.Code},
				winKeyboardInput{Type: inputKeyboard, WVk: s.Code, DwFlags: keyEventKeyUp},
			)
		} else {
			events = append(events,
				winKeyboardInput{Type: inputKeyboard, WScan: s.Code, DwFlags: keyEventUnicode},
				winKeyboardInput{Type: inputKeyboard, WScan: s.Code, DwFlags: keyEventUnicode | keyEventKeyUp},
			)
		}
	}

	for start := 0; start < len(events); {
		end := start + sendInputChunkSize
		if end > len(events) {
			end = len(events)
		} else if end >= 2 {
			// Avoid splitting a UTF-16 high surrogate (0xD800..0xDBFF) from its following low surrogate across batches.
			last := events[end-1]
			if (last.DwFlags&keyEventUnicode) != 0 && last.WScan >= 0xD800 && last.WScan <= 0xDBFF {
				end -= 2
				if end <= start {
					end = start + 4
					if end > len(events) {
						end = len(events)
					}
				}
			}
		}
		if err := sendWinInputs(events[start:end]); err != nil {
			return err
		}
		start = end
	}
	return nil
}

/**
 * SendChord presses an optional modifier and primary virtual key, then releases both.
 */
func (b *WindowsBackend) SendChord(chord KeyChord) error {
	b.mu.Lock()
	defer b.mu.Unlock()

	events := make([]winKeyboardInput, 0, 4)
	if chord.Modifier != 0 {
		events = append(events, winKeyboardInput{Type: inputKeyboard, WVk: chord.Modifier})
	}
	events = append(events,
		winKeyboardInput{Type: inputKeyboard, WVk: chord.Key},
		winKeyboardInput{Type: inputKeyboard, WVk: chord.Key, DwFlags: keyEventKeyUp},
	)
	if chord.Modifier != 0 {
		events = append(events, winKeyboardInput{Type: inputKeyboard, WVk: chord.Modifier, DwFlags: keyEventKeyUp})
	}
	return sendWinInputs(events)
}

func sendWinInputs(events []winKeyboardInput) error {
	if len(events) == 0 {
		return nil
	}
	ret, _, callErr := procSendInput.Call(
		uintptr(len(events)),
		uintptr(unsafe.Pointer(&events[0])),
		unsafe.Sizeof(events[0]),
	)
	if int(ret) != len(events) {
		if callErr != nil && callErr != syscall.Errno(0) {
			return fmt.Errorf("send_input_blocked_or_failed: sent=%d/%d err=%v (possible UIPI elevation mismatch)", ret, len(events), callErr)
		}
		return fmt.Errorf("send_input_blocked_or_failed: sent=%d/%d (possible UIPI elevation mismatch)", ret, len(events))
	}
	return nil
}

/**
 * ReadClipboard inspects current clipboard formats and reads plain text if safe.
 */
func (b *WindowsBackend) ReadClipboard() (ClipboardSnapshot, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if r, _, err := procOpenClipboard.Call(0); r == 0 {
		return ClipboardSnapshot{}, fmt.Errorf("open_clipboard_failed: %v", err)
	}
	defer procCloseClipboard.Call()

	var snap ClipboardSnapshot
	var fmtID uintptr
	for {
		fmtID, _, _ = procEnumClipboardFormats.Call(fmtID)
		if fmtID == 0 {
			break
		}
		f := uint32(fmtID)
		if f != cfUnicodeText && f != cfText && f != cfOEMText && f != cfLocale {
			snap.HasNonText = true
		}
	}

	if avail, _, _ := procIsClipboardFormatAvail.Call(uintptr(cfUnicodeText)); avail != 0 {
		h, _, _ := procGetClipboardData.Call(uintptr(cfUnicodeText))
		if h != 0 {
			sizeBytes, _, _ := procGlobalSize.Call(h)
			ptr, _, _ := procGlobalLock.Call(h)
			if ptr != 0 && sizeBytes >= 2 {
				units := make([]uint16, sizeBytes/2)
				procRtlMoveMemory.Call(uintptr(unsafe.Pointer(&units[0])), ptr, uintptr(len(units)*2))
				snap.Text = windows.UTF16ToString(units)
				snap.HasText = true
				procGlobalUnlock.Call(h)
			} else if ptr != 0 {
				procGlobalUnlock.Call(h)
			}
		}
	}
	return snap, nil
}

/**
 * WriteClipboardText stores UTF-16 text into the Windows clipboard.
 */
func (b *WindowsBackend) WriteClipboardText(text string) error {
	b.mu.Lock()
	defer b.mu.Unlock()

	if r, _, err := procOpenClipboard.Call(0); r == 0 {
		return fmt.Errorf("open_clipboard_failed: %v", err)
	}
	defer procCloseClipboard.Call()

	if r, _, err := procEmptyClipboard.Call(); r == 0 {
		return fmt.Errorf("empty_clipboard_failed: %v", err)
	}

	encoded := utf16.Encode([]rune(text))
	encoded = append(encoded, 0)
	byteLen := uintptr(len(encoded) * 2)

	hMem, _, err := procGlobalAlloc.Call(uintptr(gmemMoveable), byteLen)
	if hMem == 0 {
		return fmt.Errorf("global_alloc_failed: %v", err)
	}

	ptr, _, err := procGlobalLock.Call(hMem)
	if ptr == 0 {
		procGlobalFree.Call(hMem)
		return fmt.Errorf("global_lock_failed: %v", err)
	}

	procRtlMoveMemory.Call(ptr, uintptr(unsafe.Pointer(&encoded[0])), byteLen)
	procGlobalUnlock.Call(hMem)

	if res, _, err := procSetClipboardData.Call(uintptr(cfUnicodeText), hMem); res == 0 {
		procGlobalFree.Call(hMem)
		return fmt.Errorf("set_clipboard_data_failed: %v", err)
	}
	return nil
}

/**
 * ClearClipboard empties the Windows clipboard.
 */
func (b *WindowsBackend) ClearClipboard() error {
	b.mu.Lock()
	defer b.mu.Unlock()

	if r, _, _ := procOpenClipboard.Call(0); r == 0 {
		return errors.New("open_clipboard_failed")
	}
	defer procCloseClipboard.Call()
	procEmptyClipboard.Call()
	return nil
}
