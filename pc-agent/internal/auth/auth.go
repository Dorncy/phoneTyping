package auth

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	certFileName    = "server.crt.pem"
	keyFileName     = "server.key.pem"
	stateFileName   = "trusted_devices.json"
	tokenByteLength = 24
)

/**
 * TrustedDevice stores a paired Android client authorized to connect to this PC.
 */
type TrustedDevice struct {
	ClientID    string    `json:"client_id"`
	ClientName  string    `json:"client_name"`
	Token       string    `json:"token"`
	LastChannel string    `json:"last_channel"`
	PairedAt    time.Time `json:"paired_at"`
	LastSeenAt  time.Time `json:"last_seen_at"`
}

type persistedState struct {
	DeviceID       string                   `json:"device_id"`
	PairingToken   string                   `json:"pairing_token"`
	TrustedDevices map[string]TrustedDevice `json:"trusted_devices"`
}

/**
 * Manager manages persistent TLS identity, certificate fingerprint, pairing token,
 * and trusted Android client authorizations.
 */
type Manager struct {
	mu           sync.RWMutex
	dataDir      string
	pcName       string
	randSource   io.Reader
	now          func() time.Time
	tlsCert      tls.Certificate
	certSHA256   string
	state        persistedState
}

/**
 * DefaultDataDir resolves the per-user configuration directory under %APPDATA%\phoneTyping.
 */
func DefaultDataDir() (string, error) {
	base, err := os.UserConfigDir()
	if err != nil {
		return "", fmt.Errorf("resolve_config_dir: %w", err)
	}
	return filepath.Join(base, "phoneTyping"), nil
}

/**
 * NewManager loads or creates persistent identity, ECDSA P-256 self-signed TLS certificate,
 * and trusted device records in dataDir.
 */
func NewManager(dataDir, pcName string, randSource io.Reader, nowFn func() time.Time) (*Manager, error) {
	if dataDir == "" {
		return nil, errors.New("empty_data_dir")
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, fmt.Errorf("create_data_dir: %w", err)
	}
	if strings.TrimSpace(pcName) == "" {
		host, err := os.Hostname()
		if err != nil || strings.TrimSpace(host) == "" {
			host = "Windows-PC"
		}
		pcName = host
	}
	if randSource == nil {
		randSource = rand.Reader
	}
	if nowFn == nil {
		nowFn = time.Now
	}

	m := &Manager{
		dataDir:    dataDir,
		pcName:     pcName,
		randSource: randSource,
		now:        nowFn,
	}

	if err := m.loadOrInitState(); err != nil {
		return nil, err
	}
	if err := m.loadOrCreateCert(); err != nil {
		return nil, err
	}
	return m, nil
}

/**
 * DeviceID returns the persistent unique identifier for this PC agent.
 */
func (m *Manager) DeviceID() string {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.state.DeviceID
}

/**
 * PCName returns the display name of this PC.
 */
func (m *Manager) PCName() string {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.pcName
}

/**
 * PairingToken returns the active pairing token embedded in the QR code.
 */
func (m *Manager) PairingToken() string {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.state.PairingToken
}

/**
 * CertSHA256 returns the uppercase 64-char hex SHA-256 fingerprint of the leaf TLS certificate.
 */
func (m *Manager) CertSHA256() string {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.certSHA256
}

/**
 * TLSConfig returns a TLS configuration configured with the persistent self-signed certificate.
 */
func (m *Manager) TLSConfig() *tls.Config {
	m.mu.RLock()
	cert := m.tlsCert
	m.mu.RUnlock()
	return &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{cert},
	}
}

/**
 * Authenticate validates client credentials against either the active pairing token
 * or a previously trusted device record. On success, the device is persisted/updated.
 */
func (m *Manager) Authenticate(clientID, clientName, token, channel string) (TrustedDevice, bool, error) {
	clientID = strings.TrimSpace(clientID)
	token = strings.TrimSpace(token)
	if clientID == "" || token == "" {
		return TrustedDevice{}, false, nil
	}

	m.mu.Lock()
	defer m.mu.Unlock()

	now := m.now().UTC()
	existing, known := m.state.TrustedDevices[clientID]
	matchedTrusted := known && constantTimeEqual(existing.Token, token)
	matchedPairing := constantTimeEqual(m.state.PairingToken, token)

	if !matchedTrusted && !matchedPairing {
		return TrustedDevice{}, false, nil
	}

	if strings.TrimSpace(clientName) == "" {
		if known && existing.ClientName != "" {
			clientName = existing.ClientName
		} else {
			clientName = "Android Device"
		}
	}

	pairedAt := now
	if known && !existing.PairedAt.IsZero() {
		pairedAt = existing.PairedAt
	}

	device := TrustedDevice{
		ClientID:    clientID,
		ClientName:  clientName,
		Token:       token,
		LastChannel: channel,
		PairedAt:    pairedAt,
		LastSeenAt:  now,
	}
	m.state.TrustedDevices[clientID] = device
	if err := m.saveStateLocked(); err != nil {
		return TrustedDevice{}, false, err
	}
	return device, true, nil
}

/**
 * AuthenticateClientToken verifies that clientID is an already-trusted device presenting its valid token.
 * Used by the HTTPS transfer data plane without mutating trust state.
 */
func (m *Manager) AuthenticateClientToken(clientID, token string) bool {
	clientID = strings.TrimSpace(clientID)
	token = strings.TrimSpace(token)
	if clientID == "" || token == "" {
		return false
	}
	m.mu.RLock()
	defer m.mu.RUnlock()
	existing, known := m.state.TrustedDevices[clientID]
	if !known {
		return false
	}
	return constantTimeEqual(existing.Token, token) || constantTimeEqual(m.state.PairingToken, token)
}

/**
 * ListTrustedDevices returns all trusted devices sorted deterministically by ClientID.
 */
func (m *Manager) ListTrustedDevices() []TrustedDevice {
	m.mu.RLock()
	defer m.mu.RUnlock()

	list := make([]TrustedDevice, 0, len(m.state.TrustedDevices))
	for _, d := range m.state.TrustedDevices {
		list = append(list, d)
	}
	sort.Slice(list, func(i, j int) bool {
		if list[i].ClientID != list[j].ClientID {
			return list[i].ClientID < list[j].ClientID
		}
		return list[i].ClientName < list[j].ClientName
	})
	return list
}

/**
 * RevokeDevice removes a trusted device so its token is no longer accepted.
 * If the revoked device used the active pairing token, the pairing token is
 * automatically rotated so the revoked device cannot immediately re-pair.
 */
func (m *Manager) RevokeDevice(clientID string) (bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	dev, ok := m.state.TrustedDevices[clientID]
	if !ok {
		return false, nil
	}
	delete(m.state.TrustedDevices, clientID)
	if constantTimeEqual(dev.Token, m.state.PairingToken) {
		newTok, err := m.generateTokenLocked()
		if err != nil {
			m.state.TrustedDevices[clientID] = dev
			return false, err
		}
		m.state.PairingToken = newTok
	}
	if err := m.saveStateLocked(); err != nil {
		return false, err
	}
	return true, nil
}

/**
 * RotatePairingToken generates and persists a brand-new pairing token.
 * Existing trusted devices continue to authenticate with their own stored tokens.
 */
func (m *Manager) RotatePairingToken() (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	tok, err := m.generateTokenLocked()
	if err != nil {
		return "", err
	}
	m.state.PairingToken = tok
	if err := m.saveStateLocked(); err != nil {
		return "", err
	}
	return tok, nil
}

func (m *Manager) loadOrInitState() error {
	path := filepath.Join(m.dataDir, stateFileName)
	data, err := os.ReadFile(path)
	if err == nil {
		var st persistedState
		if jsonErr := json.Unmarshal(data, &st); jsonErr == nil && st.DeviceID != "" && st.PairingToken != "" {
			if st.TrustedDevices == nil {
				st.TrustedDevices = make(map[string]TrustedDevice)
			}
			m.state = st
			return nil
		}
	}

	deviceID, err := m.generateUUIDLocked()
	if err != nil {
		return err
	}
	token, err := m.generateTokenLocked()
	if err != nil {
		return err
	}
	m.state = persistedState{
		DeviceID:       deviceID,
		PairingToken:   token,
		TrustedDevices: make(map[string]TrustedDevice),
	}
	return m.saveStateLocked()
}

func (m *Manager) saveStateLocked() error {
	path := filepath.Join(m.dataDir, stateFileName)
	data, err := json.MarshalIndent(m.state, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal_state: %w", err)
	}
	tmpPath := path + ".tmp"
	if err := os.WriteFile(tmpPath, data, 0o600); err != nil {
		return fmt.Errorf("write_state_tmp: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("commit_state: %w", err)
	}
	return nil
}

func (m *Manager) loadOrCreateCert() error {
	certPath := filepath.Join(m.dataDir, certFileName)
	keyPath := filepath.Join(m.dataDir, keyFileName)

	certPEM, certErr := os.ReadFile(certPath)
	keyPEM, keyErr := os.ReadFile(keyPath)
	if certErr == nil && keyErr == nil {
		if pair, err := tls.X509KeyPair(certPEM, keyPEM); err == nil && len(pair.Certificate) > 0 {
			m.tlsCert = pair
			m.certSHA256 = ComputeCertSHA256Hex(pair.Certificate[0])
			return nil
		}
	}

	priv, err := ecdsa.GenerateKey(elliptic.P256(), m.randSource)
	if err != nil {
		return fmt.Errorf("generate_ecdsa_key: %w", err)
	}

	serialLimit := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(m.randSource, serialLimit)
	if err != nil {
		return fmt.Errorf("generate_cert_serial: %w", err)
	}

	now := m.now().UTC()
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   "phoneTyping-" + m.state.DeviceID,
			Organization: []string{"phoneTyping"},
		},
		NotBefore:             now.Add(-24 * time.Hour),
		NotAfter:              now.AddDate(10, 0, 0),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		DNSNames:              []string{"localhost", m.pcName},
	}

	derBytes, err := x509.CreateCertificate(m.randSource, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		return fmt.Errorf("create_self_signed_cert: %w", err)
	}

	privBytes, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		return fmt.Errorf("marshal_ecdsa_key: %w", err)
	}

	certOut := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: derBytes})
	keyOut := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: privBytes})

	if err := os.WriteFile(certPath, certOut, 0o600); err != nil {
		return fmt.Errorf("write_cert: %w", err)
	}
	if err := os.WriteFile(keyPath, keyOut, 0o600); err != nil {
		return fmt.Errorf("write_key: %w", err)
	}

	pair, err := tls.X509KeyPair(certOut, keyOut)
	if err != nil {
		return fmt.Errorf("load_generated_keypair: %w", err)
	}
	m.tlsCert = pair
	m.certSHA256 = ComputeCertSHA256Hex(derBytes)
	return nil
}

func (m *Manager) generateTokenLocked() (string, error) {
	buf := make([]byte, tokenByteLength)
	if _, err := io.ReadFull(m.randSource, buf); err != nil {
		return "", fmt.Errorf("generate_token: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(buf), nil
}

func (m *Manager) generateUUIDLocked() (string, error) {
	buf := make([]byte, 16)
	if _, err := io.ReadFull(m.randSource, buf); err != nil {
		return "", fmt.Errorf("generate_device_id: %w", err)
	}
	buf[6] = (buf[6] & 0x0f) | 0x40
	buf[8] = (buf[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		buf[0:4], buf[4:6], buf[6:8], buf[8:10], buf[10:16]), nil
}

/**
 * ComputeCertSHA256Hex returns the uppercase SHA-256 hex fingerprint of a DER certificate.
 */
func ComputeCertSHA256Hex(der []byte) string {
	sum := sha256.Sum256(der)
	return strings.ToUpper(hex.EncodeToString(sum[:]))
}

func constantTimeEqual(a, b string) bool {
	if len(a) == 0 || len(a) != len(b) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1
}
