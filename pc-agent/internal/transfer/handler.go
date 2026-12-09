package transfer

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
)

type policyGuardReadSeeker struct {
	rs         io.ReadSeeker
	mgr        *Manager
	transferID string
}

func (p *policyGuardReadSeeker) Read(b []byte) (int, error) {
	if !p.mgr.IsDownloadActive(p.transferID) {
		return 0, ErrPCToPhoneDisabled
	}
	return p.rs.Read(b)
}

func (p *policyGuardReadSeeker) Seek(offset int64, whence int) (int64, error) {
	if !p.mgr.IsDownloadActive(p.transferID) {
		return 0, ErrPCToPhoneDisabled
	}
	return p.rs.Seek(offset, whence)
}

/**
 * ClientAuthenticator verifies pairing tokens for Phone-to-PC upload initialization.
 */
type ClientAuthenticator interface {
	AuthenticateClientToken(clientID, token string) bool
}

/**
 * HTTPHandler serves the /api/v1/transfer/* HTTPS data plane on the existing TLS 17890 listener.
 */
type HTTPHandler struct {
	mgr  *Manager
	auth ClientAuthenticator
}

/**
 * NewHTTPHandler creates a transfer HTTPHandler backed by Manager and ClientAuthenticator.
 */
func NewHTTPHandler(mgr *Manager, auth ClientAuthenticator) *HTTPHandler {
	return &HTTPHandler{mgr: mgr, auth: auth}
}

/**
 * ServeHTTP routes /api/v1/transfer/* endpoints cleanly without external router dependencies.
 */
func (h *HTTPHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")

	path := strings.TrimPrefix(r.URL.Path, "/api/v1/transfer/")
	switch {
	case path == "upload/init":
		h.handleUploadInit(w, r)
	case strings.HasPrefix(path, "upload/"):
		h.handleUploadResource(w, r, strings.TrimPrefix(path, "upload/"))
	case strings.HasPrefix(path, "download/"):
		h.handleDownload(w, r, strings.TrimPrefix(path, "download/"))
	default:
		writeJSONError(w, http.StatusNotFound, "not_found", "unknown transfer endpoint")
	}
}

func (h *HTTPHandler) handleUploadInit(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed", "POST required")
		return
	}
	clientID := strings.TrimSpace(r.Header.Get("X-Client-ID"))
	token := extractBearerToken(r.Header.Get("Authorization"))
	if clientID == "" || token == "" || h.auth == nil || !h.auth.AuthenticateClientToken(clientID, token) {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "invalid client credentials")
		return
	}

	var req UploadInitRequest
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024))
	if err := dec.Decode(&req); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_json", "malformed upload init request")
		return
	}

	resp, err := h.mgr.InitUpload(clientID, req)
	if err != nil {
		status := http.StatusInternalServerError
		switch {
		case errors.Is(err, ErrFileTooLarge):
			status = http.StatusRequestEntityTooLarge
		case errors.Is(err, ErrTooManyActiveUploads):
			status = http.StatusTooManyRequests
		case errors.Is(err, ErrInsufficientDiskSpace):
			status = http.StatusInsufficientStorage
		case errors.Is(err, ErrReceiveDirUnavailable):
			status = http.StatusServiceUnavailable
		}
		writeJSONError(w, status, err.Error(), err.Error())
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (h *HTTPHandler) handleUploadResource(w http.ResponseWriter, r *http.Request, rest string) {
	parts := strings.Split(rest, "/")
	if len(parts) == 0 || parts[0] == "" {
		writeJSONError(w, http.StatusNotFound, "not_found", "missing transfer_id")
		return
	}
	transferID := parts[0]
	ticket := extractBearerToken(r.Header.Get("Authorization"))
	if ticket == "" {
		writeJSONError(w, http.StatusUnauthorized, "missing_ticket", "Authorization Bearer ticket required")
		return
	}
	if !h.mgr.VerifyUploadClient(transferID, r.Header.Get("X-Client-ID")) {
		writeJSONError(w, http.StatusForbidden, "client_mismatch", "transfer does not belong to this client")
		return
	}

	// DELETE /api/v1/transfer/upload/{id}
	if len(parts) == 1 && r.Method == http.MethodDelete {
		if err := h.mgr.CancelUpload(transferID, ticket); err != nil {
			writeTransferErr(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "transfer_id": transferID})
		return
	}

	// PUT /api/v1/transfer/upload/{id}/chunk?offset=N
	if len(parts) == 2 && parts[1] == "chunk" && r.Method == http.MethodPut {
		offsetStr := strings.TrimSpace(r.URL.Query().Get("offset"))
		offset, err := strconv.ParseInt(offsetStr, 10, 64)
		if err != nil || offset < 0 {
			writeJSONError(w, http.StatusBadRequest, "invalid_offset", "offset query parameter must be non-negative integer")
			return
		}
		bytesDone, totalBytes, err := h.mgr.WriteChunk(transferID, ticket, offset, r.Body)
		if err != nil {
			if errors.Is(err, ErrOffsetMismatch) {
				writeJSON(w, http.StatusConflict, map[string]any{
					"error_code":  ErrOffsetMismatch.Error(),
					"bytes_done":  bytesDone,
					"total_bytes": totalBytes,
				})
				return
			}
			writeTransferErr(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"transfer_id": transferID,
			"bytes_done":  bytesDone,
			"total_bytes": totalBytes,
		})
		return
	}

	// POST /api/v1/transfer/upload/{id}/complete
	if len(parts) == 2 && parts[1] == "complete" && r.Method == http.MethodPost {
		var body struct {
			SHA256 string `json:"sha256"`
		}
		if r.Body != nil {
			_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 8*1024)).Decode(&body)
		}
		resp, err := h.mgr.CompleteUpload(transferID, ticket, body.SHA256)
		if err != nil {
			writeTransferErr(w, err)
			return
		}
		writeJSON(w, http.StatusOK, resp)
		return
	}

	writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed", "unsupported upload operation")
}

func (h *HTTPHandler) handleDownload(w http.ResponseWriter, r *http.Request, transferID string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed", "GET required")
		return
	}
	if transferID == "" || strings.Contains(transferID, "/") {
		writeJSONError(w, http.StatusNotFound, "not_found", "invalid transfer_id")
		return
	}
	ticket := extractBearerToken(r.Header.Get("Authorization"))
	if ticket == "" {
		writeJSONError(w, http.StatusUnauthorized, "missing_ticket", "Authorization Bearer ticket required")
		return
	}
	if !h.mgr.VerifyDownloadClient(transferID, r.Header.Get("X-Client-ID")) {
		writeJSONError(w, http.StatusForbidden, "client_mismatch", "download does not belong to this client")
		return
	}
	info, err := h.mgr.ResolveDownload(transferID, ticket)
	if err != nil {
		writeTransferErr(w, err)
		return
	}

	f, err := os.Open(info.FilePath)
	if err != nil {
		writeJSONError(w, http.StatusGone, "source_file_unavailable", "source file no longer available")
		return
	}
	defer f.Close()

	st, err := f.Stat()
	if err != nil || st.IsDir() {
		writeJSONError(w, http.StatusGone, "source_file_unavailable", "source file invalid")
		return
	}

	w.Header().Set("Content-Type", info.Mime)
	w.Header().Set("X-Transfer-SHA256", info.SHA256)
	// Wrap the file reader so disabling AllowPCToPhone aborts active downloads immediately.
	guarded := &policyGuardReadSeeker{rs: f, mgr: h.mgr, transferID: transferID}
	http.ServeContent(w, r, info.Name, st.ModTime(), guarded)
}

func extractBearerToken(header string) string {
	const prefix = "Bearer "
	if len(header) <= len(prefix) || !strings.EqualFold(header[:len(prefix)], prefix) {
		return ""
	}
	return strings.TrimSpace(header[len(prefix):])
}

func writeTransferErr(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, ErrPCToPhoneDisabled):
		writeJSONError(w, http.StatusForbidden, err.Error(), "pc-to-phone transfer is disabled")
	case errors.Is(err, ErrInvalidTicket):
		writeJSONError(w, http.StatusUnauthorized, err.Error(), "invalid or expired transfer ticket")
	case errors.Is(err, ErrTransferNotFound):
		writeJSONError(w, http.StatusNotFound, err.Error(), "transfer not found")
	case errors.Is(err, ErrChecksumMismatch), errors.Is(err, ErrMissingChecksum), errors.Is(err, ErrIncompleteUpload):
		writeJSONError(w, http.StatusUnprocessableEntity, err.Error(), err.Error())
	case errors.Is(err, ErrChunkTooLarge), errors.Is(err, ErrFileTooLarge):
		writeJSONError(w, http.StatusRequestEntityTooLarge, err.Error(), err.Error())
	default:
		writeJSONError(w, http.StatusInternalServerError, "internal_error", err.Error())
	}
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeJSONError(w http.ResponseWriter, code int, errCode, detail string) {
	writeJSON(w, code, map[string]string{
		"error_code": errCode,
		"detail":     detail,
	})
}
