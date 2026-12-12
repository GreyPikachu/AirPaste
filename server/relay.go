package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// Global sync.Pool for 32 KB chunk streaming buffers.
// Zero-allocation streaming: large images/files (15-50 MB) flow through
// without inflating memory or triggering garbage collector thrashing.
var bufPool = sync.Pool{
	New: func() any {
		b := make([]byte, 32*1024)
		return &b
	},
}

// Hub manages active relay rooms and global authentication.
type Hub struct {
	mu             sync.RWMutex
	rooms          map[string]*Room
	authToken      string
	allowedOrigins []string
	startTime      time.Time
}

// NewHub initializes an AirPaste Relay Hub.
// allowedOrigins is an explicit host allowlist for browser Origin headers.
// An empty allowlist rejects every cross-origin request.
func NewHub(authToken string, allowedOrigins ...string) *Hub {
	origins := make([]string, 0, len(allowedOrigins))
	for _, origin := range allowedOrigins {
		origin = strings.TrimSpace(origin)
		// A bare "*" would disable the allowlist. Startup validation rejects it;
		// ignore it here as defense in depth for direct Hub construction.
		if origin == "" || origin == "*" {
			continue
		}
		origins = append(origins, origin)
	}
	return &Hub{
		rooms:          make(map[string]*Room),
		authToken:      strings.TrimSpace(authToken),
		allowedOrigins: origins,
		startTime:      time.Now(),
	}
}

// Room represents an isolated relay session keyed by roomId (SHA-256 of pairing key).
type Room struct {
	id    string
	mu    sync.RWMutex
	peers map[string]*Client // key: role ("android", "macos")

	// presenceMu serializes presence notifications for this room. Membership
	// changes can happen concurrently, but each notification is re-validated
	// against the current peer snapshot before it is written so a stale event
	// cannot overwrite a newer presence state.
	presenceMu sync.Mutex
}

// Client represents a connected peer inside a room.
type Client struct {
	role    string
	room    *Room
	conn    *websocket.Conn
	writeMu sync.Mutex
}

// Protocol Message DTOs (strictly no emojis in status strings)
type InitMessage struct {
	Type string `json:"type"`
	Room string `json:"room"`
	Role string `json:"role"`
}

type PresenceMessage struct {
	Type   string `json:"type"`
	Peer   string `json:"peer"`
	Status string `json:"status"` // "online" or "offline"
}

type PingPongMessage struct {
	Type string `json:"type"`
}

type HealthResponse struct {
	Status      string `json:"status"`
	UptimeSec   int64  `json:"uptime_sec"`
	ActiveRooms int    `json:"active_rooms"`
}

// sendJSON safely marshals and writes a text frame under writeMu.
func (c *Client) sendJSON(ctx context.Context, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return fmt.Errorf("marshal json: %w", err)
	}

	c.writeMu.Lock()
	defer c.writeMu.Unlock()

	return c.conn.Write(ctx, websocket.MessageText, data)
}

// forwardBinary streams binary frames from reader to target peer using sync.Pool buffer.
func (c *Client) forwardBinary(ctx context.Context, peer *Client, reader io.Reader) error {
	peer.writeMu.Lock()
	defer peer.writeMu.Unlock()

	writer, err := peer.conn.Writer(ctx, websocket.MessageBinary)
	if err != nil {
		return fmt.Errorf("open peer binary writer: %w", err)
	}

	bufPtr := bufPool.Get().(*[]byte)
	defer bufPool.Put(bufPtr)

	if _, err := io.CopyBuffer(writer, reader, *bufPtr); err != nil {
		_ = writer.Close()
		return fmt.Errorf("copy buffer: %w", err)
	}

	if err := writer.Close(); err != nil {
		return fmt.Errorf("close peer binary writer: %w", err)
	}
	return nil
}

func (r *Room) getOtherPeer(role string) *Client {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.getOtherPeerLocked(role)
}

func (r *Room) getOtherPeerLocked(role string) *Client {
	for peerRole, client := range r.peers {
		if peerRole != role {
			return client
		}
	}
	return nil
}

// notifyOnline announces a newly registered client and its snapshot peer.
// The snapshot is validated under presenceMu so a superseded connection cannot
// announce itself after its replacement has already become current.
func (r *Room) notifyOnline(ctx context.Context, client, otherPeer *Client) {
	r.presenceMu.Lock()
	defer r.presenceMu.Unlock()

	r.mu.RLock()
	clientCurrent := r.peers[client.role] == client
	otherCurrent := otherPeer != nil && r.peers[otherPeer.role] == otherPeer
	r.mu.RUnlock()

	if !clientCurrent || !otherCurrent {
		return
	}

	_ = client.sendJSON(ctx, PresenceMessage{
		Type:   "presence",
		Peer:   otherPeer.role,
		Status: "online",
	})
	_ = otherPeer.sendJSON(ctx, PresenceMessage{
		Type:   "presence",
		Peer:   client.role,
		Status: "online",
	})
}

// notifyOffline announces that a client left, but only if it was not replaced
// in the meantime. The remaining peer snapshot is re-validated under
// presenceMu before writing.
func (r *Room) notifyOffline(ctx context.Context, client, remainingPeer *Client) {
	r.presenceMu.Lock()
	defer r.presenceMu.Unlock()

	r.mu.RLock()
	roleStillOccupied := r.peers[client.role] != nil
	remainingCurrent := remainingPeer != nil && r.peers[remainingPeer.role] == remainingPeer
	r.mu.RUnlock()

	if roleStillOccupied || !remainingCurrent {
		return
	}

	_ = remainingPeer.sendJSON(ctx, PresenceMessage{
		Type:   "presence",
		Peer:   client.role,
		Status: "offline",
	})
}

// register registers or replaces a client connection in the given room.
func (h *Hub) register(roomID, role string, conn *websocket.Conn) (*Client, *Client, error) {
	h.mu.Lock()
	room, exists := h.rooms[roomID]
	if !exists {
		room = &Room{
			id:    roomID,
			peers: make(map[string]*Client),
		}
		h.rooms[roomID] = room
	}
	h.mu.Unlock()

	room.mu.Lock()
	oldClient, hasOld := room.peers[role]
	client := &Client{
		role: role,
		room: room,
		conn: conn,
	}
	room.peers[role] = client
	otherPeer := room.getOtherPeerLocked(role)
	room.mu.Unlock()

	// If a client with the same role already exists, close it without blocking
	// the replacement's init: CloseNow skips the 5s close handshake, and the
	// goroutine keeps even its internal cleanup off the handshake path.
	if hasOld && oldClient != nil {
		slog.Warn("replacing existing peer with same role", "room", roomID, "role", role)
		go func(conn *websocket.Conn) {
			_ = conn.CloseNow()
		}(oldClient.conn)
	}

	return client, otherPeer, nil
}

// unregister removes a client and notifies remaining peer.
func (h *Hub) unregister(client *Client) {
	room := client.room
	room.mu.Lock()
	current, ok := room.peers[client.role]
	if !ok || current != client {
		room.mu.Unlock()
		return
	}

	delete(room.peers, client.role)
	remainingPeer := room.getOtherPeerLocked(client.role)
	isEmpty := len(room.peers) == 0
	room.mu.Unlock()

	if remainingPeer != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		room.notifyOffline(ctx, client, remainingPeer)
	}

	if isEmpty {
		h.mu.Lock()
		if r, ok := h.rooms[room.id]; ok && r == room {
			room.mu.RLock()
			stillEmpty := len(room.peers) == 0
			room.mu.RUnlock()
			if stillEmpty {
				delete(h.rooms, room.id)
				slog.Debug("evicted empty room", "room", room.id)
			}
		}
		h.mu.Unlock()
	}
}

// validateAuth performs constant-time comparison against configured token.
func (h *Hub) validateAuth(r *http.Request) bool {
	if h.authToken == "" {
		return false // Fail closed: no configured token means no access.
	}

	token := strings.TrimSpace(r.URL.Query().Get("token"))
	if token == "" {
		authHeader := r.Header.Get("Authorization")
		if strings.HasPrefix(authHeader, "Bearer ") {
			token = strings.TrimSpace(strings.TrimPrefix(authHeader, "Bearer "))
		}
	}

	if token == "" {
		return false
	}

	return subtle.ConstantTimeCompare([]byte(token), []byte(h.authToken)) == 1
}

// validateOrigin requires every browser Origin header to match the explicit
// allowlist. Requests without an Origin header are allowed for native clients.
func (h *Hub) validateOrigin(r *http.Request) bool {
	origin := strings.TrimSpace(r.Header.Get("Origin"))
	if origin == "" {
		return true
	}

	u, err := url.Parse(origin)
	if err != nil || u.Host == "" {
		return false
	}
	originHost := strings.ToLower(u.Host)

	for _, pattern := range h.allowedOrigins {
		matched, err := filepath.Match(strings.ToLower(pattern), originHost)
		if err != nil {
			continue
		}
		if matched {
			return true
		}
	}
	return false
}

// HandleHealth returns server uptime and room count.
func (h *Hub) HandleHealth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "Method Not Allowed", http.StatusMethodNotAllowed)
		return
	}

	h.mu.RLock()
	roomCount := len(h.rooms)
	h.mu.RUnlock()

	resp := HealthResponse{
		Status:      "ok",
		UptimeSec:   int64(time.Since(h.startTime).Seconds()),
		ActiveRooms: roomCount,
	}

	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(resp)
}

// HandleWS handles WebSocket upgrade, presence handshake, and relay streaming.
func (h *Hub) HandleWS(w http.ResponseWriter, r *http.Request) {
	if !h.validateAuth(r) {
		slog.Warn("unauthorized websocket connection attempt", "remote", r.RemoteAddr)
		http.Error(w, "Unauthorized", http.StatusUnauthorized)
		return
	}
	if !h.validateOrigin(r) {
		slog.Warn("disallowed websocket origin", "origin", r.Header.Get("Origin"), "remote", r.RemoteAddr)
		http.Error(w, "Forbidden", http.StatusForbidden)
		return
	}

	roomID := strings.TrimSpace(r.URL.Query().Get("room"))
	if roomID == "" {
		roomID = strings.TrimSpace(r.Header.Get("X-Room-ID"))
	}

	role := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("role")))
	if role == "" {
		role = strings.ToLower(strings.TrimSpace(r.Header.Get("X-Device-Role")))
	}

	if roomID == "" || (role != "android" && role != "macos") {
		slog.Warn("invalid ws connection params", "room", roomID, "role", role, "remote", r.RemoteAddr)
		http.Error(w, "Bad Request: room and valid role (android/macos) required", http.StatusBadRequest)
		return
	}

	// Disable permessage-deflate compression: payloads are already AES-256-GCM encrypted
	// and compressed, saving CPU and ~300KB RAM per connection.
	opts := &websocket.AcceptOptions{
		CompressionMode: websocket.CompressionDisabled,
		OriginPatterns:  h.allowedOrigins,
	}

	conn, err := websocket.Accept(w, r, opts)
	if err != nil {
		slog.Error("websocket accept failed", "err", err)
		return
	}
	defer conn.Close(websocket.StatusInternalError, "terminating connection")
	conn.SetReadLimit(64 * 1024 * 1024)

	client, otherPeer, err := h.register(roomID, role, conn)
	if err != nil {
		slog.Error("register client failed", "err", err)
		return
	}
	defer h.unregister(client)

	slog.Info("peer connected", "room", roomID, "role", role, "remote", r.RemoteAddr)

	ctx := r.Context()

	// 1. Send init acknowledgement
	if err := client.sendJSON(ctx, InitMessage{
		Type: "init",
		Room: roomID,
		Role: role,
	}); err != nil {
		slog.Error("failed to send init message", "err", err)
		return
	}

	// 2. Presence exchange (strictly no emojis)
	if otherPeer != nil {
		client.room.notifyOnline(ctx, client, otherPeer)
	}

	// 3. Message loop
	for {
		msgType, reader, err := conn.Reader(ctx)
		if err != nil {
			if errors.Is(err, context.Canceled) ||
				websocket.CloseStatus(err) == websocket.StatusNormalClosure ||
				websocket.CloseStatus(err) == websocket.StatusGoingAway {
				slog.Info("peer disconnected normally", "room", roomID, "role", role)
			} else {
				slog.Info("peer connection dropped", "room", roomID, "role", role, "err", err)
			}
			break
		}

		switch msgType {
		case websocket.MessageBinary:
			peer := client.room.getOtherPeer(role)
			if peer == nil {
				// No peer connected in this room; discard stream cleanly
				bufPtr := bufPool.Get().(*[]byte)
				_, _ = io.CopyBuffer(io.Discard, reader, *bufPtr)
				bufPool.Put(bufPtr)
				continue
			}

			if err := client.forwardBinary(ctx, peer, reader); err != nil {
				slog.Error("binary forwarding error", "from", role, "to", peer.role, "err", err)
			}

		case websocket.MessageText:
			data, err := io.ReadAll(reader)
			if err != nil {
				slog.Error("read text message error", "err", err)
				continue
			}

			var pingMsg PingPongMessage
			if err := json.Unmarshal(data, &pingMsg); err == nil && pingMsg.Type == "ping" {
				_ = client.sendJSON(ctx, PingPongMessage{Type: "pong"})
			}
		}
	}
}
