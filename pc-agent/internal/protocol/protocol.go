package protocol

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"
)

const (
	DefaultWSSPort       = 17890
	DefaultDiscoveryPort = 17891
	DefaultLocalUIPort   = 17892
	DefaultDedupCapacity = 500
	DefaultDedupTTL      = 60 * time.Second

	MaxTextCommitLen    = 20000
	MaxClipboardPushLen = 100000
	MaxMsgIDLen         = 64
	MaxKeyRepeat        = 50
)

const (
	TypeAuth          = "auth"
	TypeAuthOK        = "auth_ok"
	TypeAuthError     = "auth_error"
	TypeTextCommit    = "text_commit"
	TypeKeyAction     = "key_action"
	TypeClipboardPush = "clipboard_push"
	TypeAck           = "ack"
	TypePing          = "ping"
	TypePong          = "pong"
)

const (
	ModeUnicode        = "unicode"
	ModeClipboardPaste = "clipboard_paste"
)

const (
	ChannelUSB  = "usb"
	ChannelWiFi = "wifi"
)

const (
	AckOK    = "ok"
	AckDedup = "dedup"
	AckError = "error"
)

var validKeyActions = map[string]struct{}{
	"ENTER":       {},
	"BACKSPACE":   {},
	"TAB":         {},
	"ESC":         {},
	"CTRL_A":      {},
	"CTRL_C":      {},
	"CTRL_V":      {},
	"CTRL_Z":      {},
	"ARROW_UP":    {},
	"ARROW_DOWN":  {},
	"ARROW_LEFT":  {},
	"ARROW_RIGHT": {},
}

/**
 * Envelope represents the top-level WebSocket JSON frame shared by PC and Android.
 */
type Envelope struct {
	Type    string          `json:"type"`
	MsgID   string          `json:"msg_id"`
	TS      int64           `json:"ts"`
	Payload json.RawMessage `json:"payload,omitempty"`
}

/**
 * AuthPayload carries client credentials sent as the first frame after connect.
 */
type AuthPayload struct {
	ClientID   string `json:"client_id"`
	ClientName string `json:"client_name"`
	Token      string `json:"token"`
	Channel    string `json:"channel"`
}

/**
 * AuthOKPayload is returned by the PC agent upon successful authentication.
 */
type AuthOKPayload struct {
	DeviceID      string `json:"device_id"`
	PCName        string `json:"pc_name"`
	ServerVersion string `json:"server_version"`
}

/**
 * AuthErrorPayload describes an authentication failure.
 */
type AuthErrorPayload struct {
	Code   string `json:"code"`
	Detail string `json:"detail"`
}

/**
 * TextCommitPayload requests injecting a text string into the active Windows window.
 */
type TextCommitPayload struct {
	Text        string `json:"text"`
	Mode        string `json:"mode,omitempty"`
	AppendEnter bool   `json:"append_enter,omitempty"`
}

/**
 * KeyActionPayload requests pressing a special virtual key or chord.
 */
type KeyActionPayload struct {
	Key    string `json:"key"`
	Repeat int    `json:"repeat,omitempty"`
}

/**
 * ClipboardPushPayload writes text into the Windows clipboard without pasting.
 */
type ClipboardPushPayload struct {
	Text string `json:"text"`
}

/**
 * AckPayload acknowledges receipt and execution result for a specific msg_id.
 */
type AckPayload struct {
	RefMsgID  string `json:"ref_msg_id"`
	Status    string `json:"status"`
	ErrorCode string `json:"error_code,omitempty"`
	Detail    string `json:"detail,omitempty"`
}

/**
 * PairingQRPayload is encoded inside the PC pairing QR code.
 */
type PairingQRPayload struct {
	Version    int      `json:"v"`
	DeviceID   string   `json:"device_id"`
	PCName     string   `json:"pc_name"`
	Port       int      `json:"port"`
	Token      string   `json:"token"`
	CertSHA256 string   `json:"cert_sha256"`
	IPs        []string `json:"ips"`
}

/**
 * ParseEnvelope decodes and validates a raw JSON WebSocket frame.
 */
func ParseEnvelope(raw []byte) (Envelope, error) {
	var env Envelope
	if err := json.Unmarshal(raw, &env); err != nil {
		return Envelope{}, fmt.Errorf("invalid_json: %w", err)
	}
	env.Type = strings.TrimSpace(env.Type)
	env.MsgID = strings.TrimSpace(env.MsgID)
	if env.Type == "" {
		return Envelope{}, errors.New("missing_type")
	}
	if env.MsgID == "" || len(env.MsgID) > MaxMsgIDLen {
		return Envelope{}, errors.New("invalid_msg_id")
	}
	return env, nil
}

/**
 * NewEnvelope builds an outgoing Envelope with marshaled payload.
 */
func NewEnvelope(msgType, msgID string, tsMillis int64, payload any) (Envelope, error) {
	var raw json.RawMessage
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			return Envelope{}, err
		}
		raw = b
	}
	return Envelope{
		Type:    msgType,
		MsgID:   msgID,
		TS:      tsMillis,
		Payload: raw,
	}, nil
}

/**
 * ParseAuthPayload validates an incoming auth payload.
 */
func ParseAuthPayload(raw json.RawMessage) (AuthPayload, error) {
	var p AuthPayload
	if err := json.Unmarshal(raw, &p); err != nil {
		return AuthPayload{}, fmt.Errorf("invalid_auth_payload: %w", err)
	}
	p.ClientID = strings.TrimSpace(p.ClientID)
	p.ClientName = strings.TrimSpace(p.ClientName)
	p.Token = strings.TrimSpace(p.Token)
	p.Channel = strings.TrimSpace(p.Channel)
	if p.ClientID == "" || len(p.ClientID) > MaxMsgIDLen || !isSafeClientID(p.ClientID) || p.Token == "" {
		return AuthPayload{}, errors.New("missing_or_invalid_auth_fields")
	}
	if p.Channel != ChannelUSB && p.Channel != ChannelWiFi {
		return AuthPayload{}, errors.New("invalid_channel")
	}
	if p.ClientName == "" {
		p.ClientName = "Android Device"
	}
	return p, nil
}

func isSafeClientID(id string) bool {
	for i := 0; i < len(id); i++ {
		c := id[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
			c == '-' || c == '_' || c == '.' || c == ':' {
			continue
		}
		return false
	}
	return true
}

/**
 * ParseTextCommitPayload validates a text_commit payload and normalizes defaults.
 */
func ParseTextCommitPayload(raw json.RawMessage) (TextCommitPayload, error) {
	var p TextCommitPayload
	if err := json.Unmarshal(raw, &p); err != nil {
		return TextCommitPayload{}, fmt.Errorf("invalid_text_commit: %w", err)
	}
	if len([]rune(p.Text)) > MaxTextCommitLen {
		return TextCommitPayload{}, errors.New("text_too_long")
	}
	if p.Mode == "" {
		p.Mode = ModeUnicode
	}
	if p.Mode != ModeUnicode && p.Mode != ModeClipboardPaste {
		return TextCommitPayload{}, errors.New("invalid_text_mode")
	}
	return p, nil
}

/**
 * ParseKeyActionPayload validates a key_action payload and normalizes repeat count.
 */
func ParseKeyActionPayload(raw json.RawMessage) (KeyActionPayload, error) {
	var p KeyActionPayload
	if err := json.Unmarshal(raw, &p); err != nil {
		return KeyActionPayload{}, fmt.Errorf("invalid_key_action: %w", err)
	}
	p.Key = strings.ToUpper(strings.TrimSpace(p.Key))
	if _, ok := validKeyActions[p.Key]; !ok {
		return KeyActionPayload{}, errors.New("unsupported_key_action")
	}
	if p.Repeat == 0 {
		p.Repeat = 1
	}
	if p.Repeat < 1 || p.Repeat > MaxKeyRepeat {
		return KeyActionPayload{}, errors.New("invalid_key_repeat")
	}
	return p, nil
}

/**
 * ParseClipboardPushPayload validates a clipboard_push payload.
 */
func ParseClipboardPushPayload(raw json.RawMessage) (ClipboardPushPayload, error) {
	var p ClipboardPushPayload
	if err := json.Unmarshal(raw, &p); err != nil {
		return ClipboardPushPayload{}, fmt.Errorf("invalid_clipboard_push: %w", err)
	}
	if len([]rune(p.Text)) > MaxClipboardPushLen {
		return ClipboardPushPayload{}, errors.New("clipboard_text_too_long")
	}
	return p, nil
}

type dedupEntry struct {
	id        string
	expiresAt time.Time
}

/**
 * DedupCache tracks recently processed msg_id values with bounded capacity and TTL.
 */
type DedupCache struct {
	mu       sync.Mutex
	capacity int
	ttl      time.Duration
	now      func() time.Time
	entries  map[string]time.Time
	order    []dedupEntry
}

/**
 * NewDedupCache creates a bounded TTL deduplication cache with optional injectable clock.
 */
func NewDedupCache(capacity int, ttl time.Duration, nowFn func() time.Time) *DedupCache {
	if capacity <= 0 {
		capacity = DefaultDedupCapacity
	}
	if ttl <= 0 {
		ttl = DefaultDedupTTL
	}
	if nowFn == nil {
		nowFn = time.Now
	}
	return &DedupCache{
		capacity: capacity,
		ttl:      ttl,
		now:      nowFn,
		entries:  make(map[string]time.Time, capacity),
		order:    make([]dedupEntry, 0, capacity),
	}
}

/**
 * MarkIfNew returns true if msgID was NOT seen within TTL (and records it),
 * or false if msgID is a duplicate.
 */
func (c *DedupCache) MarkIfNew(msgID string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()

	now := c.now()
	c.pruneExpiredLocked(now)

	if exp, exists := c.entries[msgID]; exists && now.Before(exp) {
		return false
	}

	for len(c.entries) >= c.capacity && len(c.order) > 0 {
		oldest := c.order[0]
		c.order = c.order[1:]
		if exp, ok := c.entries[oldest.id]; ok && exp.Equal(oldest.expiresAt) {
			delete(c.entries, oldest.id)
		}
	}

	exp := now.Add(c.ttl)
	c.entries[msgID] = exp
	c.order = append(c.order, dedupEntry{id: msgID, expiresAt: exp})
	return true
}

/**
 * Len returns the current count of unexpired tracked message IDs.
 */
func (c *DedupCache) Len() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.pruneExpiredLocked(c.now())
	return len(c.entries)
}

func (c *DedupCache) pruneExpiredLocked(now time.Time) {
	for len(c.order) > 0 {
		head := c.order[0]
		if now.Before(head.expiresAt) {
			break
		}
		c.order = c.order[1:]
		if exp, ok := c.entries[head.id]; ok && exp.Equal(head.expiresAt) {
			delete(c.entries, head.id)
		}
	}
}
