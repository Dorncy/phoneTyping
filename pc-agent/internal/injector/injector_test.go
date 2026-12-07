package injector

import (
	"testing"
	"time"
	"unsafe"
)

type fakeBackend struct {
	sentSteps       []InputStep
	sentChords      []KeyChord
	clipboard       ClipboardSnapshot
	clipboardWrites []string
	cleared         int
}

func (f *fakeBackend) SendSteps(steps []InputStep) error {
	f.sentSteps = append(f.sentSteps, steps...)
	return nil
}

func (f *fakeBackend) SendChord(chord KeyChord) error {
	f.sentChords = append(f.sentChords, chord)
	return nil
}

func (f *fakeBackend) ReadClipboard() (ClipboardSnapshot, error) {
	return f.clipboard, nil
}

func (f *fakeBackend) WriteClipboardText(text string) error {
	f.clipboardWrites = append(f.clipboardWrites, text)
	f.clipboard.HasText = true
	f.clipboard.Text = text
	return nil
}

func (f *fakeBackend) ClearClipboard() error {
	f.cleared++
	f.clipboard.HasText = false
	f.clipboard.Text = ""
	return nil
}

func TestWinKeyboardInputStructSize(t *testing.T) {
	if got := unsafe.Sizeof(winKeyboardInput{}); got != 40 {
		t.Fatalf("expected Win32 INPUT struct size 40 on amd64, got %d", got)
	}
}

func TestBuildTextStepsEmojiSurrogateAndNewlines(t *testing.T) {
	// "中😀\r\nA" -> 中 (1 UTF-16 unit), 😀 (2 UTF-16 surrogate units: 0xD83D, 0xDE00), VK_RETURN, A (1 unit)
	steps := BuildTextSteps("中😀\r\nA")
	if len(steps) != 5 {
		t.Fatalf("expected 5 steps, got %d: %+v", len(steps), steps)
	}
	if steps[0].IsVirtualKey || steps[0].Code != uint16('中') {
		t.Fatalf("unexpected step 0: %+v", steps[0])
	}
	if steps[1].IsVirtualKey || steps[1].Code != 0xD83D || steps[2].IsVirtualKey || steps[2].Code != 0xDE00 {
		t.Fatalf("expected UTF-16 surrogate pair 0xD83D/0xDE00 for emoji, got %+v %+v", steps[1], steps[2])
	}
	if !steps[3].IsVirtualKey || steps[3].Code != VKReturn {
		t.Fatalf("expected VK_RETURN for CRLF, got %+v", steps[3])
	}
	if steps[4].IsVirtualKey || steps[4].Code != uint16('A') {
		t.Fatalf("unexpected step 4: %+v", steps[4])
	}
}

func TestClipboardPasteBackupRestoreAndNonTextFallback(t *testing.T) {
	// Case 1: Plain-text clipboard must be backed up, pasted via Ctrl+V, and restored.
	fb := &fakeBackend{
		clipboard: ClipboardSnapshot{HasText: true, Text: "original-clip"},
	}
	inj := New(fb)
	inj.restoreDelay = 0
	inj.sleep = func(time.Duration) {}

	if err := inj.InjectText("長段落測試", "clipboard_paste", true); err != nil {
		t.Fatalf("InjectText clipboard_paste failed: %v", err)
	}
	if len(fb.clipboardWrites) != 2 || fb.clipboardWrites[0] != "長段落測試" || fb.clipboardWrites[1] != "original-clip" {
		t.Fatalf("expected clipboard write + restore, got %v", fb.clipboardWrites)
	}
	if len(fb.sentChords) != 2 || fb.sentChords[0] != (KeyChord{Modifier: VKControl, Key: VKV}) || fb.sentChords[1] != (KeyChord{Key: VKReturn}) {
		t.Fatalf("expected Ctrl+V then Enter chords, got %+v", fb.sentChords)
	}

	// Case 2: Clipboard holds an image/file -> must NOT overwrite clipboard; must fall back to Unicode SendInput.
	fb2 := &fakeBackend{
		clipboard: ClipboardSnapshot{HasNonText: true},
	}
	inj2 := New(fb2)
	inj2.restoreDelay = 0
	if err := inj2.InjectText("安全降級", "clipboard_paste", false); err != nil {
		t.Fatalf("InjectText fallback failed: %v", err)
	}
	if len(fb2.clipboardWrites) != 0 {
		t.Fatalf("clipboard with non-text must never be overwritten, got writes=%v", fb2.clipboardWrites)
	}
	if len(fb2.sentSteps) != 4 {
		t.Fatalf("expected 4 Unicode steps on fallback, got %d", len(fb2.sentSteps))
	}
}

func TestInjectKeyAction(t *testing.T) {
	fb := &fakeBackend{}
	inj := New(fb)
	if err := inj.InjectKeyAction("CTRL_Z", 2); err != nil {
		t.Fatalf("InjectKeyAction failed: %v", err)
	}
	if len(fb.sentChords) != 2 || fb.sentChords[0] != (KeyChord{Modifier: VKControl, Key: VKZ}) {
		t.Fatalf("unexpected chords sent: %+v", fb.sentChords)
	}
	if err := inj.InjectKeyAction("UNKNOWN_KEY", 1); err == nil {
		t.Fatal("expected error for unsupported key")
	}
}
