package auth

import (
	"math/rand"
	"testing"
	"time"
)

type deterministicReader struct {
	rng *rand.Rand
}

func (d *deterministicReader) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = byte(d.rng.Intn(256))
	}
	return len(p), nil
}

func TestManagerPersistenceAndCertPinning(t *testing.T) {
	dir := t.TempDir()
	fixedTime := time.Date(2026, 12, 7, 14, 0, 0, 0, time.UTC)
	rng := &deterministicReader{rng: rand.New(rand.NewSource(42))}

	m1, err := NewManager(dir, "TestPC", rng, func() time.Time { return fixedTime })
	if err != nil {
		t.Fatalf("NewManager failed: %v", err)
	}
	if len(m1.CertSHA256()) != 64 {
		t.Fatalf("expected 64-char SHA-256 hex fingerprint, got %q", m1.CertSHA256())
	}

	// Reload from disk: device ID, pairing token, and cert fingerprint must remain identical.
	m2, err := NewManager(dir, "TestPC", &deterministicReader{rng: rand.New(rand.NewSource(99))}, func() time.Time { return fixedTime })
	if err != nil {
		t.Fatalf("reload NewManager failed: %v", err)
	}
	if m2.DeviceID() != m1.DeviceID() {
		t.Fatalf("device ID changed after reload: %s vs %s", m1.DeviceID(), m2.DeviceID())
	}
	if m2.CertSHA256() != m1.CertSHA256() {
		t.Fatalf("cert SHA-256 changed after reload: %s vs %s", m1.CertSHA256(), m2.CertSHA256())
	}
	if m2.PairingToken() != m1.PairingToken() {
		t.Fatalf("pairing token changed after reload")
	}
}

func TestAuthenticateRotateAndRevoke(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 7, 14, 0, 0, 0, time.UTC)
	rng := &deterministicReader{rng: rand.New(rand.NewSource(7))}

	m, err := NewManager(dir, "Workstation", rng, func() time.Time { return now })
	if err != nil {
		t.Fatalf("NewManager failed: %v", err)
	}

	// Wrong token must fail.
	if _, ok, err := m.Authenticate("phone-1", "Pixel", "wrong-token", "wifi"); err != nil || ok {
		t.Fatalf("expected auth rejection for wrong token, got ok=%v err=%v", ok, err)
	}

	// Valid pairing token registers trusted device.
	initialToken := m.PairingToken()
	dev, ok, err := m.Authenticate("phone-1", "Pixel 9", initialToken, "usb")
	if err != nil || !ok {
		t.Fatalf("expected auth success, got ok=%v err=%v", ok, err)
	}
	if dev.ClientName != "Pixel 9" || dev.LastChannel != "usb" {
		t.Fatalf("unexpected device record: %+v", dev)
	}

	// Rotate pairing token: existing trusted device keeps working, new client with old token fails.
	newToken, err := m.RotatePairingToken()
	if err != nil || newToken == initialToken {
		t.Fatalf("expected rotated token to differ from initial token, err=%v", err)
	}
	if _, ok, err := m.Authenticate("phone-1", "Pixel 9", initialToken, "wifi"); err != nil || !ok {
		t.Fatalf("expected already trusted device to still authenticate, ok=%v err=%v", ok, err)
	}
	if _, ok, err := m.Authenticate("phone-2", "Rogue", initialToken, "wifi"); err != nil || ok {
		t.Fatalf("expected untrusted device with old token to be rejected, ok=%v err=%v", ok, err)
	}

	// Revoke phone-1: old token must now fail immediately.
	removed, err := m.RevokeDevice("phone-1")
	if err != nil || !removed {
		t.Fatalf("expected device revocation to succeed, removed=%v err=%v", removed, err)
	}
	if _, ok, err := m.Authenticate("phone-1", "Pixel 9", initialToken, "wifi"); err != nil || ok {
		t.Fatalf("expected revoked device to be rejected, ok=%v err=%v", ok, err)
	}

	// Regression test (High-2): revoking a device WITHOUT manually rotating PairingToken
	// must auto-rotate PairingToken so the revoked device cannot immediately reconnect.
	activeTok := m.PairingToken()
	if _, ok, err := m.Authenticate("phone-3", "OnePlus", activeTok, "wifi"); err != nil || !ok {
		t.Fatalf("expected phone-3 to authenticate with active pairing token, ok=%v err=%v", ok, err)
	}
	if removed, err := m.RevokeDevice("phone-3"); err != nil || !removed {
		t.Fatalf("expected phone-3 revocation to succeed, removed=%v err=%v", removed, err)
	}
	if m.PairingToken() == activeTok {
		t.Fatal("expected PairingToken to auto-rotate when revoking a device holding it")
	}
	if _, ok, err := m.Authenticate("phone-3", "OnePlus", activeTok, "wifi"); err != nil || ok {
		t.Fatalf("expected revoked phone-3 to be rejected on immediate reconnect, ok=%v err=%v", ok, err)
	}
}
