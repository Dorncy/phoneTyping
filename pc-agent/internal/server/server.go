package server

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"sort"
	"sync"
	"time"

	"github.com/gorilla/websocket"

	"phonetyping/pc-agent/internal/auth"
	"phonetyping/pc-agent/internal/protocol"
	"phonetyping/pc-agent/internal/transfer"
	"phonetyping/pc-agent/internal/version"
)

const (
	authReadTimeout  = 5 * time.Second
	idleReadTimeout  = 20 * time.Second
	writeWaitTimeout = 5 * time.Second
)

/**
 * ActiveClient describes an authenticated WebSocket client currently connected.
 */
type ActiveClient struct {
	ClientID           string    `json:"client_id"`
	ClientName         string    `json:"client_name"`
	Channel            string    `json:"channel"`
	RemoteAddr         string    `json:"remote_addr"`
	ConnectedAt        time.Time `json:"connected_at"`
	AllowReceiveFromPC bool      `json:"allow_receive_from_pc"`
}

/**
 * TextInjector defines the subset of injector operations invoked by the WSS server.
 */
type TextInjector interface {
	InjectText(text, mode string, appendEnter bool) error
	InjectKeyAction(action string, repeat int) error
	PushClipboard(text string) error
}

/**
 * WSSServer serves authenticated WebSocket connections over TLS.
 */
type WSSServer struct {
	authMgr  *auth.Manager
	injector TextInjector
	dedup    *protocol.DedupCache
	upgrader websocket.Upgrader

	mu              sync.RWMutex
	port            int
	usbOnly         bool
	httpServer      *http.Server
	listener        net.Listener
	clients         map[string]*clientSession
	lastError       string
	lastInjectError string
	transferMgr     *transfer.Manager
	onStateChange   func()
}

type clientSession struct {
	info    ActiveClient
	conn    *websocket.Conn
	writeMu sync.Mutex
}

func (s *clientSession) sendJSON(v any) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	_ = s.conn.SetWriteDeadline(time.Now().Add(writeWaitTimeout))
	return s.conn.WriteJSON(v)
}

/**
 * NewWSSServer constructs a WSSServer backed by authMgr, inj, and dedup cache.
 */
func NewWSSServer(authMgr *auth.Manager, inj TextInjector, dedup *protocol.DedupCache, port int, usbOnly bool) *WSSServer {
	if dedup == nil {
		dedup = protocol.NewDedupCache(protocol.DefaultDedupCapacity, protocol.DefaultDedupTTL, nil)
	}
	return &WSSServer{
		authMgr:  authMgr,
		injector: inj,
		dedup:    dedup,
		port:     port,
		usbOnly:  usbOnly,
		clients:  make(map[string]*clientSession),
		upgrader: websocket.Upgrader{
			ReadBufferSize:  4096,
			WriteBufferSize: 4096,
			CheckOrigin: func(r *http.Request) bool {
				return r.Header.Get("Origin") == ""
			},
		},
	}
}

/**
 * SetTransferManager attaches the media/file transfer manager to the shared TLS 17890 server.
 */
func (s *WSSServer) SetTransferManager(mgr *transfer.Manager) {
	s.mu.Lock()
	s.transferMgr = mgr
	s.mu.Unlock()
}

/**
 * SetOnStateChange registers an optional callback invoked when client connection or policy state changes.
 */
func (s *WSSServer) SetOnStateChange(fn func()) {
	s.mu.Lock()
	s.onStateChange = fn
	s.mu.Unlock()
}

func (s *WSSServer) notifyStateChange() {
	s.mu.RLock()
	fn := s.onStateChange
	s.mu.RUnlock()
	if fn != nil {
		go fn()
	}
}

/**
 * Start begins listening for TLS WebSocket connections on either 127.0.0.1 (USB-only)
 * or 0.0.0.0 (USB + Wi-Fi).
 */
func (s *WSSServer) Start() error {
	s.mu.Lock()
	if s.listener != nil {
		s.mu.Unlock()
		return nil
	}
	bindHost := "0.0.0.0"
	if s.usbOnly {
		bindHost = "127.0.0.1"
	}
	addr := fmt.Sprintf("%s:%d", bindHost, s.port)
	rawLn, err := net.Listen("tcp4", addr)
	if err != nil {
		s.lastError = err.Error()
		s.mu.Unlock()
		return fmt.Errorf("listen_wss(%s): %w", addr, err)
	}
	tlsLn := tls.NewListener(rawLn, s.authMgr.TLSConfig())

	mux := http.NewServeMux()
	mux.HandleFunc("/ws", s.handleWS)
	mux.HandleFunc("/api/v1/transfer/", func(w http.ResponseWriter, r *http.Request) {
		s.mu.RLock()
		mgr := s.transferMgr
		s.mu.RUnlock()
		if mgr == nil {
			http.Error(w, "transfer_unavailable", http.StatusNotFound)
			return
		}
		transfer.NewHTTPHandler(mgr, s.authMgr).ServeHTTP(w, r)
	})
	mux.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"status":"ok"}`))
	})

	srv := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
	}
	s.listener = tlsLn
	s.httpServer = srv
	s.lastError = ""
	isUSBOnly := s.usbOnly
	s.mu.Unlock()

	log.Printf("wss server listening on %s (usb_only=%v)", tlsLn.Addr().String(), isUSBOnly)

	go func() {
		if err := srv.Serve(tlsLn); err != nil && !errors.Is(err, http.ErrServerClosed) && !errors.Is(err, net.ErrClosed) {
			log.Printf("wss server stopped with error: %v", err)
			s.mu.Lock()
			s.lastError = err.Error()
			s.mu.Unlock()
		}
	}()
	return nil
}

/**
 * Stop gracefully shuts down the WSS server and closes active client sessions.
 */
func (s *WSSServer) Stop(ctx context.Context) error {
	s.mu.Lock()
	srv := s.httpServer
	ln := s.listener
	s.httpServer = nil
	s.listener = nil
	sessions := make([]*clientSession, 0, len(s.clients))
	for id, c := range s.clients {
		sessions = append(sessions, c)
		delete(s.clients, id)
	}
	s.mu.Unlock()

	for _, c := range sessions {
		_ = c.conn.Close()
	}
	if srv != nil {
		return srv.Shutdown(ctx)
	}
	if ln != nil {
		return ln.Close()
	}
	return nil
}

/**
 * SetUSBOnly restarts the listener on 127.0.0.1 (usbOnly=true) or 0.0.0.0 (usbOnly=false).
 */
func (s *WSSServer) SetUSBOnly(ctx context.Context, usbOnly bool) error {
	s.mu.RLock()
	prev := s.usbOnly
	same := prev == usbOnly && s.listener != nil
	s.mu.RUnlock()
	if same {
		return nil
	}
	if err := s.Stop(ctx); err != nil {
		log.Printf("wss server stop error during mode switch: %v", err)
	}
	s.mu.Lock()
	s.usbOnly = usbOnly
	s.mu.Unlock()
	if err := s.Start(); err != nil {
		s.mu.Lock()
		s.usbOnly = prev
		s.mu.Unlock()
		_ = s.Start()
		return err
	}
	return nil
}

/**
 * LastInjectError returns the most recent injection/UIPI error message, if any.
 */
func (s *WSSServer) LastInjectError() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.lastInjectError
}

/**
 * DisconnectClient forcefully terminates an active WebSocket connection by client ID.
 */
func (s *WSSServer) DisconnectClient(clientID string) {
	s.mu.Lock()
	sess, ok := s.clients[clientID]
	if ok {
		delete(s.clients, clientID)
	}
	s.mu.Unlock()
	if ok {
		_ = sess.conn.Close()
	}
}

/**
 * Addr returns the actual bound listen address (useful in tests with port 0).
 */
func (s *WSSServer) Addr() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.listener == nil {
		return ""
	}
	return s.listener.Addr().String()
}

/**
 * IsUSBOnly reports whether the server is bound strictly to 127.0.0.1.
 */
func (s *WSSServer) IsUSBOnly() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.usbOnly
}

/**
 * ActiveClients returns connected clients sorted deterministically by ClientID.
 */
func (s *WSSServer) ActiveClients() []ActiveClient {
	s.mu.RLock()
	defer s.mu.RUnlock()
	list := make([]ActiveClient, 0, len(s.clients))
	for _, c := range s.clients {
		list = append(list, c.info)
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].ClientID < list[j].ClientID
	})
	return list
}

func (s *WSSServer) handleWS(w http.ResponseWriter, r *http.Request) {
	conn, err := s.upgrader.Upgrade(w, r, nil)
	if err != nil {
		log.Printf("websocket upgrade failed from %s: %v", r.RemoteAddr, err)
		return
	}
	defer func() {
		_ = conn.Close()
	}()
	conn.SetReadLimit(1024 * 1024)

	sess := &clientSession{
		conn: conn,
	}

	// Enforce first-frame authentication before accepting any action.
	_ = conn.SetReadDeadline(time.Now().Add(authReadTimeout))
	_, rawAuth, err := conn.ReadMessage()
	if err != nil {
		log.Printf("auth frame read failed from %s: %v", r.RemoteAddr, err)
		return
	}
	authEnv, err := protocol.ParseEnvelope(rawAuth)
	if err != nil || authEnv.Type != protocol.TypeAuth {
		_ = s.sendAuthError(sess, authEnv.MsgID, "auth_required", "First frame must be a valid auth message")
		log.Printf("rejected unauthenticated first frame from %s", r.RemoteAddr)
		return
	}
	authReq, err := protocol.ParseAuthPayload(authEnv.Payload)
	if err != nil {
		_ = s.sendAuthError(sess, authEnv.MsgID, "invalid_auth_payload", err.Error())
		return
	}

	dev, ok, err := s.authMgr.Authenticate(authReq.ClientID, authReq.ClientName, authReq.Token, authReq.Channel)
	if err != nil {
		_ = s.sendAuthError(sess, authEnv.MsgID, "internal_auth_error", "Failed to verify credentials")
		log.Printf("auth internal error from %s: %v", r.RemoteAddr, err)
		return
	}
	if !ok {
		_ = s.sendAuthError(sess, authEnv.MsgID, "invalid_token", "Token verification failed")
		log.Printf("rejected invalid token for client %s from %s", authReq.ClientID, r.RemoteAddr)
		return
	}

	sess.info = ActiveClient{
		ClientID:           dev.ClientID,
		ClientName:         dev.ClientName,
		Channel:            authReq.Channel,
		RemoteAddr:         r.RemoteAddr,
		ConnectedAt:        time.Now().UTC(),
		AllowReceiveFromPC: authReq.AllowReceiveFromPC,
	}

	s.mu.Lock()
	if prev, exists := s.clients[dev.ClientID]; exists {
		_ = prev.conn.Close()
	}
	s.clients[dev.ClientID] = sess
	mgr := s.transferMgr
	s.mu.Unlock()
	s.notifyStateChange()

	defer func() {
		s.mu.Lock()
		if cur, exists := s.clients[dev.ClientID]; exists && cur == sess {
			delete(s.clients, dev.ClientID)
		}
		s.mu.Unlock()
		s.notifyStateChange()
		log.Printf("client disconnected: id=%s channel=%s", dev.ClientID, authReq.Channel)
	}()

	authOKPayload := protocol.AuthOKPayload{
		DeviceID:      s.authMgr.DeviceID(),
		PCName:        s.authMgr.PCName(),
		ServerVersion: version.Version,
		Channel:       authReq.Channel,
	}
	if mgr != nil {
		tp := mgr.ProtocolPolicy()
		authOKPayload.Capabilities = []string{protocol.CapabilityMediaTransferV1}
		authOKPayload.TransferPolicy = &tp
	}
	okEnv, _ := protocol.NewEnvelope(protocol.TypeAuthOK, authEnv.MsgID, time.Now().UnixMilli(), authOKPayload)
	if err := sess.sendJSON(okEnv); err != nil {
		return
	}
	log.Printf("client authenticated: id=%s name=%s channel=%s remote=%s", dev.ClientID, dev.ClientName, authReq.Channel, r.RemoteAddr)

	for {
		_ = conn.SetReadDeadline(time.Now().Add(idleReadTimeout))
		_, raw, err := conn.ReadMessage()
		if err != nil {
			return
		}
		env, err := protocol.ParseEnvelope(raw)
		if err != nil {
			_ = s.sendAck(sess, "", protocol.AckError, "invalid_envelope", err.Error())
			continue
		}
		s.handleAuthenticatedMessage(sess, env)
	}
}

func (s *WSSServer) handleAuthenticatedMessage(sess *clientSession, env protocol.Envelope) {
	switch env.Type {
	case protocol.TypePing:
		pong, _ := protocol.NewEnvelope(protocol.TypePong, env.MsgID, time.Now().UnixMilli(), nil)
		_ = sess.sendJSON(pong)
		return

	case protocol.TypeTextCommit:
		payload, err := protocol.ParseTextCommitPayload(env.Payload)
		if err != nil {
			_ = s.sendAck(sess, env.MsgID, protocol.AckError, "invalid_payload", err.Error())
			return
		}
		if !s.dedup.MarkIfNew(sess.info.ClientID + ":" + env.MsgID) {
			_ = s.sendAck(sess, env.MsgID, protocol.AckDedup, "", "")
			return
		}
		if err := s.injector.InjectText(payload.Text, payload.Mode, payload.AppendEnter); err != nil {
			log.Printf("text injection error (msg_id=%s): %v", env.MsgID, err)
			s.setLastInjectError(err.Error())
			_ = s.sendAck(sess, env.MsgID, protocol.AckError, "inject_failed", err.Error())
			return
		}
		s.setLastInjectError("")
		_ = s.sendAck(sess, env.MsgID, protocol.AckOK, "", "")
		return

	case protocol.TypeKeyAction:
		payload, err := protocol.ParseKeyActionPayload(env.Payload)
		if err != nil {
			_ = s.sendAck(sess, env.MsgID, protocol.AckError, "invalid_payload", err.Error())
			return
		}
		if !s.dedup.MarkIfNew(sess.info.ClientID + ":" + env.MsgID) {
			_ = s.sendAck(sess, env.MsgID, protocol.AckDedup, "", "")
			return
		}
		if err := s.injector.InjectKeyAction(payload.Key, payload.Repeat); err != nil {
			log.Printf("key action error (msg_id=%s key=%s): %v", env.MsgID, payload.Key, err)
			s.setLastInjectError(err.Error())
			_ = s.sendAck(sess, env.MsgID, protocol.AckError, "inject_failed", err.Error())
			return
		}
		s.setLastInjectError("")
		_ = s.sendAck(sess, env.MsgID, protocol.AckOK, "", "")
		return

	case protocol.TypeClipboardPush:
		payload, err := protocol.ParseClipboardPushPayload(env.Payload)
		if err != nil {
			_ = s.sendAck(sess, env.MsgID, protocol.AckError, "invalid_payload", err.Error())
			return
		}
		if !s.dedup.MarkIfNew(sess.info.ClientID + ":" + env.MsgID) {
			_ = s.sendAck(sess, env.MsgID, protocol.AckDedup, "", "")
			return
		}
		if err := s.injector.PushClipboard(payload.Text); err != nil {
			log.Printf("clipboard push error (msg_id=%s): %v", env.MsgID, err)
			s.setLastInjectError(err.Error())
			_ = s.sendAck(sess, env.MsgID, protocol.AckError, "clipboard_failed", err.Error())
			return
		}
		s.setLastInjectError("")
		_ = s.sendAck(sess, env.MsgID, protocol.AckOK, "", "")
		return

	case protocol.TypeTransferPolicySync:
		var syncPayload protocol.TransferPolicySyncPayload
		if err := json.Unmarshal(env.Payload, &syncPayload); err != nil {
			_ = s.sendAck(sess, env.MsgID, protocol.AckError, "invalid_payload", err.Error())
			return
		}
		if syncPayload.AllowReceiveFromPC != nil {
			s.mu.Lock()
			if active, ok := s.clients[sess.info.ClientID]; ok && active == sess {
				active.info.AllowReceiveFromPC = *syncPayload.AllowReceiveFromPC
			}
			s.mu.Unlock()
			s.notifyStateChange()
		}
		_ = s.sendAck(sess, env.MsgID, protocol.AckOK, "", "")
		return

	case protocol.TypeTransferDecision:
		var dec protocol.TransferDecisionPayload
		if err := json.Unmarshal(env.Payload, &dec); err != nil {
			_ = s.sendAck(sess, env.MsgID, protocol.AckError, "invalid_payload", err.Error())
			return
		}
		s.mu.RLock()
		mgr := s.transferMgr
		s.mu.RUnlock()
		if mgr != nil {
			mgr.HandleRemoteDecision(sess.info.ClientID, dec)
		}
		_ = s.sendAck(sess, env.MsgID, protocol.AckOK, "", "")
		return

	case protocol.TypeTransferStatus:
		var st protocol.TransferStatusPayload
		if err := json.Unmarshal(env.Payload, &st); err != nil {
			_ = s.sendAck(sess, env.MsgID, protocol.AckError, "invalid_payload", err.Error())
			return
		}
		s.mu.RLock()
		mgr := s.transferMgr
		s.mu.RUnlock()
		if mgr != nil {
			mgr.HandleRemoteStatus(sess.info.ClientID, st)
		}
		_ = s.sendAck(sess, env.MsgID, protocol.AckOK, "", "")
		return

	default:
		_ = s.sendAck(sess, env.MsgID, protocol.AckError, "unsupported_type", env.Type)
	}
}

/**
 * BroadcastTransferPolicy pushes the PC's current transfer policy and receive path to all connected phones.
 */
func (s *WSSServer) BroadcastTransferPolicy() {
	s.mu.RLock()
	mgr := s.transferMgr
	sessions := make([]*clientSession, 0, len(s.clients))
	for _, c := range s.clients {
		sessions = append(sessions, c)
	}
	s.mu.RUnlock()
	if mgr == nil || len(sessions) == 0 {
		return
	}
	tp := mgr.ProtocolPolicy()
	allow := tp.PCToPhone
	org := tp.OrganizeByType
	env, err := protocol.NewEnvelope(
		protocol.TypeTransferPolicySync,
		fmt.Sprintf("policy-%d", time.Now().UnixNano()),
		time.Now().UnixMilli(),
		protocol.TransferPolicySyncPayload{
			AllowPCToPhone: &allow,
			ReceiveDir:     tp.ReceiveDir,
			OrganizeByType: &org,
			MaxFileBytes:   tp.MaxFileBytes,
			ChunkSizeBytes: tp.ChunkSizeBytes,
		},
	)
	if err != nil {
		return
	}
	for _, sess := range sessions {
		_ = sess.sendJSON(env)
	}
}

/**
 * SendTransferOffer pushes a PC-to-Phone transfer offer over WSS to a specific connected client.
 */
func (s *WSSServer) SendTransferOffer(clientID string, offer protocol.TransferOfferPayload) error {
	s.mu.RLock()
	sess, ok := s.clients[clientID]
	s.mu.RUnlock()
	if !ok {
		return errors.New("client_not_connected")
	}
	env, err := protocol.NewEnvelope(
		protocol.TypeTransferOffer,
		"offer-"+offer.BatchID,
		time.Now().UnixMilli(),
		offer,
	)
	if err != nil {
		return err
	}
	return sess.sendJSON(env)
}

/**
 * SendTransferStatus sends a transfer status or cancellation event to a connected client.
 */
func (s *WSSServer) SendTransferStatus(clientID string, st protocol.TransferStatusPayload) {
	s.mu.RLock()
	sess, ok := s.clients[clientID]
	s.mu.RUnlock()
	if !ok {
		return
	}
	env, err := protocol.NewEnvelope(
		protocol.TypeTransferStatus,
		fmt.Sprintf("tst-%d", time.Now().UnixNano()),
		time.Now().UnixMilli(),
		st,
	)
	if err != nil {
		return
	}
	_ = sess.sendJSON(env)
}

func (s *WSSServer) sendAuthError(sess *clientSession, msgID, code, detail string) error {
	if msgID == "" {
		msgID = "auth-err"
	}
	env, _ := protocol.NewEnvelope(protocol.TypeAuthError, msgID, time.Now().UnixMilli(), protocol.AuthErrorPayload{
		Code:   code,
		Detail: detail,
	})
	return sess.sendJSON(env)
}

func (s *WSSServer) setLastInjectError(msg string) {
	s.mu.Lock()
	s.lastInjectError = msg
	s.mu.Unlock()
}

func (s *WSSServer) sendAck(sess *clientSession, refMsgID, status, errCode, detail string) error {
	ackID := "ack-" + refMsgID
	if len(ackID) > protocol.MaxMsgIDLen {
		ackID = ackID[:protocol.MaxMsgIDLen]
	}
	env, _ := protocol.NewEnvelope(protocol.TypeAck, ackID, time.Now().UnixMilli(), protocol.AckPayload{
		RefMsgID:  refMsgID,
		Status:    status,
		ErrorCode: errCode,
		Detail:    detail,
	})
	return sess.sendJSON(env)
}

/**
 * MarshalJSONHelper safely marshals any struct for tests or API handlers.
 */
func MarshalJSONHelper(v any) []byte {
	b, _ := json.Marshal(v)
	return b
}
