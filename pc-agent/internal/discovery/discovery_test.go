package discovery

import (
	"encoding/json"
	"net"
	"strings"
	"testing"
)

func TestFilterLANInterfaces(t *testing.T) {
	candidates := []InterfaceCandidate{
		{Name: "Loopback Pseudo-Interface 1", IP: net.ParseIP("127.0.0.1"), Up: true},
		{Name: "vEthernet (WSL (Hyper-V firewall))", IP: net.ParseIP("172.24.16.1"), Up: true},
		{Name: "DockerNAT", IP: net.ParseIP("10.0.75.1"), Up: true},
		{Name: "VirtualBox Host-Only Network", IP: net.ParseIP("192.168.56.1"), Up: true},
		{Name: "Tailscale", IP: net.ParseIP("100.64.0.1"), Up: true},
		{Name: "Ethernet Unplugged", IP: net.ParseIP("169.254.12.34"), Up: true},
		{Name: "Wi-Fi Down", IP: net.ParseIP("192.168.1.99"), Up: false},
		{Name: "Wi-Fi", IP: net.ParseIP("192.168.1.105"), Up: true},
		{Name: "Ethernet", IP: net.ParseIP("10.0.0.42"), Up: true},
		{Name: "Wi-Fi IPv6", IP: net.ParseIP("fe80::1"), Up: true},
	}

	got := FilterLANInterfaces(candidates)
	if len(got) != 2 {
		t.Fatalf("expected 2 physical LAN IPs, got %v", got)
	}
	if got[0] != "192.168.1.105" || got[1] != "10.0.0.42" {
		t.Fatalf("expected deterministic priority order [192.168.1.105 10.0.0.42], got %v", got)
	}
}

func TestHandleProbePacket(t *testing.T) {
	info := ServerIdentity{
		DeviceID:   "pc-uuid-123",
		PCName:     "MyDesktop",
		Port:       17890,
		CertSHA256: "ABCDEF0123456789",
	}

	// Matching broadcast probe (empty target).
	reply, ok := HandleProbePacket([]byte(`{"magic":"PHONETYPING_DISCOVER","v":1,"action":"probe"}`), info)
	if !ok {
		t.Fatal("expected valid broadcast probe to produce announce reply")
	}
	if strings.Contains(string(reply), "token") {
		t.Fatalf("discovery announce must never leak token: %s", string(reply))
	}
	var ann AnnouncePacket
	if err := json.Unmarshal(reply, &ann); err != nil {
		t.Fatalf("unmarshal announce failed: %v", err)
	}
	if ann.DeviceID != info.DeviceID || ann.Port != info.Port || ann.CertSHA256 != info.CertSHA256 {
		t.Fatalf("unexpected announce content: %+v", ann)
	}

	// Targeted probe for another PC must be ignored.
	if _, ok := HandleProbePacket([]byte(`{"magic":"PHONETYPING_DISCOVER","v":1,"action":"probe","target_device_id":"other-pc"}`), info); ok {
		t.Fatal("expected probe targeting different device_id to be ignored")
	}

	// Wrong magic must be ignored.
	if _, ok := HandleProbePacket([]byte(`{"magic":"WRONG","v":1,"action":"probe"}`), info); ok {
		t.Fatal("expected invalid magic to be ignored")
	}
}
