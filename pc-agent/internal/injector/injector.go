package injector

import (
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode/utf16"
)

const (
	VKBack   uint16 = 0x08
	VKTab    uint16 = 0x09
	VKReturn uint16 = 0x0D
	VKControl uint16 = 0x11
	VKEscape uint16 = 0x1B
	VKLeft   uint16 = 0x25
	VKUp     uint16 = 0x26
	VKRight  uint16 = 0x27
	VKDown   uint16 = 0x28
	VKA      uint16 = 0x41
	VKC      uint16 = 0x43
	VKV      uint16 = 0x56
	VKZ      uint16 = 0x5A
)

/**
 * InputStep represents a single atomic keyboard action: either a UTF-16 Unicode
 * code unit or a virtual key code (such as VK_RETURN).
 */
type InputStep struct {
	IsVirtualKey bool
	Code         uint16
}

/**
 * KeyChord represents an optional modifier key combined with a primary virtual key.
 */
type KeyChord struct {
	Modifier uint16
	Key      uint16
}

/**
 * ClipboardSnapshot captures the state of the Windows clipboard prior to a
 * clipboard-assisted paste operation.
 */
type ClipboardSnapshot struct {
	HasNonText bool
	HasText    bool
	Text       string
}

/**
 * Backend abstracts OS-level input injection and clipboard access for testability.
 */
type Backend interface {
	SendSteps(steps []InputStep) error
	SendChord(chord KeyChord) error
	ReadClipboard() (ClipboardSnapshot, error)
	WriteClipboardText(text string) error
	ClearClipboard() error
}

/**
 * Injector coordinates Unicode SendInput injection, virtual key actions,
 * and safe clipboard-backed pasting with restore protection.
 */
type Injector struct {
	backend      Backend
	restoreDelay time.Duration
	sleep        func(time.Duration)
}

/**
 * New creates an Injector with the given OS backend.
 */
func New(backend Backend) *Injector {
	return &Injector{
		backend:      backend,
		restoreDelay: 100 * time.Millisecond,
		sleep:        time.Sleep,
	}
}

/**
 * BuildTextSteps normalizes newlines (\r\n and \r -> \n) into VK_RETURN virtual keys
 * and encodes all other runes into UTF-16 code units (properly splitting non-BMP
 * characters such as Emoji into high/low surrogate pairs).
 */
func BuildTextSteps(text string) []InputStep {
	if text == "" {
		return nil
	}
	normalized := strings.ReplaceAll(text, "\r\n", "\n")
	normalized = strings.ReplaceAll(normalized, "\r", "\n")

	steps := make([]InputStep, 0, len(normalized))
	var segment []rune
	flushSegment := func() {
		if len(segment) == 0 {
			return
		}
		units := utf16.Encode(segment)
		for _, u := range units {
			steps = append(steps, InputStep{IsVirtualKey: false, Code: u})
		}
		segment = segment[:0]
	}

	for _, r := range normalized {
		if r == '\n' {
			flushSegment()
			steps = append(steps, InputStep{IsVirtualKey: true, Code: VKReturn})
			continue
		}
		segment = append(segment, r)
	}
	flushSegment()
	return steps
}

/**
 * MapKeyAction translates a protocol key_action identifier into a Windows KeyChord.
 */
func MapKeyAction(action string) (KeyChord, error) {
	switch strings.ToUpper(strings.TrimSpace(action)) {
	case "ENTER":
		return KeyChord{Key: VKReturn}, nil
	case "BACKSPACE":
		return KeyChord{Key: VKBack}, nil
	case "TAB":
		return KeyChord{Key: VKTab}, nil
	case "ESC":
		return KeyChord{Key: VKEscape}, nil
	case "CTRL_A":
		return KeyChord{Modifier: VKControl, Key: VKA}, nil
	case "CTRL_C":
		return KeyChord{Modifier: VKControl, Key: VKC}, nil
	case "CTRL_V":
		return KeyChord{Modifier: VKControl, Key: VKV}, nil
	case "CTRL_Z":
		return KeyChord{Modifier: VKControl, Key: VKZ}, nil
	case "ARROW_UP":
		return KeyChord{Key: VKUp}, nil
	case "ARROW_DOWN":
		return KeyChord{Key: VKDown}, nil
	case "ARROW_LEFT":
		return KeyChord{Key: VKLeft}, nil
	case "ARROW_RIGHT":
		return KeyChord{Key: VKRight}, nil
	default:
		return KeyChord{}, fmt.Errorf("unsupported_key_action: %s", action)
	}
}

/**
 * InjectText injects text using either Unicode SendInput or safe clipboard paste.
 * In clipboard_paste mode, non-text clipboard contents (images/files) are never
 * overwritten; the injector automatically falls back to Unicode SendInput.
 */
func (i *Injector) InjectText(text, mode string, appendEnter bool) error {
	if i.backend == nil {
		return errors.New("nil_injector_backend")
	}

	if mode == "clipboard_paste" && text != "" {
		snap, err := i.backend.ReadClipboard()
		if err == nil && !snap.HasNonText {
			if err := i.backend.WriteClipboardText(text); err != nil {
				return err
			}
			if err := i.backend.SendChord(KeyChord{Modifier: VKControl, Key: VKV}); err != nil {
				_ = i.restoreClipboard(snap)
				return err
			}
			if i.restoreDelay > 0 && i.sleep != nil {
				i.sleep(i.restoreDelay)
			}
			_ = i.restoreClipboard(snap)
			if appendEnter {
				return i.backend.SendChord(KeyChord{Key: VKReturn})
			}
			return nil
		}
		// Fallback to Unicode SendInput if clipboard holds non-text or cannot be inspected.
	}

	steps := BuildTextSteps(text)
	if appendEnter {
		steps = append(steps, InputStep{IsVirtualKey: true, Code: VKReturn})
	}
	if len(steps) == 0 {
		return nil
	}
	return i.backend.SendSteps(steps)
}

/**
 * InjectKeyAction sends a virtual key or modifier chord repeated count times.
 */
func (i *Injector) InjectKeyAction(action string, repeat int) error {
	if i.backend == nil {
		return errors.New("nil_injector_backend")
	}
	chord, err := MapKeyAction(action)
	if err != nil {
		return err
	}
	if repeat <= 0 {
		repeat = 1
	}
	for n := 0; n < repeat; n++ {
		if err := i.backend.SendChord(chord); err != nil {
			return err
		}
	}
	return nil
}

/**
 * PushClipboard writes text directly to the system clipboard without pasting.
 */
func (i *Injector) PushClipboard(text string) error {
	if i.backend == nil {
		return errors.New("nil_injector_backend")
	}
	return i.backend.WriteClipboardText(text)
}

func (i *Injector) restoreClipboard(snap ClipboardSnapshot) error {
	if snap.HasText {
		return i.backend.WriteClipboardText(snap.Text)
	}
	return i.backend.ClearClipboard()
}
