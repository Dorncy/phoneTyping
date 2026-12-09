package transfer

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"phonetyping/pc-agent/internal/protocol"
)

type stubAuth struct {
	validClient string
	validToken  string
}

func (s stubAuth) AuthenticateClientToken(clientID, token string) bool {
	return clientID == s.validClient && token == s.validToken
}

func fixedTime() time.Time {
	return time.Date(2026, 12, 9, 16, 0, 0, 0, time.UTC)
}

type deterministicRand byte

func (r *deterministicRand) Read(p []byte) (int, error) {
	for i := range p {
		*r++
		p[i] = byte(*r)
	}
	return len(p), nil
}

func TestSanitizeFilenameAndResolveUniquePath(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"../../etc/passwd", "passwd"},
		{`C:\Windows\System32\evil.exe`, "evil.exe"},
		{"CON.txt", "_CON.txt"},
		{"CON.tar.gz", "_CON.tar.gz"},
		{"NUL.a.b", "_NUL.a.b"},
		{"nul", "_nul"},
		{"photo:01*?.jpg   ", "photo_01__.jpg"},
		{"旅行照片_2026.HEIC", "旅行照片_2026.HEIC"},
		{"...", "file"},
		{"", "file"},
	}
	for _, tc := range cases {
		if got := SanitizeFilename(tc.in); got != tc.want {
			t.Fatalf("SanitizeFilename(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}

	root := t.TempDir()
	// Flat default directory (organizeByType=false).
	p1, name1, err := ResolveUniquePath(root, "IMG_001.jpg", false, KindPhoto)
	if err != nil {
		t.Fatalf("ResolveUniquePath failed: %v", err)
	}
	if filepath.Dir(p1) != root || name1 != "IMG_001.jpg" {
		t.Fatalf("expected flat placement in root, got %q (%q)", p1, name1)
	}
	if err := os.WriteFile(p1, []byte("existing"), 0o600); err != nil {
		t.Fatalf("write collision file failed: %v", err)
	}
	p2, name2, err := ResolveUniquePath(root, "IMG_001.jpg", false, KindPhoto)
	if err != nil {
		t.Fatalf("ResolveUniquePath collision failed: %v", err)
	}
	if name2 != "IMG_001 (1).jpg" || p2 == p1 {
		t.Fatalf("expected deterministic conflict rename, got %q (%q)", p2, name2)
	}
}

func TestHTTPChunkedUploadResumeAndChecksumVerification(t *testing.T) {
	root := t.TempDir()
	var rng deterministicRand
	mgr := NewManager(Policy{
		ReceiveDir:     root,
		OrganizeByType: false,
		AllowPCToPhone: false,
		MaxFileBytes:   10 * 1024 * 1024,
	}, fixedTime, &rng, func(string) (uint64, error) {
		return 10 * 1024 * 1024 * 1024, nil
	})
	h := NewHTTPHandler(mgr, stubAuth{validClient: "android-1", validToken: "tok-123"})

	payload := bytes.Repeat([]byte("phoneTyping-media-chunk-"), 200)
	sum := sha256.Sum256(payload)
	sumHex := hex.EncodeToString(sum[:])

	// 1. Init upload.
	initBody, _ := json.Marshal(UploadInitRequest{
		Name: "IMG_999.jpg",
		Size: int64(len(payload)),
		Mime: "image/jpeg",
		Kind: KindPhoto,
	})
	reqInit := httptest.NewRequest(http.MethodPost, "/api/v1/transfer/upload/init", bytes.NewReader(initBody))
	reqInit.Header.Set("X-Client-ID", "android-1")
	reqInit.Header.Set("Authorization", "Bearer tok-123")
	recInit := httptest.NewRecorder()
	h.ServeHTTP(recInit, reqInit)
	if recInit.Code != http.StatusOK {
		t.Fatalf("upload init status=%d body=%s", recInit.Code, recInit.Body.String())
	}
	var initResp UploadInitResponse
	if err := json.Unmarshal(recInit.Body.Bytes(), &initResp); err != nil {
		t.Fatalf("decode init resp failed: %v", err)
	}

	// 2. Upload first half.
	mid := len(payload) / 2
	reqC1 := httptest.NewRequest(http.MethodPut, "/api/v1/transfer/upload/"+initResp.TransferID+"/chunk?offset=0", bytes.NewReader(payload[:mid]))
	reqC1.Header.Set("Authorization", "Bearer "+initResp.Ticket)
	recC1 := httptest.NewRecorder()
	h.ServeHTTP(recC1, reqC1)
	if recC1.Code != http.StatusOK {
		t.Fatalf("chunk 1 status=%d body=%s", recC1.Code, recC1.Body.String())
	}

	// 3. Re-init with resume_id and confirm accepted_offset == mid.
	resumeBody, _ := json.Marshal(UploadInitRequest{
		Name:     "IMG_999.jpg",
		Size:     int64(len(payload)),
		ResumeID: initResp.TransferID,
	})
	reqResume := httptest.NewRequest(http.MethodPost, "/api/v1/transfer/upload/init", bytes.NewReader(resumeBody))
	reqResume.Header.Set("X-Client-ID", "android-1")
	reqResume.Header.Set("Authorization", "Bearer tok-123")
	recResume := httptest.NewRecorder()
	h.ServeHTTP(recResume, reqResume)
	var resumeResp UploadInitResponse
	_ = json.Unmarshal(recResume.Body.Bytes(), &resumeResp)
	if resumeResp.AcceptedOffset != int64(mid) {
		t.Fatalf("resume accepted_offset=%d, want %d", resumeResp.AcceptedOffset, mid)
	}

	// 4. Upload second half using refreshed ticket.
	reqC2 := httptest.NewRequest(http.MethodPut, "/api/v1/transfer/upload/"+initResp.TransferID+"/chunk?offset="+itoa64(int64(mid)), bytes.NewReader(payload[mid:]))
	reqC2.Header.Set("Authorization", "Bearer "+resumeResp.Ticket)
	recC2 := httptest.NewRecorder()
	h.ServeHTTP(recC2, reqC2)
	if recC2.Code != http.StatusOK {
		t.Fatalf("chunk 2 status=%d body=%s", recC2.Code, recC2.Body.String())
	}

	// 5. Complete with valid SHA-256.
	reqDone := httptest.NewRequest(http.MethodPost, "/api/v1/transfer/upload/"+initResp.TransferID+"/complete", strings.NewReader(`{"sha256":"`+sumHex+`"}`))
	reqDone.Header.Set("Authorization", "Bearer "+resumeResp.Ticket)
	recDone := httptest.NewRecorder()
	h.ServeHTTP(recDone, reqDone)
	if recDone.Code != http.StatusOK {
		t.Fatalf("complete status=%d body=%s", recDone.Code, recDone.Body.String())
	}

	savedBytes, err := os.ReadFile(filepath.Join(root, "IMG_999.jpg"))
	if err != nil || !bytes.Equal(savedBytes, payload) {
		t.Fatalf("saved file mismatch: err=%v len=%d", err, len(savedBytes))
	}
}

func TestChecksumMismatchDeletesPartFileAndRejects(t *testing.T) {
	root := t.TempDir()
	var rng deterministicRand
	mgr := NewManager(Policy{
		ReceiveDir: root,
	}, fixedTime, &rng, func(string) (uint64, error) { return 10 << 30, nil })
	h := NewHTTPHandler(mgr, stubAuth{validClient: "android-1", validToken: "tok-123"})

	payload := []byte("corrupted-video-bytes")
	initResp, err := mgr.InitUpload("android-1", UploadInitRequest{Name: "clip.mp4", Size: int64(len(payload)), Kind: KindVideo})
	if err != nil {
		t.Fatalf("InitUpload failed: %v", err)
	}
	if _, _, err := mgr.WriteChunk(initResp.TransferID, initResp.Ticket, 0, bytes.NewReader(payload)); err != nil {
		t.Fatalf("WriteChunk failed: %v", err)
	}

	wrongHash := strings.Repeat("a", 64)
	reqDone := httptest.NewRequest(http.MethodPost, "/api/v1/transfer/upload/"+initResp.TransferID+"/complete", strings.NewReader(`{"sha256":"`+wrongHash+`"}`))
	reqDone.Header.Set("Authorization", "Bearer "+initResp.Ticket)
	recDone := httptest.NewRecorder()
	h.ServeHTTP(recDone, reqDone)
	if recDone.Code != http.StatusUnprocessableEntity {
		t.Fatalf("expected 422 on checksum mismatch, got %d", recDone.Code)
	}
	entries, _ := os.ReadDir(root)
	if len(entries) != 0 {
		t.Fatalf("expected .part file deleted on checksum mismatch, found %d entries", len(entries))
	}
}

func TestPCToPhoneDisabledByDefaultAndRangeDownloadWhenEnabled(t *testing.T) {
	root := t.TempDir()
	srcFile := filepath.Join(t.TempDir(), "report.pdf")
	content := []byte("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
	if err := os.WriteFile(srcFile, content, 0o600); err != nil {
		t.Fatalf("write src failed: %v", err)
	}

	var rng deterministicRand
	mgr := NewManager(Policy{
		ReceiveDir:     root,
		AllowPCToPhone: false,
	}, fixedTime, &rng, func(string) (uint64, error) { return 10 << 30, nil })

	// Must refuse while disabled by default.
	if _, err := mgr.CreateDownloadOffer("android-1", []string{srcFile}); !errors.Is(err, ErrPCToPhoneDisabled) {
		t.Fatalf("expected ErrPCToPhoneDisabled, got %v", err)
	}

	// Enable PC -> Phone explicitly.
	_, _ = mgr.UpdatePolicy(root, false, false, true)
	offer, err := mgr.CreateDownloadOffer("android-1", []string{srcFile})
	if err != nil || len(offer.Items) != 1 {
		t.Fatalf("CreateDownloadOffer failed: err=%v items=%d", err, len(offer.Items))
	}

	h := NewHTTPHandler(mgr, stubAuth{validClient: "android-1", validToken: "tok-123"})
	tid := offer.Items[0].TransferID

	// Cross-client status spoof must be ignored.
	mgr.HandleRemoteStatus("evil-client", protocol.TransferStatusPayload{
		TransferID: tid,
		State:      StateCancelled,
	})
	if !mgr.IsDownloadActive(tid) {
		t.Fatal("spoofed status from different client should not cancel download")
	}

	// Failed download status from owning client must retain entry for Range resume retry.
	mgr.HandleRemoteStatus("android-1", protocol.TransferStatusPayload{
		TransferID: tid,
		State:      StateFailed,
		BytesDone:  10,
		ErrorCode:  "network_drop",
	})
	if !mgr.IsDownloadActive(tid) {
		t.Fatal("download entry must remain active after transient failure for Range resume")
	}

	// Range download from byte 10 to end.
	reqRange := httptest.NewRequest(http.MethodGet, "/api/v1/transfer/download/"+tid, nil)
	reqRange.Header.Set("Authorization", "Bearer "+offer.Ticket)
	reqRange.Header.Set("X-Client-ID", "android-1")
	reqRange.Header.Set("Range", "bytes=10-")
	recRange := httptest.NewRecorder()
	h.ServeHTTP(recRange, reqRange)
	if recRange.Code != http.StatusPartialContent {
		t.Fatalf("expected 206 Partial Content, got %d (%s)", recRange.Code, recRange.Body.String())
	}
	gotBody, _ := io.ReadAll(recRange.Body)
	if !bytes.Equal(gotBody, content[10:]) {
		t.Fatalf("range body mismatch: got %q want %q", string(gotBody), string(content[10:]))
	}

	// Disabling PC -> Phone immediately revokes downloads and blocks further requests with 403.
	_, revoked := mgr.UpdatePolicy(root, false, false, false)
	if len(revoked) != 1 || revoked[0].TransferID != tid {
		t.Fatalf("expected revoked download entry for %s, got %+v", tid, revoked)
	}
	reqBlocked := httptest.NewRequest(http.MethodGet, "/api/v1/transfer/download/"+tid, nil)
	reqBlocked.Header.Set("Authorization", "Bearer "+offer.Ticket)
	recBlocked := httptest.NewRecorder()
	h.ServeHTTP(recBlocked, reqBlocked)
	if recBlocked.Code != http.StatusForbidden {
		t.Fatalf("expected 403 after disabling pc_to_phone, got %d", recBlocked.Code)
	}
}

func TestClientResumeIDAndExpiredSessionPruningAndMediaMIME(t *testing.T) {
	root := t.TempDir()
	now := fixedTime()
	var rng deterministicRand
	mgr := NewManager(Policy{
		ReceiveDir:     root,
		AllowPCToPhone: true,
	}, func() time.Time { return now }, &rng, func(string) (uint64, error) { return 10 << 30, nil })
	defer mgr.Close()

	// H-1: Client supplies deterministic client-side resume_id, then retries with the same resume_id.
	init1, err := mgr.InitUpload("android-1", UploadInitRequest{
		Name:     "vacation.heic",
		Size:     20,
		ResumeID: "client-hash-resume-001",
	})
	if err != nil {
		t.Fatalf("InitUpload 1 failed: %v", err)
	}
	if _, _, err := mgr.WriteChunk(init1.TransferID, init1.Ticket, 0, strings.NewReader("0123456789")); err != nil {
		t.Fatalf("WriteChunk 1 failed: %v", err)
	}

	init2, err := mgr.InitUpload("android-1", UploadInitRequest{
		Name:     "vacation.heic",
		Size:     20,
		ResumeID: "client-hash-resume-001",
	})
	if err != nil {
		t.Fatalf("InitUpload resume by client resume_id failed: %v", err)
	}
	if init2.TransferID != init1.TransferID || init2.AcceptedOffset != 10 {
		t.Fatalf("expected resume match (id=%s offset=10), got id=%s offset=%d", init1.TransferID, init2.TransferID, init2.AcceptedOffset)
	}

	// H-2: Advance clock past 30-min TTL and verify PruneExpiredSessions closes handle and removes .part.
	now = now.Add(35 * time.Minute)
	if pruned := mgr.PruneExpiredSessions(); pruned != 1 {
		t.Fatalf("expected 1 expired upload pruned, got %d", pruned)
	}
	entries, _ := os.ReadDir(root)
	if len(entries) != 0 {
		t.Fatalf("expected expired .part deleted, found %d files", len(entries))
	}

	// M-1: Verify HEIC and MKV MIME detection.
	if got := detectMediaMime("IMG_1.HEIC"); got != "image/heic" {
		t.Fatalf("expected image/heic, got %q", got)
	}
	if got := detectMediaMime("movie.mkv"); got != "video/x-matroska" {
		t.Fatalf("expected video/x-matroska, got %q", got)
	}
}

func TestOfflineCustomReceiveDirDoesNotResetPolicy(t *testing.T) {
	customDir := `Z:\OfflineExternal\PhoneMedia`
	var rng deterministicRand
	mgr := NewManager(Policy{
		ReceiveDir:           customDir,
		ReceiveDirCustomized: true,
	}, fixedTime, &rng, func(string) (uint64, error) {
		return 0, errors.New("drive offline")
	})

	_, err := mgr.InitUpload("android-1", UploadInitRequest{Name: "a.jpg", Size: 100})
	if !errors.Is(err, ErrReceiveDirUnavailable) {
		t.Fatalf("expected ErrReceiveDirUnavailable, got %v", err)
	}
	if got := mgr.Policy().ReceiveDir; got != customDir {
		t.Fatalf("ReceiveDir was unexpectedly mutated: got %q want %q", got, customDir)
	}
}

func itoa64(v int64) string {
	b, _ := json.Marshal(v)
	return string(b)
}
