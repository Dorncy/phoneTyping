package adb

import (
	"context"
	"errors"
	"strings"
	"testing"
)

type fakeRunner struct {
	devicesOutput string
	calls         []string
}

func (f *fakeRunner) Run(_ context.Context, _ string, args ...string) (string, error) {
	joined := strings.Join(args, " ")
	f.calls = append(f.calls, joined)
	if joined == "devices" {
		return f.devicesOutput, nil
	}
	return "", nil
}

func TestResolveADBPathPriority(t *testing.T) {
	// 1. Explicit configured path wins when it exists.
	got := ResolveADBPath(
		`D:\tools\adb.exe`,
		func(string) (string, error) { return `C:\path\adb.exe`, nil },
		func(p string) bool { return p == `D:\tools\adb.exe` },
		`C:\Users\me\AppData\Local`,
	)
	if got != `D:\tools\adb.exe` {
		t.Fatalf("expected configured path, got %q", got)
	}

	// 2. Fallback to PATH if configured is empty.
	got = ResolveADBPath(
		"",
		func(string) (string, error) { return `C:\path\adb.exe`, nil },
		func(string) bool { return false },
		`C:\Users\me\AppData\Local`,
	)
	if got != `C:\path\adb.exe` {
		t.Fatalf("expected PATH adb, got %q", got)
	}

	// 3. Fallback to %LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe.
	expectedLocal := `C:\Users\me\AppData\Local\Android\Sdk\platform-tools\adb.exe`
	got = ResolveADBPath(
		"",
		func(string) (string, error) { return "", errors.New("not in path") },
		func(p string) bool { return p == expectedLocal },
		`C:\Users\me\AppData\Local`,
	)
	if got != expectedLocal {
		t.Fatalf("expected LOCALAPPDATA adb, got %q", got)
	}
}

func TestParseDevicesAndMonitorReplug(t *testing.T) {
	sample := "List of devices attached\nR58M1234\tdevice\nZX1G22\tunauthorized\nABC001\tdevice\n\n"
	devs := ParseDevicesOutput(sample)
	if len(devs) != 3 {
		t.Fatalf("expected 3 devices, got %+v", devs)
	}
	ready := ReadySerials(devs)
	if len(ready) != 2 || ready[0] != "ABC001" || ready[1] != "R58M1234" {
		t.Fatalf("expected sorted ready serials [ABC001 R58M1234], got %v", ready)
	}

	runner := &fakeRunner{devicesOutput: sample}
	mon := NewMonitor(17890, `C:\adb.exe`, runner)

	// First sync applies reverse to both ready devices.
	if err := mon.SyncOnce(context.Background()); err != nil {
		t.Fatalf("first SyncOnce failed: %v", err)
	}
	snap := mon.Snapshot()
	if len(snap.ReversedSerials) != 2 {
		t.Fatalf("expected 2 reversed serials, got %v", snap.ReversedSerials)
	}

	// Second sync with same devices should NOT re-run reverse redundantly.
	prevCalls := len(runner.calls)
	if err := mon.SyncOnce(context.Background()); err != nil {
		t.Fatalf("second SyncOnce failed: %v", err)
	}
	if len(runner.calls) != prevCalls+1 {
		t.Fatalf("expected only `devices` poll on unchanged state, calls=%v", runner.calls)
	}

	// Simulate unplug ABC001 then replug ABC001 -> must re-apply reverse for ABC001.
	runner.devicesOutput = "List of devices attached\nR58M1234\tdevice\n"
	_ = mon.SyncOnce(context.Background())
	runner.devicesOutput = "List of devices attached\nR58M1234\tdevice\nABC001\tdevice\n"
	_ = mon.SyncOnce(context.Background())

	lastCall := runner.calls[len(runner.calls)-1]
	if lastCall != "-s ABC001 reverse tcp:17890 tcp:17890" {
		t.Fatalf("expected reverse re-applied after replug, last call=%q", lastCall)
	}
}
