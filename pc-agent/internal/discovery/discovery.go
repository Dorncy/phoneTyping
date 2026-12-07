package discovery

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	MagicHeader     = "PHONETYPING_DISCOVER"
	ProtocolVersion = 1
)

var virtualAdapterKeywords = []string{
	"wsl",
	"hyper-v",
	"vethernet",
	"docker",
	"virtualbox",
	"vbox",
	"vmware",
	"vmnet",
	"tailscale",
	"zerotier",
	"loopback",
	"wireguard",
	"nordlynx",
	"hamachi",
	"radmin",
	"tap-windows",
	"wintun",
}

/**
 * InterfaceCandidate represents a discovered network interface IPv4 address for filtering.
 */
type InterfaceCandidate struct {
	Name string
	IP   net.IP
	Up   bool
}

/**
 * ServerIdentity holds non-secret metadata announced on LAN UDP discovery.
 */
type ServerIdentity struct {
	DeviceID   string
	PCName     string
	Port       int
	CertSHA256 string
}

/**
 * ProbePacket is the incoming UDP broadcast probe sent by the Android client.
 */
type ProbePacket struct {
	Magic          string `json:"magic"`
	Version        int    `json:"v"`
	Action         string `json:"action"`
	TargetDeviceID string `json:"target_device_id,omitempty"`
}

/**
 * AnnouncePacket is the UDP reply sent back by the PC agent (never includes token).
 */
type AnnouncePacket struct {
	Magic      string `json:"magic"`
	Version    int    `json:"v"`
	Action     string `json:"action"`
	DeviceID   string `json:"device_id"`
	PCName     string `json:"pc_name"`
	Port       int    `json:"port"`
	CertSHA256 string `json:"cert_sha256"`
}

/**
 * IsVirtualAdapterName returns true when an interface name matches common virtual NIC patterns.
 */
func IsVirtualAdapterName(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	for _, kw := range virtualAdapterKeywords {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	return false
}

/**
 * FilterLANInterfaces removes loopback, APIPA, non-IPv4, down, and virtual adapters,
 * then returns unique IPv4 strings sorted deterministically by LAN preference, interface name, and IP.
 */
func FilterLANInterfaces(candidates []InterfaceCandidate) []string {
	type ranked struct {
		priority int
		name     string
		ip       string
	}

	seen := make(map[string]struct{})
	kept := make([]ranked, 0, len(candidates))

	for _, c := range candidates {
		if !c.Up || c.IP == nil {
			continue
		}
		ip4 := c.IP.To4()
		if ip4 == nil {
			continue
		}
		if ip4.IsLoopback() || ip4.IsLinkLocalUnicast() || ip4.IsLinkLocalMulticast() || ip4.IsMulticast() || ip4.IsUnspecified() {
			continue
		}
		if IsVirtualAdapterName(c.Name) {
			continue
		}
		ipStr := ip4.String()
		if _, dup := seen[ipStr]; dup {
			continue
		}
		seen[ipStr] = struct{}{}
		kept = append(kept, ranked{
			priority: ipv4Priority(ip4),
			name:     strings.ToLower(strings.TrimSpace(c.Name)),
			ip:       ipStr,
		})
	}

	sort.Slice(kept, func(i, j int) bool {
		if kept[i].priority != kept[j].priority {
			return kept[i].priority < kept[j].priority
		}
		if kept[i].name != kept[j].name {
			return kept[i].name < kept[j].name
		}
		return kept[i].ip < kept[j].ip
	})

	result := make([]string, len(kept))
	for i, k := range kept {
		result[i] = k.ip
	}
	return result
}

func ipv4Priority(ip4 net.IP) int {
	switch {
	case ip4[0] == 192 && ip4[1] == 168:
		return 0
	case ip4[0] == 10:
		return 1
	case ip4[0] == 172 && ip4[1] >= 16 && ip4[1] <= 31:
		return 2
	default:
		return 3
	}
}

/**
 * ListLANIPv4s enumerates local network interfaces and returns filtered physical LAN IPv4 addresses.
 */
func ListLANIPv4s() ([]string, error) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil, fmt.Errorf("list_interfaces: %w", err)
	}
	candidates := make([]InterfaceCandidate, 0, len(ifaces)*2)
	for _, iface := range ifaces {
		isUp := (iface.Flags & net.FlagUp) != 0
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			var ip net.IP
			switch v := addr.(type) {
			case *net.IPNet:
				ip = v.IP
			case *net.IPAddr:
				ip = v.IP
			}
			if ip != nil {
				candidates = append(candidates, InterfaceCandidate{
					Name: iface.Name,
					IP:   ip,
					Up:   isUp,
				})
			}
		}
	}
	return FilterLANInterfaces(candidates), nil
}

/**
 * HandleProbePacket parses an incoming UDP discovery probe and returns a JSON announce
 * response when the probe matches this PC identity.
 */
func HandleProbePacket(raw []byte, info ServerIdentity) ([]byte, bool) {
	var probe ProbePacket
	if err := json.Unmarshal(raw, &probe); err != nil {
		return nil, false
	}
	if probe.Magic != MagicHeader || probe.Version != ProtocolVersion || probe.Action != "probe" {
		return nil, false
	}
	target := strings.TrimSpace(probe.TargetDeviceID)
	if target != "" && target != info.DeviceID {
		return nil, false
	}
	resp := AnnouncePacket{
		Magic:      MagicHeader,
		Version:    ProtocolVersion,
		Action:     "announce",
		DeviceID:   info.DeviceID,
		PCName:     info.PCName,
		Port:       info.Port,
		CertSHA256: info.CertSHA256,
	}
	data, err := json.Marshal(resp)
	if err != nil {
		return nil, false
	}
	return data, true
}

/**
 * Responder listens on a UDP port to answer LAN discovery probes from paired phones.
 * In USB-only mode (enabled=false), no UDP socket is bound on the LAN interface.
 */
type Responder struct {
	mu       sync.RWMutex
	udpPort  int
	identity ServerIdentity
	enabled  bool
	conn     *net.UDPConn
	wakeCh   chan struct{}
}

/**
 * NewResponder creates a LAN UDP discovery responder.
 */
func NewResponder(udpPort int, identity ServerIdentity, enabled bool) *Responder {
	return &Responder{
		udpPort:  udpPort,
		identity: identity,
		enabled:  enabled,
		wakeCh:   make(chan struct{}, 1),
	}
}

/**
 * SetEnabled toggles LAN UDP listening. Disabling immediately closes any active UDP socket.
 */
func (r *Responder) SetEnabled(enabled bool) {
	r.mu.Lock()
	changed := r.enabled != enabled
	r.enabled = enabled
	var connToClose *net.UDPConn
	if !enabled && r.conn != nil {
		connToClose = r.conn
		r.conn = nil
	}
	r.mu.Unlock()

	if connToClose != nil {
		_ = connToClose.Close()
	}
	if changed {
		select {
		case r.wakeCh <- struct{}{}:
		default:
		}
	}
}

/**
 * Run manages the UDP discovery listener lifecycle until ctx is canceled.
 */
func (r *Responder) Run(ctx context.Context) error {
	for {
		if ctx.Err() != nil {
			return nil
		}
		r.mu.RLock()
		active := r.enabled
		r.mu.RUnlock()

		if !active {
			select {
			case <-ctx.Done():
				return nil
			case <-r.wakeCh:
				continue
			}
		}

		if err := r.serveWhileEnabled(ctx); err != nil {
			if ctx.Err() != nil {
				return nil
			}
			log.Printf("discovery udp listener error: %v", err)
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(2 * time.Second):
			}
		}
	}
}

func (r *Responder) serveWhileEnabled(ctx context.Context) error {
	addr := &net.UDPAddr{IP: net.IPv4zero, Port: r.udpPort}
	conn, err := net.ListenUDP("udp4", addr)
	if err != nil {
		return fmt.Errorf("listen_udp_discovery: %w", err)
	}

	r.mu.Lock()
	if !r.enabled || ctx.Err() != nil {
		r.mu.Unlock()
		_ = conn.Close()
		return nil
	}
	r.conn = conn
	r.mu.Unlock()

	doneCh := make(chan struct{})
	defer func() {
		close(doneCh)
		r.mu.Lock()
		if r.conn == conn {
			r.conn = nil
		}
		r.mu.Unlock()
		_ = conn.Close()
	}()

	go func() {
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-doneCh:
		}
	}()

	buf := make([]byte, 2048)
	for {
		r.mu.RLock()
		stillEnabled := r.enabled
		id := r.identity
		r.mu.RUnlock()
		if !stillEnabled || ctx.Err() != nil {
			return nil
		}

		_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
		n, remote, err := conn.ReadFromUDP(buf)
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			r.mu.RLock()
			en := r.enabled
			r.mu.RUnlock()
			if !en {
				return nil
			}
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				continue
			}
			return err
		}

		if reply, ok := HandleProbePacket(buf[:n], id); ok {
			if _, werr := conn.WriteToUDP(reply, remote); werr != nil {
				log.Printf("discovery udp reply error to %s: %v", remote.String(), werr)
			}
		}
	}
}
