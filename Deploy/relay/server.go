// Stateless blind end-to-end encrypted WebSocket relay for MoMo Agent.
//
// Wire-compatible with Apps/MacApp/Access/relay_access.py and
// Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RelayTransport.swift.
//
// Security invariant:
//   - The relay only matches sha256(routingToken) -> registered agent socket.
//   - All application traffic enters via /c/<routingToken>/__alma_e2e__ and carries
//     opaque P-256 ECDH + AES-256-GCM ciphertext. Plaintext HTTP under /c/ is rejected 403.
package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/coder/websocket"
)

const (
	maxWebSocketMessageBytes = 1024 * 1024 // 1 MiB (chunked E2EE uploads use 48 KiB frames)
	defaultMaxRoomsPerAgent  = 64
	registerReadTimeout      = 15 * time.Second
	roomOpenTimeout          = 10 * time.Second
	writeTimeout             = 15 * time.Second
	agentPingInterval        = 25 * time.Second
	agentPingTimeout         = 10 * time.Second
)

var (
	tokenHashPattern    = regexp.MustCompile(`^[0-9a-f]{64}$`)
	routingTokenPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{16,128}$`)
)

type relayFrame struct {
	T         string `json:"t"`
	ID        string `json:"id,omitempty"`
	Path      string `json:"path,omitempty"`
	TokenHash string `json:"tokenHash,omitempty"`
	Name      string `json:"name,omitempty"`
	Key       string `json:"key,omitempty"`
	S         string `json:"s,omitempty"`
	B         string `json:"b,omitempty"`
	Code      int    `json:"code,omitempty"`
	Message   string `json:"message,omitempty"`
}

type clientMsg struct {
	msgType     websocket.MessageType
	payload     []byte
	isClose     bool
	closeCode   websocket.StatusCode
	closeReason string
}

type clientRoom struct {
	id         string
	conn       *websocket.Conn
	opened     chan error
	openedOnce sync.Once
	out        chan clientMsg
	closeOnce  sync.Once
}

func newClientRoom(id string, conn *websocket.Conn) *clientRoom {
	return &clientRoom{
		id:     id,
		conn:   conn,
		opened: make(chan error, 1),
		out:    make(chan clientMsg, 128),
	}
}

func (r *clientRoom) markOpened(err error) {
	r.openedOnce.Do(func() {
		r.opened <- err
		close(r.opened)
	})
}

// closeGraceful enqueues a close sentinel onto r.out so previously queued wmsg frames
// (such as final hres/hend/herr frames) flush cleanly to the client before closing.
func (r *clientRoom) closeGraceful(code websocket.StatusCode, reason string) {
	r.markOpened(errors.New(reason))
	select {
	case r.out <- clientMsg{isClose: true, closeCode: code, closeReason: reason}:
	default:
		r.close(code, reason)
	}
}

func (r *clientRoom) close(code websocket.StatusCode, reason string) {
	r.closeOnce.Do(func() {
		r.markOpened(errors.New(reason))
		go func() {
			_ = r.conn.Close(code, reason)
		}()
	})
}

func (r *clientRoom) closeSync(code websocket.StatusCode, reason string) {
	r.closeOnce.Do(func() {
		r.markOpened(errors.New(reason))
		_ = r.conn.Close(code, reason)
	})
}

func (r *clientRoom) closeNow(reason string) {
	r.closeOnce.Do(func() {
		r.markOpened(errors.New(reason))
		_ = r.conn.CloseNow()
	})
}

type agentSession struct {
	tokenHash string
	conn      *websocket.Conn
	writeMu   sync.Mutex

	roomsMu sync.Mutex
	rooms   map[string]*clientRoom
	closed  bool
}

func newAgentSession(tokenHash string, conn *websocket.Conn) *agentSession {
	return &agentSession{
		tokenHash: tokenHash,
		conn:      conn,
		rooms:     make(map[string]*clientRoom),
	}
}

func (a *agentSession) sendJSON(ctx context.Context, frame relayFrame) error {
	raw, err := json.Marshal(frame)
	if err != nil {
		return err
	}
	a.writeMu.Lock()
	defer a.writeMu.Unlock()
	wctx, cancel := context.WithTimeout(ctx, writeTimeout)
	defer cancel()
	return a.conn.Write(wctx, websocket.MessageText, raw)
}

func (a *agentSession) addRoom(room *clientRoom, limit int) bool {
	a.roomsMu.Lock()
	defer a.roomsMu.Unlock()
	if a.closed || len(a.rooms) >= limit {
		return false
	}
	a.rooms[room.id] = room
	return true
}

func (a *agentSession) getRoom(id string) *clientRoom {
	a.roomsMu.Lock()
	defer a.roomsMu.Unlock()
	return a.rooms[id]
}

func (a *agentSession) removeRoom(id string) *clientRoom {
	a.roomsMu.Lock()
	defer a.roomsMu.Unlock()
	room := a.rooms[id]
	delete(a.rooms, id)
	return room
}

func (a *agentSession) closeAllRooms(code websocket.StatusCode, reason string) {
	a.roomsMu.Lock()
	a.closed = true
	rooms := make([]*clientRoom, 0, len(a.rooms))
	for _, r := range a.rooms {
		rooms = append(rooms, r)
	}
	a.rooms = make(map[string]*clientRoom)
	a.roomsMu.Unlock()

	for _, r := range rooms {
		r.close(code, reason)
	}
}

type RelayServer struct {
	registrationKey  string
	maxRoomsPerAgent int

	mu     sync.RWMutex
	agents map[string]*agentSession
}

func NewRelayServer(registrationKey string, maxRoomsPerAgent int) *RelayServer {
	if maxRoomsPerAgent <= 0 {
		maxRoomsPerAgent = defaultMaxRoomsPerAgent
	}
	return &RelayServer{
		registrationKey:  registrationKey,
		maxRoomsPerAgent: maxRoomsPerAgent,
		agents:           make(map[string]*agentSession),
	}
}

func (s *RelayServer) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", s.handleHealth)
	mux.HandleFunc("/agent", s.handleAgent)
	mux.HandleFunc("/c/", s.handleClient)
	return mux
}

func (s *RelayServer) handleHealth(w http.ResponseWriter, r *http.Request) {
	s.mu.RLock()
	count := len(s.agents)
	s.mu.RUnlock()
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"ok":     true,
		"agents": count,
	})
}

func (s *RelayServer) handleAgent(w http.ResponseWriter, r *http.Request) {
	tokenHash := r.URL.Query().Get("th")
	if !tokenHashPattern.MatchString(tokenHash) {
		http.Error(w, "invalid tokenHash", http.StatusBadRequest)
		return
	}

	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		InsecureSkipVerify: true,
	})
	if err != nil {
		return
	}
	conn.SetReadLimit(maxWebSocketMessageBytes)

	regCtx, regCancel := context.WithTimeout(r.Context(), registerReadTimeout)
	msgType, raw, err := conn.Read(regCtx)
	regCancel()
	if err != nil || msgType != websocket.MessageText {
		_ = conn.Close(websocket.StatusPolicyViolation, "expected register frame")
		return
	}

	var reg relayFrame
	if err := json.Unmarshal(raw, &reg); err != nil || reg.T != "register" || reg.TokenHash != tokenHash {
		_ = conn.Close(websocket.StatusCode(4002), "invalid registration")
		return
	}
	if s.registrationKey != "" && subtle.ConstantTimeCompare([]byte(reg.Key), []byte(s.registrationKey)) != 1 {
		_ = conn.Close(websocket.StatusCode(4003), "invalid registration key")
		return
	}

	agent := newAgentSession(tokenHash, conn)
	s.mu.Lock()
	previous := s.agents[tokenHash]
	s.agents[tokenHash] = agent
	s.mu.Unlock()

	if previous != nil {
		previous.closeAllRooms(websocket.StatusGoingAway, "agent replaced")
		go func(old *agentSession) {
			_ = old.conn.Close(websocket.StatusCode(4000), "replaced")
		}(previous)
	}

	defer func() {
		s.mu.Lock()
		if s.agents[tokenHash] == agent {
			delete(s.agents, tokenHash)
		}
		s.mu.Unlock()
		agent.closeAllRooms(websocket.StatusGoingAway, "agent disconnected")
		_ = conn.CloseNow()
	}()

	if err := agent.sendJSON(r.Context(), relayFrame{T: "registered"}); err != nil {
		return
	}

	pingDone := make(chan struct{})
	defer close(pingDone)
	go func() {
		ticker := time.NewTicker(agentPingInterval)
		defer ticker.Stop()
		for {
			select {
			case <-pingDone:
				return
			case <-r.Context().Done():
				return
			case <-ticker.C:
				pctx, pcancel := context.WithTimeout(r.Context(), agentPingTimeout)
				err := conn.Ping(pctx)
				pcancel()
				if err != nil {
					_ = conn.CloseNow()
					return
				}
			}
		}
	}()

	for {
		mType, data, err := conn.Read(r.Context())
		if err != nil {
			return
		}
		if mType != websocket.MessageText {
			continue
		}
		var frame relayFrame
		if err := json.Unmarshal(data, &frame); err != nil {
			continue
		}
		switch frame.T {
		case "wopened":
			if room := agent.getRoom(frame.ID); room != nil {
				room.markOpened(nil)
			}
		case "werr":
			if room := agent.removeRoom(frame.ID); room != nil {
				msg := frame.Message
				if msg == "" {
					msg = "room rejected"
				}
				room.close(websocket.StatusPolicyViolation, msg)
			}
		case "wclose":
			if room := agent.removeRoom(frame.ID); room != nil {
				code := sanitizeCloseCode(frame.Code)
				room.closeGraceful(code, "closed by agent")
			}
		case "wmsg":
			room := agent.getRoom(frame.ID)
			if room == nil {
				continue
			}
			var out clientMsg
			if frame.S != "" {
				out = clientMsg{msgType: websocket.MessageText, payload: []byte(frame.S)}
			} else if frame.B != "" {
				decoded, err := base64.StdEncoding.DecodeString(frame.B)
				if err != nil {
					if r := agent.removeRoom(frame.ID); r != nil {
						r.close(websocket.StatusPolicyViolation, "malformed binary payload")
					}
					continue
				}
				out = clientMsg{msgType: websocket.MessageBinary, payload: decoded}
			} else {
				continue
			}
			select {
			case room.out <- out:
			default:
				// Slow client backpressure: drop only this client room and notify agent asynchronously
				// so a slow phone never blocks handleAgent's read loop or stalls sibling rooms.
				if r := agent.removeRoom(frame.ID); r != nil {
					r.closeNow("client backpressure")
				}
				roomID := frame.ID
				go func() {
					bctx, bcancel := context.WithTimeout(context.Background(), 2*time.Second)
					defer bcancel()
					_ = agent.sendJSON(bctx, relayFrame{T: "wclose", ID: roomID, Code: int(websocket.StatusPolicyViolation)})
				}()
			}
		}
	}
}

func (s *RelayServer) handleClient(w http.ResponseWriter, r *http.Request) {
	// Expected path: /c/<routingToken>/__alma_e2e__
	trimmed := strings.TrimPrefix(r.URL.Path, "/c/")
	parts := strings.SplitN(trimmed, "/", 2)
	if len(parts) != 2 || !routingTokenPattern.MatchString(parts[0]) {
		http.Error(w, "invalid relay route", http.StatusNotFound)
		return
	}
	routingToken := parts[0]
	subpath := "/" + parts[1]

	// Reject any non-E2E plaintext HTTP request outright so a misconfigured client
	// can never leak credentials or bypass end-to-end encryption.
	if subpath != "/__alma_e2e__" {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error":"E2E tunnel required"}`))
		return
	}

	sum := sha256.Sum256([]byte(routingToken))
	tokenHash := hex.EncodeToString(sum[:])

	s.mu.RLock()
	agent := s.agents[tokenHash]
	s.mu.RUnlock()
	if agent == nil {
		http.Error(w, "agent offline", http.StatusServiceUnavailable)
		return
	}

	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		InsecureSkipVerify: true,
	})
	if err != nil {
		return
	}
	conn.SetReadLimit(maxWebSocketMessageBytes)

	roomID := randomRoomID()
	room := newClientRoom(roomID, conn)
	if !agent.addRoom(room, s.maxRoomsPerAgent) {
		_ = conn.Close(websocket.StatusTryAgainLater, "too many active rooms")
		return
	}

	defer func() {
		if removed := agent.removeRoom(roomID); removed != nil {
			closeCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			_ = agent.sendJSON(closeCtx, relayFrame{T: "wclose", ID: roomID, Code: int(websocket.StatusNormalClosure)})
			cancel()
		}
		room.close(websocket.StatusNormalClosure, "")
	}()

	if err := agent.sendJSON(r.Context(), relayFrame{T: "wopen", ID: roomID, Path: subpath}); err != nil {
		room.close(websocket.StatusGoingAway, "agent write failed")
		return
	}

	openTimer := time.NewTimer(roomOpenTimeout)
	select {
	case err := <-room.opened:
		openTimer.Stop()
		if err != nil {
			room.close(websocket.StatusPolicyViolation, err.Error())
			return
		}
	case <-openTimer.C:
		room.close(websocket.StatusGoingAway, "agent open timeout")
		return
	case <-r.Context().Done():
		openTimer.Stop()
		return
	}

	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	// Dedicated writer goroutine for agent -> client frames.
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case msg := <-room.out:
				if msg.isClose {
					// Send the WebSocket Close frame BEFORE cancelling ctx so coder/websocket
					// does not immediately abort TCP with 1006 Abnormal Closure.
					room.closeSync(msg.closeCode, msg.closeReason)
					cancel()
					return
				}
				wctx, wcancel := context.WithTimeout(ctx, writeTimeout)
				err := conn.Write(wctx, msg.msgType, msg.payload)
				wcancel()
				if err != nil {
					cancel()
					room.closeNow("client write failed")
					return
				}
			}
		}
	}()

	// Reader loop for client -> agent frames.
	for {
		mType, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var frame relayFrame
		switch mType {
		case websocket.MessageText:
			frame = relayFrame{T: "wmsg", ID: roomID, S: string(data)}
		case websocket.MessageBinary:
			frame = relayFrame{T: "wmsg", ID: roomID, B: base64.StdEncoding.EncodeToString(data)}
		default:
			continue
		}
		if err := agent.sendJSON(ctx, frame); err != nil {
			return
		}
	}
}

func randomRoomID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("r-%d", time.Now().UnixNano())
	}
	return hex.EncodeToString(b[:])
}

func sanitizeCloseCode(code int) websocket.StatusCode {
	switch {
	case code == 1000 || code == 1001 || code == 1002 || code == 1003 || code == 1007 || code == 1008 || code == 1009 || code == 1011:
		return websocket.StatusCode(code)
	case code >= 3000 && code <= 4999:
		return websocket.StatusCode(code)
	default:
		return websocket.StatusNormalClosure
	}
}

func main() {
	port := strings.TrimSpace(os.Getenv("PORT"))
	if port == "" {
		port = "8787"
	}
	addr := strings.TrimSpace(os.Getenv("BIND_ADDR"))
	if addr == "" {
		addr = ":" + port
	}
	regKey := os.Getenv("RELAY_REGISTRATION_KEY")
	maxRooms := defaultMaxRoomsPerAgent
	if v := strings.TrimSpace(os.Getenv("MAX_ROOMS_PER_AGENT")); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			maxRooms = n
		}
	}

	relay := NewRelayServer(regKey, maxRooms)
	srv := &http.Server{
		Addr:              addr,
		Handler:           relay.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	errCh := make(chan error, 1)
	go func() {
		log.Printf("momo-relay listening on %s (registration_key_enabled=%v max_rooms_per_agent=%d)", addr, regKey != "", maxRooms)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
		close(errCh)
	}()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	select {
	case err := <-errCh:
		if err != nil {
			log.Fatalf("server failed: %v", err)
		}
	case sig := <-sigCh:
		log.Printf("received %s, shutting down", sig)
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	}
}
