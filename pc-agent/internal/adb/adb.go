package adb

import (
	"context"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

/**
 * Device represents an Android device reported by `adb devices`.
 */
type Device struct {
	Serial string `json:"serial"`
	State  string `json:"state"`
}

/**
 * Snapshot summarizes the current ADB availability and reverse-tunnel status.
 */
type Snapshot struct {
	Available       bool      `json:"available"`
	ADBPath         string    `json:"adb_path"`
	Devices         []Device  `json:"devices"`
	ReversedSerials []string  `json:"reversed_serials"`
	LastError       string    `json:"last_error,omitempty"`
	UpdatedAt       time.Time `json:"updated_at"`
}

/**
 * Runner abstracts external adb command execution for deterministic testing.
 */
type Runner interface {
	Run(ctx context.Context, adbPath string, args ...string) (string, error)
}

type osRunner struct{}

func (osRunner) Run(ctx context.Context, adbPath string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, adbPath, args...)
	configureHiddenCmd(cmd)
	out, err := cmd.CombinedOutput()
	return string(out), err
}

/**
 * ResolveADBPath searches for adb.exe in priority order:
 * 1) explicit configured path, 2) PATH, 3) %LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe.
 */
func ResolveADBPath(
	configuredPath string,
	lookPath func(string) (string, error),
	fileExists func(string) bool,
	localAppData string,
) string {
	if configuredPath = strings.TrimSpace(configuredPath); configuredPath != "" {
		if fileExists != nil && fileExists(configuredPath) {
			return configuredPath
		}
	}
	if lookPath != nil {
		if found, err := lookPath("adb"); err == nil && strings.TrimSpace(found) != "" {
			return found
		}
	}
	if localAppData = strings.TrimSpace(localAppData); localAppData != "" {
		candidate := filepath.Join(localAppData, "Android", "Sdk", "platform-tools", "adb.exe")
		if fileExists != nil && fileExists(candidate) {
			return candidate
		}
	}
	return ""
}

/**
 * DetectDefaultADBPath resolves adb.exe using live OS PATH and LOCALAPPDATA.
 */
func DetectDefaultADBPath(configuredPath string) string {
	return ResolveADBPath(
		configuredPath,
		exec.LookPath,
		func(p string) bool {
			info, err := os.Stat(p)
			return err == nil && !info.IsDir()
		},
		os.Getenv("LOCALAPPDATA"),
	)
}

/**
 * ParseDevicesOutput parses `adb devices` stdout into deterministically sorted Device entries.
 */
func ParseDevicesOutput(output string) []Device {
	lines := strings.Split(output, "\n")
	devices := make([]Device, 0)
	seen := make(map[string]struct{})

	for _, raw := range lines {
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "List of devices") || strings.HasPrefix(line, "*") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		serial := fields[0]
		state := fields[1]
		if _, dup := seen[serial]; dup {
			continue
		}
		seen[serial] = struct{}{}
		devices = append(devices, Device{Serial: serial, State: state})
	}

	sort.Slice(devices, func(i, j int) bool {
		return devices[i].Serial < devices[j].Serial
	})
	return devices
}

/**
 * ReadySerials returns the sorted serial numbers of devices in the ready `device` state.
 */
func ReadySerials(devices []Device) []string {
	serials := make([]string, 0, len(devices))
	for _, d := range devices {
		if d.State == "device" {
			serials = append(serials, d.Serial)
		}
	}
	sort.Strings(serials)
	return serials
}

/**
 * Monitor watches connected Android devices and automatically configures `adb reverse`
 * whenever a USB device connects or reconnects.
 */
type Monitor struct {
	mu           sync.RWMutex
	port         int
	adbPath      string
	runner       Runner
	pollInterval time.Duration
	reversed     map[string]bool
	snapshot     Snapshot
	triggerCh    chan struct{}
}

/**
 * NewMonitor creates an ADB device monitor for the target local WSS port.
 */
func NewMonitor(port int, adbPath string, runner Runner) *Monitor {
	if runner == nil {
		runner = osRunner{}
	}
	return &Monitor{
		port:         port,
		adbPath:      adbPath,
		runner:       runner,
		pollInterval: 2 * time.Second,
		reversed:     make(map[string]bool),
		triggerCh:    make(chan struct{}, 1),
		snapshot: Snapshot{
			Available: adbPath != "",
			ADBPath:   adbPath,
		},
	}
}

/**
 * Snapshot returns a thread-safe copy of the current ADB monitoring state.
 */
func (m *Monitor) Snapshot() Snapshot {
	m.mu.RLock()
	defer m.mu.RUnlock()
	cp := m.snapshot
	cp.Devices = append([]Device(nil), m.snapshot.Devices...)
	cp.ReversedSerials = append([]string(nil), m.snapshot.ReversedSerials...)
	return cp
}

/**
 * TriggerRefresh wakes the monitor loop to immediately re-scan devices and re-apply reverse tunnels.
 */
func (m *Monitor) TriggerRefresh() {
	m.mu.Lock()
	m.reversed = make(map[string]bool)
	m.mu.Unlock()
	select {
	case m.triggerCh <- struct{}{}:
	default:
	}
}

/**
 * SyncOnce executes a single device scan and configures `adb reverse` for newly connected ready devices.
 */
func (m *Monitor) SyncOnce(ctx context.Context) error {
	m.mu.RLock()
	adbPath := m.adbPath
	m.mu.RUnlock()

	if adbPath == "" {
		adbPath = DetectDefaultADBPath("")
		m.mu.Lock()
		m.adbPath = adbPath
		m.snapshot.ADBPath = adbPath
		m.snapshot.Available = adbPath != ""
		m.snapshot.UpdatedAt = time.Now().UTC()
		if adbPath == "" {
			m.snapshot.LastError = "adb_not_found"
		}
		m.mu.Unlock()
		if adbPath == "" {
			return fmt.Errorf("adb_not_found")
		}
	}

	callCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()

	out, err := m.runner.Run(callCtx, adbPath, "devices")
	if err != nil {
		m.mu.Lock()
		m.snapshot.Available = true
		m.snapshot.LastError = fmt.Sprintf("adb_devices_error: %v", err)
		m.snapshot.UpdatedAt = time.Now().UTC()
		m.mu.Unlock()
		return err
	}

	devices := ParseDevicesOutput(out)
	ready := ReadySerials(devices)
	readySet := make(map[string]struct{}, len(ready))
	for _, s := range ready {
		readySet[s] = struct{}{}
	}

	// Prune disconnected devices from reversed map so replugging re-applies reverse.
	m.mu.Lock()
	for s := range m.reversed {
		if _, stillConnected := readySet[s]; !stillConnected {
			delete(m.reversed, s)
		}
	}
	m.mu.Unlock()

	var lastErr string
	spec := fmt.Sprintf("tcp:%d", m.port)
	for _, serial := range ready {
		m.mu.RLock()
		alreadyDone := m.reversed[serial]
		m.mu.RUnlock()
		if alreadyDone {
			continue
		}
		revCtx, revCancel := context.WithTimeout(ctx, 4*time.Second)
		revOut, revErr := m.runner.Run(revCtx, adbPath, "-s", serial, "reverse", spec, spec)
		revCancel()
		if revErr != nil {
			lastErr = fmt.Sprintf("adb_reverse_failed(%s): %v %s", serial, revErr, strings.TrimSpace(revOut))
			log.Printf("%s", lastErr)
			continue
		}
		log.Printf("adb reverse active for device %s on %s", serial, spec)
		m.mu.Lock()
		m.reversed[serial] = true
		m.mu.Unlock()
	}

	m.mu.Lock()
	revList := make([]string, 0, len(m.reversed))
	for s, ok := range m.reversed {
		if ok {
			revList = append(revList, s)
		}
	}
	sort.Strings(revList)
	m.snapshot = Snapshot{
		Available:       true,
		ADBPath:         adbPath,
		Devices:         devices,
		ReversedSerials: revList,
		LastError:       lastErr,
		UpdatedAt:       time.Now().UTC(),
	}
	m.mu.Unlock()
	return nil
}

/**
 * Run continuously polls ADB devices until ctx is canceled.
 */
func (m *Monitor) Run(ctx context.Context) {
	_ = m.SyncOnce(ctx)
	ticker := time.NewTicker(m.pollInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-m.triggerCh:
			_ = m.SyncOnce(ctx)
		case <-ticker.C:
			_ = m.SyncOnce(ctx)
		}
	}
}
