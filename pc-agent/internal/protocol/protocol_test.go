package protocol

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestParseEnvelopeAndPayloads(t *testing.T) {
	raw := []byte(`{"type":"text_commit","msg_id":"m-1","ts":1700000000,"payload":{"text":"你好世界","append_enter":true}}`)
	env, err := ParseEnvelope(raw)
	if err != nil {
		t.Fatalf("unexpected error parsing valid envelope: %v", err)
	}
	if env.Type != TypeTextCommit || env.MsgID != "m-1" {
		t.Fatalf("unexpected envelope fields: %+v", env)
	}

	tc, err := ParseTextCommitPayload(env.Payload)
	if err != nil {
		t.Fatalf("unexpected error parsing text_commit: %v", err)
	}
	if tc.Mode != ModeUnicode || !tc.AppendEnter || tc.Text != "你好世界" {
		t.Fatalf("unexpected text_commit payload: %+v", tc)
	}

	if _, err := ParseEnvelope([]byte(`{"type":"","msg_id":"x"}`)); err == nil {
		t.Fatal("expected error for empty type")
	}
	if _, err := ParseEnvelope([]byte(`{"type":"ping","msg_id":""}`)); err == nil {
		t.Fatal("expected error for empty msg_id")
	}
	if _, err := ParseTextCommitPayload(json.RawMessage(`{"text":"ok","mode":"invalid"}`)); err == nil {
		t.Fatal("expected error for invalid text mode")
	}
	if _, err := ParseTextCommitPayload(json.RawMessage(`{"text":"` + strings.Repeat("a", MaxTextCommitLen+1) + `"}`)); err == nil {
		t.Fatal("expected error for oversized text")
	}
}

func TestParseAuthAndKeyAction(t *testing.T) {
	auth, err := ParseAuthPayload(json.RawMessage(`{"client_id":"c1","token":"tok","channel":"usb"}`))
	if err != nil {
		t.Fatalf("expected valid auth payload, got %v", err)
	}
	if auth.ClientName != "Android Device" {
		t.Fatalf("expected default client name, got %q", auth.ClientName)
	}
	if _, err := ParseAuthPayload(json.RawMessage(`{"client_id":"c1","token":"tok","channel":"bluetooth"}`)); err == nil {
		t.Fatal("expected error for invalid channel")
	}
	if _, err := ParseAuthPayload(json.RawMessage(`{"client_id":"bad\"onclick=x","token":"tok","channel":"wifi"}`)); err == nil {
		t.Fatal("expected error for unsafe client_id characters")
	}

	ka, err := ParseKeyActionPayload(json.RawMessage(`{"key":"enter"}`))
	if err != nil {
		t.Fatalf("expected valid key action, got %v", err)
	}
	if ka.Key != "ENTER" || ka.Repeat != 1 {
		t.Fatalf("unexpected normalized key action: %+v", ka)
	}
	if _, err := ParseKeyActionPayload(json.RawMessage(`{"key":"CTRL_ALT_DEL"}`)); err == nil {
		t.Fatal("expected error for unsupported key action")
	}
	if _, err := ParseKeyActionPayload(json.RawMessage(`{"key":"ENTER","repeat":999}`)); err == nil {
		t.Fatal("expected error for repeat exceeding limit")
	}
}

func TestDedupCacheTTLAndCapacity(t *testing.T) {
	current := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	cache := NewDedupCache(2, 10*time.Second, func() time.Time { return current })

	if !cache.MarkIfNew("id-1") {
		t.Fatal("expected id-1 to be new")
	}
	if cache.MarkIfNew("id-1") {
		t.Fatal("expected id-1 to be detected as duplicate")
	}
	if !cache.MarkIfNew("id-2") {
		t.Fatal("expected id-2 to be new")
	}
	// Capacity is 2; adding id-3 must evict id-1.
	if !cache.MarkIfNew("id-3") {
		t.Fatal("expected id-3 to be new")
	}
	if cache.Len() != 2 {
		t.Fatalf("expected cache len 2, got %d", cache.Len())
	}
	if !cache.MarkIfNew("id-1") {
		t.Fatal("expected evicted id-1 to be treated as new again")
	}

	// Advance clock past TTL; existing entries must expire.
	current = current.Add(11 * time.Second)
	if !cache.MarkIfNew("id-3") {
		t.Fatal("expected expired id-3 to be treated as new")
	}
	if cache.Len() != 1 {
		t.Fatalf("expected cache len 1 after TTL expiration, got %d", cache.Len())
	}
}
