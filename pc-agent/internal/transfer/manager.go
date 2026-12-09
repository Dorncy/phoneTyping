package transfer

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"hash"
	"io"
	"mime"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"phonetyping/pc-agent/internal/protocol"
)

const (
	DirectionPhoneToPC = "phone_to_pc"
	DirectionPCToPhone = "pc_to_phone"

	StateQueued       = "queued"
	StateTransferring = "transferring"
	StateVerifying    = "verifying"
	StateCompleted    = "completed"
	StateFailed       = "failed"
	StateCancelled    = "cancelled"

	defaultTicketTTL         = 30 * time.Minute
	stalePartMaxAge          = 24 * time.Hour
	maxTrackedTransferItems  = 200
	maxConcurrentClientUploads = 8
)

var (
	ErrPCToPhoneDisabled     = errors.New("pc_to_phone_disabled")
	ErrReceiveDirUnavailable = errors.New("receive_dir_unavailable")
	ErrInsufficientDiskSpace = errors.New("insufficient_disk_space")
	ErrFileTooLarge          = errors.New("file_too_large")
	ErrTooManyActiveUploads  = errors.New("too_many_active_uploads")
	ErrInvalidTicket         = errors.New("invalid_transfer_ticket")
	ErrTransferNotFound      = errors.New("transfer_not_found")
	ErrOffsetMismatch        = errors.New("chunk_offset_mismatch")
	ErrChecksumMismatch      = errors.New("checksum_mismatch")
	ErrIncompleteUpload      = errors.New("incomplete_upload")
	ErrMissingChecksum       = errors.New("missing_checksum")
	ErrChunkTooLarge         = errors.New("chunk_too_large")
)

var mediaMimeOverrides = map[string]string{
	".jpg":  "image/jpeg",
	".jpeg": "image/jpeg",
	".png":  "image/png",
	".gif":  "image/gif",
	".webp": "image/webp",
	".heic": "image/heic",
	".heif": "image/heif",
	".avif": "image/avif",
	".bmp":  "image/bmp",
	".dng":  "image/x-adobe-dng",
	".mp4":  "video/mp4",
	".mov":  "video/quicktime",
	".mkv":  "video/x-matroska",
	".webm": "video/webm",
	".m4v":  "video/x-m4v",
	".3gp":  "video/3gpp",
	".avi":  "video/x-msvideo",
}

var validRemoteTransferStates = map[string]struct{}{
	StateQueued:       {},
	StateTransferring: {},
	StateVerifying:    {},
	StateCompleted:    {},
	StateFailed:       {},
	StateCancelled:    {},
}

/**
 * Policy controls active transfer capabilities, limits, and the PC receive directory.
 */
type Policy struct {
	PhoneToPC            bool   `json:"phone_to_pc"`
	AllowPCToPhone       bool   `json:"allow_pc_to_phone"`
	ReceiveDir           string `json:"receive_dir"`
	ReceiveDirCustomized bool   `json:"receive_dir_customized"`
	OrganizeByType       bool   `json:"organize_by_type"`
	MaxFileBytes         int64  `json:"max_file_bytes"`
	ChunkSizeBytes       int64  `json:"chunk_size_bytes"`
	DiskReserveBytes     int64  `json:"disk_reserve_bytes"`
}

/**
 * TransferItem is the UI-facing snapshot of an active or recent transfer job.
 */
type TransferItem struct {
	TransferID string `json:"transfer_id"`
	BatchID    string `json:"batch_id,omitempty"`
	ClientID   string `json:"client_id,omitempty"`
	Direction  string `json:"direction"`
	Name       string `json:"name"`
	Kind       string `json:"kind"`
	Mime       string `json:"mime"`
	State      string `json:"state"`
	BytesDone  int64  `json:"bytes_done"`
	TotalBytes int64  `json:"total_bytes"`
	SavedPath  string `json:"saved_path,omitempty"`
	SHA256     string `json:"sha256,omitempty"`
	ErrorCode  string `json:"error_code,omitempty"`
	UpdatedAt  string `json:"updated_at"`
}

/**
 * UploadInitRequest describes an incoming Phone-to-PC upload initialization request.
 */
type UploadInitRequest struct {
	Name     string `json:"name"`
	Size     int64  `json:"size"`
	Mime     string `json:"mime"`
	Kind     string `json:"kind"`
	SHA256   string `json:"sha256,omitempty"`
	ResumeID string `json:"resume_id,omitempty"`
}

/**
 * UploadInitResponse returns the assigned transfer ID, short-lived ticket, and resume offset.
 */
type UploadInitResponse struct {
	TransferID     string `json:"transfer_id"`
	Ticket         string `json:"ticket"`
	AcceptedOffset int64  `json:"accepted_offset"`
	ChunkSizeBytes int64  `json:"chunk_size_bytes"`
	SavedName      string `json:"saved_name"`
}

/**
 * UploadCompleteResponse confirms verified completion and final storage location.
 */
type UploadCompleteResponse struct {
	TransferID string `json:"transfer_id"`
	SavedName  string `json:"saved_name"`
	SavedPath  string `json:"saved_path"`
	BytesDone  int64  `json:"bytes_done"`
	SHA256     string `json:"sha256"`
}

/**
 * DownloadFileInfo describes a verified, whitelisted local file ready for streaming to Android.
 */
type DownloadFileInfo struct {
	TransferID string
	FilePath   string
	Name       string
	Mime       string
	Size       int64
	SHA256     string
}

type uploadSession struct {
	id             string
	resumeKey      string
	clientID       string
	ticket         string
	expiresAt      time.Time
	name           string
	kind           string
	mime           string
	totalBytes     int64
	bytesDone      int64
	expectedSHA256 string
	partPath       string
	finalPath      string
	file           *os.File
	hasher         hash.Hash
}

/**
 * RevokedDownload identifies a PC-to-Phone transfer cancelled by a policy change.
 */
type RevokedDownload struct {
	TransferID string
	ClientID   string
}

type downloadEntry struct {
	id         string
	batchID    string
	clientID   string
	ticket     string
	expiresAt  time.Time
	filePath   string
	name       string
	kind       string
	mime       string
	size       int64
	sha256Hex  string
}

/**
 * EventListener receives real-time transfer item snapshots for UI and WebSocket status broadcasting.
 */
type EventListener func(item TransferItem)

/**
 * Manager coordinates bidirectional chunked media/file transfers with strict security invariants.
 */
type Manager struct {
	mu          sync.Mutex
	policy      Policy
	now         func() time.Time
	randReader  io.Reader
	diskSpaceFn func(dir string) (uint64, error)
	onEvent     EventListener

	uploads        map[string]*uploadSession
	uploadByResume map[string]string
	downloads      map[string]*downloadEntry
	items          map[string]*TransferItem
	itemOrder      []string
}

/**
 * NewManager creates a transfer Manager with optional deterministic clock, random source, and disk checker.
 */
func NewManager(
	policy Policy,
	nowFn func() time.Time,
	randReader io.Reader,
	diskSpaceFn func(dir string) (uint64, error),
) *Manager {
	if policy.MaxFileBytes <= 0 {
		policy.MaxFileBytes = protocol.DefaultTransferMaxFileSize
	}
	if policy.ChunkSizeBytes <= 0 || policy.ChunkSizeBytes > protocol.MaxTransferChunkSize {
		policy.ChunkSizeBytes = protocol.DefaultTransferChunkSize
	}
	if policy.DiskReserveBytes < 0 {
		policy.DiskReserveBytes = 0
	}
	if policy.DiskReserveBytes == 0 {
		policy.DiskReserveBytes = protocol.DefaultDiskReserveBytes
	}
	policy.PhoneToPC = true
	if nowFn == nil {
		nowFn = time.Now
	}
	if randReader == nil {
		randReader = rand.Reader
	}
	if diskSpaceFn == nil {
		diskSpaceFn = AvailableDiskBytes
	}
	return &Manager{
		policy:         policy,
		now:            nowFn,
		randReader:     randReader,
		diskSpaceFn:    diskSpaceFn,
		uploads:        make(map[string]*uploadSession),
		uploadByResume: make(map[string]string),
		downloads:      make(map[string]*downloadEntry),
		items:          make(map[string]*TransferItem),
	}
}

/**
 * Close gracefully closes all open upload file handles during application shutdown.
 */
func (m *Manager) Close() {
	m.mu.Lock()
	defer m.mu.Unlock()
	for id, sess := range m.uploads {
		if sess.file != nil {
			_ = sess.file.Close()
			sess.file = nil
		}
		if sess.resumeKey != "" {
			delete(m.uploadByResume, sess.resumeKey)
		}
		delete(m.uploads, id)
	}
}

/**
 * PruneExpiredSessions closes expired upload file handles, removes their .part files,
 * and cleans up expired download entries.
 */
func (m *Manager) PruneExpiredSessions() int {
	m.mu.Lock()
	now := m.now()
	var emitted []TransferItem
	pruned := 0

	for id, sess := range m.uploads {
		if now.After(sess.expiresAt) {
			m.failUploadLocked(sess, "ticket_expired")
			if it, ok := m.items[id]; ok {
				emitted = append(emitted, *it)
			}
			pruned++
		}
	}
	for id, entry := range m.downloads {
		if now.After(entry.expiresAt) {
			delete(m.downloads, id)
			if it, ok := m.items[id]; ok && (it.State == StateQueued || it.State == StateTransferring) {
				it.State = StateFailed
				it.ErrorCode = "ticket_expired"
				it.UpdatedAt = now.UTC().Format(time.RFC3339)
				emitted = append(emitted, *it)
			}
			pruned++
		}
	}
	cb := m.onEvent
	m.mu.Unlock()

	if cb != nil {
		for _, snap := range emitted {
			cb(snap)
		}
	}
	return pruned
}

/**
 * IsDownloadActive reports whether a PC-to-Phone download is still authorized mid-stream.
 */
func (m *Manager) IsDownloadActive(transferID string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.policy.AllowPCToPhone {
		return false
	}
	entry, ok := m.downloads[transferID]
	if !ok {
		return false
	}
	return !m.now().After(entry.expiresAt)
}

/**
 * VerifyUploadClient optionally checks that an X-Client-ID header matches the upload owner.
 */
func (m *Manager) VerifyUploadClient(transferID, clientID string) bool {
	if strings.TrimSpace(clientID) == "" {
		return true
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	sess, ok := m.uploads[transferID]
	if !ok {
		return false
	}
	return sess.clientID == strings.TrimSpace(clientID)
}

/**
 * VerifyDownloadClient optionally checks that an X-Client-ID header matches the download target.
 */
func (m *Manager) VerifyDownloadClient(transferID, clientID string) bool {
	if strings.TrimSpace(clientID) == "" {
		return true
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	entry, ok := m.downloads[transferID]
	if !ok {
		return false
	}
	return entry.clientID == strings.TrimSpace(clientID)
}

/**
 * SetEventListener registers a callback invoked whenever a transfer item changes state.
 */
func (m *Manager) SetEventListener(fn EventListener) {
	m.mu.Lock()
	m.onEvent = fn
	m.mu.Unlock()
}

/**
 * Policy returns a thread-safe copy of the active transfer policy.
 */
func (m *Manager) Policy() Policy {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.policy
}

/**
 * ProtocolPolicy returns the wire TransferPolicyPayload sent in auth_ok and transfer_policy_sync.
 */
func (m *Manager) ProtocolPolicy() protocol.TransferPolicyPayload {
	p := m.Policy()
	return protocol.TransferPolicyPayload{
		PhoneToPC:      p.PhoneToPC,
		PCToPhone:      p.AllowPCToPhone,
		ReceiveDir:     p.ReceiveDir,
		OrganizeByType: p.OrganizeByType,
		MaxFileBytes:   p.MaxFileBytes,
		ChunkSizeBytes: p.ChunkSizeBytes,
	}
}

/**
 * UpdatePolicy updates runtime transfer policy settings cleanly and returns any revoked downloads.
 */
func (m *Manager) UpdatePolicy(receiveDir string, customized bool, organizeByType bool, allowPCToPhone bool) (Policy, []RevokedDownload) {
	m.mu.Lock()
	if strings.TrimSpace(receiveDir) != "" {
		m.policy.ReceiveDir = filepath.Clean(receiveDir)
	}
	m.policy.ReceiveDirCustomized = customized
	m.policy.OrganizeByType = organizeByType
	m.policy.AllowPCToPhone = allowPCToPhone
	var revoked []RevokedDownload
	var emitted []TransferItem
	if !allowPCToPhone {
		// Immediately revoke active PC-to-phone download entries when disabled.
		for id, entry := range m.downloads {
			revoked = append(revoked, RevokedDownload{
				TransferID: id,
				ClientID:   entry.clientID,
			})
			if item, ok := m.items[id]; ok && (item.State == StateQueued || item.State == StateTransferring || item.State == StateVerifying) {
				item.State = StateCancelled
				item.ErrorCode = ErrPCToPhoneDisabled.Error()
				item.UpdatedAt = m.now().UTC().Format(time.RFC3339)
				emitted = append(emitted, *item)
			}
			delete(m.downloads, entry.id)
		}
	}
	cp := m.policy
	cb := m.onEvent
	m.mu.Unlock()

	if cb != nil {
		for _, snap := range emitted {
			cb(snap)
		}
	}
	return cp, revoked
}

/**
 * ListItems returns tracked transfers ordered from newest to oldest.
 */
func (m *Manager) ListItems() []TransferItem {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]TransferItem, 0, len(m.itemOrder))
	for i := len(m.itemOrder) - 1; i >= 0; i-- {
		id := m.itemOrder[i]
		if it, ok := m.items[id]; ok {
			out = append(out, *it)
		}
	}
	return out
}

/**
 * ClearCompleted removes completed, failed, and cancelled items from the UI list.
 */
func (m *Manager) ClearCompleted() {
	m.mu.Lock()
	defer m.mu.Unlock()
	kept := make([]string, 0, len(m.itemOrder))
	for _, id := range m.itemOrder {
		it, ok := m.items[id]
		if !ok {
			continue
		}
		if it.State == StateQueued || it.State == StateTransferring || it.State == StateVerifying {
			kept = append(kept, id)
		} else {
			delete(m.items, id)
		}
	}
	m.itemOrder = kept
}

/**
 * InitUpload starts a new Phone-to-PC upload session or resumes an existing one.
 */
func (m *Manager) InitUpload(clientID string, req UploadInitRequest) (UploadInitResponse, error) {
	if req.Size < 0 {
		return UploadInitResponse{}, errors.New("invalid_file_size")
	}

	m.PruneExpiredSessions()

	m.mu.Lock()
	policy := m.policy
	if req.Size > policy.MaxFileBytes {
		m.mu.Unlock()
		return UploadInitResponse{}, ErrFileTooLarge
	}

	// Resume existing in-progress upload by either server transferID or client (clientID, resume_id).
	resumeID := strings.TrimSpace(req.ResumeID)
	resumeKey := ""
	if resumeID != "" {
		resumeKey = clientID + ":" + resumeID
		existing, ok := m.uploads[resumeID]
		if !ok {
			if mappedID, mapped := m.uploadByResume[resumeKey]; mapped {
				existing, ok = m.uploads[mappedID]
			}
		}
		if ok && existing.clientID == clientID && existing.totalBytes == req.Size {
			ticket, err := m.generateTokenLocked(24)
			if err != nil {
				m.mu.Unlock()
				return UploadInitResponse{}, err
			}
			existing.ticket = ticket
			existing.expiresAt = m.now().Add(defaultTicketTTL)
			resp := UploadInitResponse{
				TransferID:     existing.id,
				Ticket:         ticket,
				AcceptedOffset: existing.bytesDone,
				ChunkSizeBytes: policy.ChunkSizeBytes,
				SavedName:      existing.name,
			}
			m.mu.Unlock()
			return resp, nil
		}
	}

	activeForClient := 0
	var committedRemaining uint64
	for _, s := range m.uploads {
		if s.clientID == clientID {
			activeForClient++
		}
		if s.totalBytes > s.bytesDone {
			committedRemaining += uint64(s.totalBytes - s.bytesDone)
		}
	}
	if activeForClient >= maxConcurrentClientUploads {
		m.mu.Unlock()
		return UploadInitResponse{}, ErrTooManyActiveUploads
	}

	receiveDir := strings.TrimSpace(policy.ReceiveDir)
	if receiveDir == "" {
		m.mu.Unlock()
		return UploadInitResponse{}, ErrReceiveDirUnavailable
	}
	m.mu.Unlock()

	// Verify target volume is online and has sufficient disk space WITHOUT mutating ReceiveDir.
	freeBytes, err := m.diskSpaceFn(receiveDir)
	if err != nil {
		return UploadInitResponse{}, ErrReceiveDirUnavailable
	}
	required := committedRemaining + uint64(req.Size) + uint64(policy.DiskReserveBytes)
	if freeBytes < required {
		return UploadInitResponse{}, ErrInsufficientDiskSpace
	}

	kind := ClassifyKind(req.Name, req.Mime, req.Kind)

	// Hold mutex across ResolveUniquePath + O_EXCL file creation to eliminate TOCTOU races.
	m.mu.Lock()
	var finalPath, savedName, partPath string
	var f *os.File
	for attempt := 0; attempt < 32; attempt++ {
		fp, sn, rerr := ResolveUniquePath(receiveDir, req.Name, policy.OrganizeByType, kind)
		if rerr != nil {
			m.mu.Unlock()
			return UploadInitResponse{}, fmt.Errorf("resolve_path: %w", rerr)
		}
		if mkErr := os.MkdirAll(filepath.Dir(fp), 0o755); mkErr != nil {
			m.mu.Unlock()
			return UploadInitResponse{}, ErrReceiveDirUnavailable
		}
		pp := fp + ".part"
		opened, oerr := os.OpenFile(pp, os.O_CREATE|os.O_EXCL|os.O_RDWR, 0o600)
		if oerr == nil {
			finalPath, savedName, partPath, f = fp, sn, pp, opened
			break
		}
		if errors.Is(oerr, os.ErrExist) {
			continue
		}
		m.mu.Unlock()
		return UploadInitResponse{}, fmt.Errorf("open_part_file: %w", oerr)
	}
	if f == nil {
		m.mu.Unlock()
		return UploadInitResponse{}, errors.New("too_many_filename_collisions")
	}

	transferID, err := m.generateTokenLocked(12)
	if err != nil {
		m.mu.Unlock()
		_ = f.Close()
		_ = os.Remove(partPath)
		return UploadInitResponse{}, err
	}
	ticket, err := m.generateTokenLocked(24)
	if err != nil {
		m.mu.Unlock()
		_ = f.Close()
		_ = os.Remove(partPath)
		return UploadInitResponse{}, err
	}

	sess := &uploadSession{
		id:             transferID,
		resumeKey:      resumeKey,
		clientID:       clientID,
		ticket:         ticket,
		expiresAt:      m.now().Add(defaultTicketTTL),
		name:           savedName,
		kind:           kind,
		mime:           strings.TrimSpace(req.Mime),
		totalBytes:     req.Size,
		bytesDone:      0,
		expectedSHA256: strings.ToLower(strings.TrimSpace(req.SHA256)),
		partPath:       partPath,
		finalPath:      finalPath,
		file:           f,
		hasher:         sha256.New(),
	}
	m.uploads[transferID] = sess
	if resumeKey != "" {
		m.uploadByResume[resumeKey] = transferID
	}
	item := &TransferItem{
		TransferID: transferID,
		ClientID:   clientID,
		Direction:  DirectionPhoneToPC,
		Name:       savedName,
		Kind:       kind,
		Mime:       sess.mime,
		State:      StateTransferring,
		BytesDone:  0,
		TotalBytes: req.Size,
		UpdatedAt:  m.now().UTC().Format(time.RFC3339),
	}
	m.trackItemLocked(item)
	cb := m.onEvent
	snap := *item
	m.mu.Unlock()

	if cb != nil {
		cb(snap)
	}

	return UploadInitResponse{
		TransferID:     transferID,
		Ticket:         ticket,
		AcceptedOffset: 0,
		ChunkSizeBytes: policy.ChunkSizeBytes,
		SavedName:      savedName,
	}, nil
}

/**
 * WriteChunk appends a sequential binary chunk to an active Phone-to-PC upload.
 */
func (m *Manager) WriteChunk(transferID, ticket string, offset int64, body io.Reader) (int64, int64, error) {
	m.mu.Lock()
	sess, ok := m.uploads[transferID]
	if !ok {
		m.mu.Unlock()
		return 0, 0, ErrTransferNotFound
	}
	if !m.verifyTicketLocked(sess.ticket, ticket, sess.expiresAt) {
		m.mu.Unlock()
		return 0, 0, ErrInvalidTicket
	}
	if offset != sess.bytesDone {
		cur, total := sess.bytesDone, sess.totalBytes
		m.mu.Unlock()
		return cur, total, ErrOffsetMismatch
	}
	remaining := sess.totalBytes - sess.bytesDone
	m.mu.Unlock()

	// Read up to MaxTransferChunkSize+1 to detect oversized chunk cleanly.
	limited := io.LimitReader(body, protocol.MaxTransferChunkSize+1)
	buf, err := io.ReadAll(limited)
	if err != nil {
		return 0, 0, fmt.Errorf("read_chunk: %w", err)
	}
	if int64(len(buf)) > protocol.MaxTransferChunkSize {
		return 0, 0, ErrChunkTooLarge
	}
	if int64(len(buf)) > remaining {
		return 0, 0, ErrFileTooLarge
	}

	m.mu.Lock()
	sess, ok = m.uploads[transferID]
	if !ok {
		m.mu.Unlock()
		return 0, 0, ErrTransferNotFound
	}
	if !m.verifyTicketLocked(sess.ticket, ticket, sess.expiresAt) {
		m.mu.Unlock()
		return 0, 0, ErrInvalidTicket
	}
	if offset != sess.bytesDone {
		cur, total := sess.bytesDone, sess.totalBytes
		m.mu.Unlock()
		return cur, total, ErrOffsetMismatch
	}
	if len(buf) > 0 {
		if _, err := sess.file.Write(buf); err != nil {
			m.mu.Unlock()
			return 0, 0, fmt.Errorf("write_chunk: %w", err)
		}
		_, _ = sess.hasher.Write(buf)
		sess.bytesDone += int64(len(buf))
	}
	sess.expiresAt = m.now().Add(defaultTicketTTL)
	bytesDone, totalBytes := sess.bytesDone, sess.totalBytes

	var snap TransferItem
	var hasSnap bool
	if it, exists := m.items[transferID]; exists {
		it.BytesDone = bytesDone
		it.State = StateTransferring
		it.UpdatedAt = m.now().UTC().Format(time.RFC3339)
		snap = *it
		hasSnap = true
	}
	cb := m.onEvent
	m.mu.Unlock()

	if cb != nil && hasSnap {
		cb(snap)
	}
	return bytesDone, totalBytes, nil
}

/**
 * CompleteUpload verifies byte length and SHA-256 digest before atomically committing the file.
 */
func (m *Manager) CompleteUpload(transferID, ticket, submittedSHA256 string) (UploadCompleteResponse, error) {
	m.mu.Lock()
	sess, ok := m.uploads[transferID]
	if !ok {
		m.mu.Unlock()
		return UploadCompleteResponse{}, ErrTransferNotFound
	}
	if !m.verifyTicketLocked(sess.ticket, ticket, sess.expiresAt) {
		m.mu.Unlock()
		return UploadCompleteResponse{}, ErrInvalidTicket
	}
	if sess.bytesDone != sess.totalBytes {
		m.mu.Unlock()
		return UploadCompleteResponse{}, ErrIncompleteUpload
	}

	expected := sess.expectedSHA256
	submitted := strings.ToLower(strings.TrimSpace(submittedSHA256))
	if expected == "" {
		expected = submitted
	} else if submitted != "" && submitted != expected {
		m.failUploadLocked(sess, ErrChecksumMismatch.Error())
		m.mu.Unlock()
		return UploadCompleteResponse{}, ErrChecksumMismatch
	}
	if len(expected) != 64 {
		m.failUploadLocked(sess, ErrMissingChecksum.Error())
		m.mu.Unlock()
		return UploadCompleteResponse{}, ErrMissingChecksum
	}

	actual := hex.EncodeToString(sess.hasher.Sum(nil))
	if subtle.ConstantTimeCompare([]byte(actual), []byte(expected)) != 1 {
		m.failUploadLocked(sess, ErrChecksumMismatch.Error())
		cb := m.onEvent
		var snap TransferItem
		if it, exists := m.items[transferID]; exists {
			snap = *it
		}
		m.mu.Unlock()
		if cb != nil && snap.TransferID != "" {
			cb(snap)
		}
		return UploadCompleteResponse{}, ErrChecksumMismatch
	}

	if err := sess.file.Sync(); err != nil {
		m.failUploadLocked(sess, "sync_failed")
		snap, cb := m.snapshotAndCallbackLocked(transferID)
		m.mu.Unlock()
		if cb != nil && snap.TransferID != "" {
			cb(snap)
		}
		return UploadCompleteResponse{}, fmt.Errorf("sync_part: %w", err)
	}
	if err := sess.file.Close(); err != nil {
		sess.file = nil
		m.failUploadLocked(sess, "close_failed")
		snap, cb := m.snapshotAndCallbackLocked(transferID)
		m.mu.Unlock()
		if cb != nil && snap.TransferID != "" {
			cb(snap)
		}
		return UploadCompleteResponse{}, fmt.Errorf("close_part: %w", err)
	}
	sess.file = nil

	// If an external file appeared at finalPath during upload, pick a fresh non-colliding path.
	commitPath := sess.finalPath
	commitName := sess.name
	if _, statErr := os.Lstat(commitPath); statErr == nil {
		if altPath, altName, rerr := ResolveUniquePath(m.policy.ReceiveDir, sess.name, m.policy.OrganizeByType, sess.kind); rerr == nil {
			commitPath = altPath
			commitName = altName
		}
	}

	if err := os.Rename(sess.partPath, commitPath); err != nil {
		m.failUploadLocked(sess, "commit_failed")
		snap, cb := m.snapshotAndCallbackLocked(transferID)
		m.mu.Unlock()
		if cb != nil && snap.TransferID != "" {
			cb(snap)
		}
		return UploadCompleteResponse{}, fmt.Errorf("commit_file: %w", err)
	}
	if sess.resumeKey != "" && m.uploadByResume[sess.resumeKey] == transferID {
		delete(m.uploadByResume, sess.resumeKey)
	}
	delete(m.uploads, transferID)

	var snap TransferItem
	if it, exists := m.items[transferID]; exists {
		it.State = StateCompleted
		it.Name = commitName
		it.BytesDone = sess.totalBytes
		it.SavedPath = commitPath
		it.SHA256 = actual
		it.ErrorCode = ""
		it.UpdatedAt = m.now().UTC().Format(time.RFC3339)
		snap = *it
	}
	cb := m.onEvent
	m.mu.Unlock()

	if cb != nil && snap.TransferID != "" {
		cb(snap)
	}
	return UploadCompleteResponse{
		TransferID: transferID,
		SavedName:  commitName,
		SavedPath:  commitPath,
		BytesDone:  sess.totalBytes,
		SHA256:     actual,
	}, nil
}

func (m *Manager) snapshotAndCallbackLocked(transferID string) (TransferItem, EventListener) {
	var snap TransferItem
	if it, exists := m.items[transferID]; exists {
		snap = *it
	}
	return snap, m.onEvent
}

func (m *Manager) failUploadLocked(sess *uploadSession, errCode string) {
	if sess.file != nil {
		_ = sess.file.Close()
		sess.file = nil
	}
	_ = os.Remove(sess.partPath)
	if sess.resumeKey != "" && m.uploadByResume[sess.resumeKey] == sess.id {
		delete(m.uploadByResume, sess.resumeKey)
	}
	delete(m.uploads, sess.id)
	if it, exists := m.items[sess.id]; exists {
		it.State = StateFailed
		it.ErrorCode = errCode
		it.UpdatedAt = m.now().UTC().Format(time.RFC3339)
	}
}

/**
 * CancelUpload cancels an active Phone-to-PC upload using its upload ticket.
 */
func (m *Manager) CancelUpload(transferID, ticket string) error {
	m.mu.Lock()
	sess, ok := m.uploads[transferID]
	if !ok {
		m.mu.Unlock()
		return ErrTransferNotFound
	}
	if !m.verifyTicketLocked(sess.ticket, ticket, sess.expiresAt) {
		m.mu.Unlock()
		return ErrInvalidTicket
	}
	snap := m.cancelUploadLocked(sess)
	cb := m.onEvent
	m.mu.Unlock()

	if cb != nil && snap.TransferID != "" {
		cb(snap)
	}
	return nil
}

/**
 * CancelTransfer cancels any active upload or download initiated from the local PC UI.
 */
func (m *Manager) CancelTransfer(transferID string) bool {
	m.mu.Lock()
	var snap TransferItem
	found := false
	if sess, ok := m.uploads[transferID]; ok {
		snap = m.cancelUploadLocked(sess)
		found = true
	} else if entry, ok := m.downloads[transferID]; ok {
		delete(m.downloads, entry.id)
		if it, exists := m.items[transferID]; exists {
			it.State = StateCancelled
			it.UpdatedAt = m.now().UTC().Format(time.RFC3339)
			snap = *it
		}
		found = true
	}
	cb := m.onEvent
	m.mu.Unlock()

	if found && cb != nil && snap.TransferID != "" {
		cb(snap)
	}
	return found
}

func (m *Manager) cancelUploadLocked(sess *uploadSession) TransferItem {
	if sess.file != nil {
		_ = sess.file.Close()
		sess.file = nil
	}
	_ = os.Remove(sess.partPath)
	if sess.resumeKey != "" && m.uploadByResume[sess.resumeKey] == sess.id {
		delete(m.uploadByResume, sess.resumeKey)
	}
	delete(m.uploads, sess.id)
	if it, exists := m.items[sess.id]; exists {
		it.State = StateCancelled
		it.UpdatedAt = m.now().UTC().Format(time.RFC3339)
		return *it
	}
	return TransferItem{}
}

/**
 * CreateDownloadOffer registers user-selected local files for PC-to-Phone transfer.
 * Refuses immediately if AllowPCToPhone is disabled.
 */
func (m *Manager) CreateDownloadOffer(clientID string, filePaths []string) (protocol.TransferOfferPayload, error) {
	m.mu.Lock()
	if !m.policy.AllowPCToPhone {
		m.mu.Unlock()
		return protocol.TransferOfferPayload{}, ErrPCToPhoneDisabled
	}
	maxBytes := m.policy.MaxFileBytes
	m.mu.Unlock()

	if len(filePaths) == 0 {
		return protocol.TransferOfferPayload{}, errors.New("no_files_selected")
	}

	type prepared struct {
		path      string
		name      string
		size      int64
		mimeType  string
		kind      string
		sha256Hex string
	}
	prepped := make([]prepared, 0, len(filePaths))

	// Sort deterministically only if needed? Preserve user selection order, deduplicate cleanly.
	seen := make(map[string]struct{}, len(filePaths))
	for _, rawPath := range filePaths {
		cleanPath := filepath.Clean(strings.TrimSpace(rawPath))
		if cleanPath == "" {
			continue
		}
		if _, dup := seen[cleanPath]; dup {
			continue
		}
		seen[cleanPath] = struct{}{}

		info, err := os.Stat(cleanPath)
		if err != nil || info.IsDir() {
			return protocol.TransferOfferPayload{}, fmt.Errorf("invalid_local_file: %s", filepath.Base(cleanPath))
		}
		if info.Size() > maxBytes {
			return protocol.TransferOfferPayload{}, ErrFileTooLarge
		}
		digest, err := hashFileSHA256(cleanPath)
		if err != nil {
			return protocol.TransferOfferPayload{}, fmt.Errorf("hash_local_file: %w", err)
		}
		baseName := SanitizeFilename(filepath.Base(cleanPath))
		mimeType := detectMediaMime(baseName)
		kind := ClassifyKind(baseName, mimeType, "")
		prepped = append(prepped, prepared{
			path:      cleanPath,
			name:      baseName,
			size:      info.Size(),
			mimeType:  mimeType,
			kind:      kind,
			sha256Hex: digest,
		})
	}
	if len(prepped) == 0 {
		return protocol.TransferOfferPayload{}, errors.New("no_valid_files")
	}

	m.mu.Lock()
	if !m.policy.AllowPCToPhone {
		m.mu.Unlock()
		return protocol.TransferOfferPayload{}, ErrPCToPhoneDisabled
	}
	batchID, err := m.generateTokenLocked(10)
	if err != nil {
		m.mu.Unlock()
		return protocol.TransferOfferPayload{}, err
	}
	batchTicket, err := m.generateTokenLocked(24)
	if err != nil {
		m.mu.Unlock()
		return protocol.TransferOfferPayload{}, err
	}

	offerItems := make([]protocol.TransferOfferItem, 0, len(prepped))
	emitted := make([]TransferItem, 0, len(prepped))
	exp := m.now().Add(defaultTicketTTL)
	for _, p := range prepped {
		tid, err := m.generateTokenLocked(12)
		if err != nil {
			m.mu.Unlock()
			return protocol.TransferOfferPayload{}, err
		}
		m.downloads[tid] = &downloadEntry{
			id:        tid,
			batchID:   batchID,
			clientID:  clientID,
			ticket:    batchTicket,
			expiresAt: exp,
			filePath:  p.path,
			name:      p.name,
			kind:      p.kind,
			mime:      p.mimeType,
			size:      p.size,
			sha256Hex: p.sha256Hex,
		}
		offerItems = append(offerItems, protocol.TransferOfferItem{
			TransferID: tid,
			Name:       p.name,
			Size:       p.size,
			Mime:       p.mimeType,
			Kind:       p.kind,
			SHA256:     p.sha256Hex,
		})
		it := &TransferItem{
			TransferID: tid,
			BatchID:    batchID,
			ClientID:   clientID,
			Direction:  DirectionPCToPhone,
			Name:       p.name,
			Kind:       p.kind,
			Mime:       p.mimeType,
			State:      StateQueued,
			BytesDone:  0,
			TotalBytes: p.size,
			SavedPath:  p.path,
			SHA256:     p.sha256Hex,
			UpdatedAt:  m.now().UTC().Format(time.RFC3339),
		}
		m.trackItemLocked(it)
		emitted = append(emitted, *it)
	}
	cb := m.onEvent
	m.mu.Unlock()

	if cb != nil {
		for _, snap := range emitted {
			cb(snap)
		}
	}
	return protocol.TransferOfferPayload{
		BatchID: batchID,
		Ticket:  batchTicket,
		Items:   offerItems,
	}, nil
}

/**
 * ResolveDownload validates AllowPCToPhone and ticket before returning whitelisted local file info.
 */
func (m *Manager) ResolveDownload(transferID, ticket string) (DownloadFileInfo, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if !m.policy.AllowPCToPhone {
		return DownloadFileInfo{}, ErrPCToPhoneDisabled
	}
	entry, ok := m.downloads[transferID]
	if !ok {
		return DownloadFileInfo{}, ErrTransferNotFound
	}
	if !m.verifyTicketLocked(entry.ticket, ticket, entry.expiresAt) {
		return DownloadFileInfo{}, ErrInvalidTicket
	}
	entry.expiresAt = m.now().Add(defaultTicketTTL)
	if it, exists := m.items[transferID]; exists && it.State == StateQueued {
		it.State = StateTransferring
		it.UpdatedAt = m.now().UTC().Format(time.RFC3339)
	}
	return DownloadFileInfo{
		TransferID: entry.id,
		FilePath:   entry.filePath,
		Name:       entry.name,
		Mime:       entry.mime,
		Size:       entry.size,
		SHA256:     entry.sha256Hex,
	}, nil
}

/**
 * HandleRemoteDecision applies Android's accept/reject decision for a PC-to-Phone offer,
 * verifying that clientID owns the offered batch.
 */
func (m *Manager) HandleRemoteDecision(clientID string, dec protocol.TransferDecisionPayload) {
	m.mu.Lock()
	var emitted []TransferItem
	for id, entry := range m.downloads {
		if entry.batchID != dec.BatchID || entry.clientID != clientID {
			continue
		}
		if dec.TransferID != "" && entry.id != dec.TransferID {
			continue
		}
		if strings.EqualFold(dec.Decision, "reject") {
			delete(m.downloads, id)
			if it, ok := m.items[id]; ok {
				it.State = StateCancelled
				it.ErrorCode = dec.Reason
				it.UpdatedAt = m.now().UTC().Format(time.RFC3339)
				emitted = append(emitted, *it)
			}
		} else if strings.EqualFold(dec.Decision, "accept") {
			if it, ok := m.items[id]; ok && it.State == StateQueued {
				it.State = StateTransferring
				it.UpdatedAt = m.now().UTC().Format(time.RFC3339)
				emitted = append(emitted, *it)
			}
		}
	}
	cb := m.onEvent
	m.mu.Unlock()

	if cb != nil {
		for _, snap := range emitted {
			cb(snap)
		}
	}
}

/**
 * HandleRemoteStatus updates a PC-to-Phone transfer item with live progress reported by its owning Android client.
 * Failed downloads retain their download entry until TTL expiry so Range resume retries succeed.
 */
func (m *Manager) HandleRemoteStatus(clientID string, st protocol.TransferStatusPayload) {
	if _, valid := validRemoteTransferStates[st.State]; !valid {
		return
	}
	m.mu.Lock()
	var snap TransferItem
	var hasSnap bool
	if it, ok := m.items[st.TransferID]; ok && it.Direction == DirectionPCToPhone && it.ClientID == clientID {
		it.State = st.State
		if st.BytesDone >= 0 {
			clamped := st.BytesDone
			if clamped > it.TotalBytes {
				clamped = it.TotalBytes
			}
			it.BytesDone = clamped
		}
		if st.ErrorCode != "" {
			it.ErrorCode = st.ErrorCode
		}
		if st.State == StateCompleted {
			it.BytesDone = it.TotalBytes
			it.ErrorCode = ""
			delete(m.downloads, st.TransferID)
		} else if st.State == StateCancelled {
			delete(m.downloads, st.TransferID)
		}
		it.UpdatedAt = m.now().UTC().Format(time.RFC3339)
		snap = *it
		hasSnap = true
	}
	cb := m.onEvent
	m.mu.Unlock()

	if cb != nil && hasSnap {
		cb(snap)
	}
}

/**
 * CleanupStalePartFiles removes abandoned .part files older than 24 hours from the receive directory.
 */
func (m *Manager) CleanupStalePartFiles() int {
	m.mu.Lock()
	root := m.policy.ReceiveDir
	activeParts := make(map[string]struct{}, len(m.uploads))
	for _, s := range m.uploads {
		activeParts[filepath.Clean(s.partPath)] = struct{}{}
	}
	cutoff := m.now().Add(-stalePartMaxAge)
	m.mu.Unlock()

	if strings.TrimSpace(root) == "" {
		return 0
	}
	dirs := []string{root, filepath.Join(root, "Photos"), filepath.Join(root, "Videos"), filepath.Join(root, "Files")}
	sort.Strings(dirs)
	removed := 0
	for _, d := range dirs {
		entries, err := os.ReadDir(d)
		if err != nil {
			continue
		}
		for _, e := range entries {
			if e.IsDir() || !strings.HasSuffix(strings.ToLower(e.Name()), ".part") {
				continue
			}
			full := filepath.Clean(filepath.Join(d, e.Name()))
			if _, active := activeParts[full]; active {
				continue
			}
			if info, err := e.Info(); err == nil && info.ModTime().Before(cutoff) {
				if os.Remove(full) == nil {
					removed++
				}
			}
		}
	}
	return removed
}

func (m *Manager) verifyTicketLocked(expected, actual string, expiresAt time.Time) bool {
	if expected == "" || actual == "" || m.now().After(expiresAt) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(expected), []byte(actual)) == 1
}

func (m *Manager) generateTokenLocked(numBytes int) (string, error) {
	b := make([]byte, numBytes)
	if _, err := io.ReadFull(m.randReader, b); err != nil {
		return "", fmt.Errorf("rand_token: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

func (m *Manager) trackItemLocked(it *TransferItem) {
	if _, exists := m.items[it.TransferID]; !exists {
		m.itemOrder = append(m.itemOrder, it.TransferID)
	}
	m.items[it.TransferID] = it
	for len(m.itemOrder) > maxTrackedTransferItems {
		oldest := m.itemOrder[0]
		m.itemOrder = m.itemOrder[1:]
		if _, activeUp := m.uploads[oldest]; activeUp {
			continue
		}
		if _, activeDown := m.downloads[oldest]; activeDown {
			continue
		}
		delete(m.items, oldest)
	}
}

func detectMediaMime(fileName string) string {
	ext := strings.ToLower(filepath.Ext(fileName))
	if explicit, ok := mediaMimeOverrides[ext]; ok {
		return explicit
	}
	if detected := mime.TypeByExtension(ext); detected != "" {
		return detected
	}
	return "application/octet-stream"
}

func hashFileSHA256(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
