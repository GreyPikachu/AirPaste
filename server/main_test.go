package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func setupTestServer(authToken string) (*httptest.Server, *Hub) {
	hub := NewHub(authToken)
	mux := http.NewServeMux()
	mux.HandleFunc("/health", hub.HandleHealth)
	mux.HandleFunc("/ws", hub.HandleWS)
	return httptest.NewServer(mux), hub
}

func TestHealthEndpoint(t *testing.T) {
	ts, _ := setupTestServer("")
	defer ts.Close()

	resp, err := http.Get(ts.URL + "/health")
	if err != nil {
		t.Fatalf("GET /health failed: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected status 200, got %d", resp.StatusCode)
	}

	var health HealthResponse
	if err := json.NewDecoder(resp.Body).Decode(&health); err != nil {
		t.Fatalf("decode health json failed: %v", err)
	}

	if health.Status != "ok" {
		t.Errorf("expected status 'ok', got '%s'", health.Status)
	}
	if health.ActiveRooms != 0 {
		t.Errorf("expected active_rooms 0, got %d", health.ActiveRooms)
	}
}

func TestAuthValidation(t *testing.T) {
	ts, _ := setupTestServer("valid-secret-token")
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/ws"

	// 1. Missing token -> should fail with 401
	_, resp, err := websocket.Dial(ctx, wsURL+"?room=test&role=macos", nil)
	if err == nil {
		t.Fatal("expected dial error without token, got nil")
	}
	if resp == nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected status 401 Unauthorized, got: %v", resp)
	}

	// 2. Invalid token -> should fail with 401
	_, resp, err = websocket.Dial(ctx, wsURL+"?room=test&role=macos&token=wrong-token", nil)
	if err == nil {
		t.Fatal("expected dial error with wrong token, got nil")
	}
	if resp == nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected status 401 Unauthorized, got: %v", resp)
	}

	// 3. Valid token but missing role -> should fail with 400
	_, resp, err = websocket.Dial(ctx, wsURL+"?room=test&token=valid-secret-token", nil)
	if err == nil {
		t.Fatal("expected dial error with missing role, got nil")
	}
	if resp == nil || resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected status 400 Bad Request, got: %v", resp)
	}
}

func TestPresenceAndBinaryStreaming(t *testing.T) {
	ts, _ := setupTestServer("")
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/ws"
	roomID := "session-test-room-12345"

	// 1. Connect macOS client
	macConn, _, err := websocket.Dial(ctx, wsURL+"?room="+roomID+"&role=macos", nil)
	if err != nil {
		t.Fatalf("macOS client dial failed: %v", err)
	}
	defer macConn.Close(websocket.StatusNormalClosure, "")

	// Read init on macOS client
	var macInit InitMessage
	_, macInitReader, err := macConn.Reader(ctx)
	if err != nil {
		t.Fatalf("read mac init failed: %v", err)
	}
	if err := json.NewDecoder(macInitReader).Decode(&macInit); err != nil {
		t.Fatalf("decode mac init failed: %v", err)
	}
	if macInit.Type != "init" || macInit.Role != "macos" || macInit.Room != roomID {
		t.Fatalf("invalid init message on mac: %+v", macInit)
	}

	// 2. Connect Android client
	androidConn, _, err := websocket.Dial(ctx, wsURL+"?room="+roomID+"&role=android", nil)
	if err != nil {
		t.Fatalf("android client dial failed: %v", err)
	}

	// Read init on Android client
	var androidInit InitMessage
	_, androidInitReader, err := androidConn.Reader(ctx)
	if err != nil {
		t.Fatalf("read android init failed: %v", err)
	}
	if err := json.NewDecoder(androidInitReader).Decode(&androidInit); err != nil {
		t.Fatalf("decode android init failed: %v", err)
	}
	if androidInit.Type != "init" || androidInit.Role != "android" {
		t.Fatalf("invalid init message on android: %+v", androidInit)
	}

	// 3. Verify presence: Android receives that macOS is online
	var androidPresence PresenceMessage
	_, androidPresReader, err := androidConn.Reader(ctx)
	if err != nil {
		t.Fatalf("read presence on android failed: %v", err)
	}
	if err := json.NewDecoder(androidPresReader).Decode(&androidPresence); err != nil {
		t.Fatalf("decode presence on android failed: %v", err)
	}
	if androidPresence.Type != "presence" || androidPresence.Peer != "macos" || androidPresence.Status != "online" {
		t.Fatalf("unexpected presence received on android: %+v", androidPresence)
	}

	// 4. Verify presence: macOS receives that Android is online
	var macPresence PresenceMessage
	_, macPresReader, err := macConn.Reader(ctx)
	if err != nil {
		t.Fatalf("read presence on mac failed: %v", err)
	}
	if err := json.NewDecoder(macPresReader).Decode(&macPresence); err != nil {
		t.Fatalf("decode presence on mac failed: %v", err)
	}
	if macPresence.Type != "presence" || macPresence.Peer != "android" || macPresence.Status != "online" {
		t.Fatalf("unexpected presence received on mac: %+v", macPresence)
	}

	// Verify absence of any emojis in status
	if strings.ContainsAny(macPresence.Status, "🟢🔴⚪️") {
		t.Errorf("presence status contains forbidden emojis: %s", macPresence.Status)
	}

	// 5. Test binary streaming (E2EE Blind Relay)
	payload := []byte("encrypted-airpaste-full-quality-payload-test-chunk-12345")
	if err := androidConn.Write(ctx, websocket.MessageBinary, payload); err != nil {
		t.Fatalf("android binary write failed: %v", err)
	}

	msgType, macPayloadReader, err := macConn.Reader(ctx)
	if err != nil {
		t.Fatalf("mac read binary failed: %v", err)
	}
	if msgType != websocket.MessageBinary {
		t.Fatalf("expected binary message type, got: %v", msgType)
	}
	receivedPayload, err := io.ReadAll(macPayloadReader)
	if err != nil {
		t.Fatalf("mac read payload data failed: %v", err)
	}
	if string(receivedPayload) != string(payload) {
		t.Fatalf("payload mismatch: expected '%s', got '%s'", payload, receivedPayload)
	}

	// 6. Test presence on disconnect: close Android client
	_ = androidConn.Close(websocket.StatusNormalClosure, "disconnecting")

	var macOfflinePresence PresenceMessage
	_, macOfflineReader, err := macConn.Reader(ctx)
	if err != nil {
		t.Fatalf("read offline presence on mac failed: %v", err)
	}
	if err := json.NewDecoder(macOfflineReader).Decode(&macOfflinePresence); err != nil {
		t.Fatalf("decode offline presence failed: %v", err)
	}
	if macOfflinePresence.Type != "presence" || macOfflinePresence.Peer != "android" || macOfflinePresence.Status != "offline" {
		t.Fatalf("expected offline presence for android, got: %+v", macOfflinePresence)
	}
}

func TestPingPong(t *testing.T) {
	ts, _ := setupTestServer("")
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/ws"
	conn, _, err := websocket.Dial(ctx, wsURL+"?room=pingroom&role=macos", nil)
	if err != nil {
		t.Fatalf("dial failed: %v", err)
	}
	defer conn.Close(websocket.StatusNormalClosure, "")

	// Read and drain init message
	_, initReader, err := conn.Reader(ctx)
	if err != nil {
		t.Fatalf("read init failed: %v", err)
	}
	if _, err := io.Copy(io.Discard, initReader); err != nil {
		t.Fatalf("drain init failed: %v", err)
	}

	// Send ping JSON
	pingJSON := []byte(`{"type":"ping"}`)
	if err := conn.Write(ctx, websocket.MessageText, pingJSON); err != nil {
		t.Fatalf("write ping failed: %v", err)
	}

	// Read pong JSON
	_, pongReader, err := conn.Reader(ctx)
	if err != nil {
		t.Fatalf("read pong failed: %v", err)
	}
	data, _ := io.ReadAll(pongReader)

	var pong PingPongMessage
	if err := json.Unmarshal(data, &pong); err != nil || pong.Type != "pong" {
		t.Fatalf("expected pong response, got: %s", string(data))
	}
}
