package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

const testAuthToken = "test-relay-auth-token"

func setupTestServer(authToken string, allowedOrigins ...string) (*httptest.Server, *Hub) {
	hub := NewHub(authToken, allowedOrigins...)
	mux := http.NewServeMux()
	mux.HandleFunc("/health", hub.HandleHealth)
	mux.HandleFunc("/ws", hub.HandleWS)
	return httptest.NewServer(mux), hub
}

func dialTestRelay(t *testing.T, baseURL, room, role string) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	wsURL := "ws" + strings.TrimPrefix(baseURL, "http") + "/ws?room=" + room + "&role=" + role + "&token=" + url.QueryEscape(testAuthToken)
	conn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("dial %s failed: %v", role, err)
	}
	return conn
}

func readTestInit(t *testing.T, conn *websocket.Conn, timeout time.Duration) InitMessage {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	_, reader, err := conn.Reader(ctx)
	if err != nil {
		t.Fatalf("read init failed: %v", err)
	}
	data, err := io.ReadAll(reader)
	if err != nil {
		t.Fatalf("drain init failed: %v", err)
	}
	var init InitMessage
	if err := json.Unmarshal(data, &init); err != nil {
		t.Fatalf("decode init failed: %v", err)
	}
	if init.Type != "init" {
		t.Fatalf("expected init, got %s", string(data))
	}
	return init
}

func readTestPresence(t *testing.T, conn *websocket.Conn, timeout time.Duration) PresenceMessage {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	_, reader, err := conn.Reader(ctx)
	if err != nil {
		t.Fatalf("read presence failed: %v", err)
	}
	data, err := io.ReadAll(reader)
	if err != nil {
		t.Fatalf("drain presence failed: %v", err)
	}
	var presence PresenceMessage
	if err := json.Unmarshal(data, &presence); err != nil {
		t.Fatalf("decode presence failed: %v", err)
	}
	if presence.Type != "presence" {
		t.Fatalf("expected presence, got %s", string(data))
	}
	return presence
}

func TestHealthEndpoint(t *testing.T) {
	ts, _ := setupTestServer(testAuthToken)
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
	ts, _ := setupTestServer(testAuthToken)
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/ws"
	roomID := "session-test-room-12345"

	// 1. Connect macOS client
	macConn, _, err := websocket.Dial(ctx, wsURL+"?room="+roomID+"&role=macos&token="+url.QueryEscape(testAuthToken), nil)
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
	androidConn, _, err := websocket.Dial(ctx, wsURL+"?room="+roomID+"&role=android&token="+url.QueryEscape(testAuthToken), nil)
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
	ts, _ := setupTestServer(testAuthToken)
	defer ts.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/ws"
	conn, _, err := websocket.Dial(ctx, wsURL+"?room=pingroom&role=macos&token="+url.QueryEscape(testAuthToken), nil)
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

func TestReplacementInitIsPrompt(t *testing.T) {
	ts, _ := setupTestServer(testAuthToken)
	defer ts.Close()

	android := dialTestRelay(t, ts.URL, "replacement-latency", "android")
	defer android.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, android, 2*time.Second)

	mac1 := dialTestRelay(t, ts.URL, "replacement-latency", "macos")
	defer mac1.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, mac1, 2*time.Second)

	start := time.Now()
	mac2 := dialTestRelay(t, ts.URL, "replacement-latency", "macos")
	defer mac2.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, mac2, 6*time.Second)
	elapsed := time.Since(start)

	if elapsed > time.Second {
		t.Fatalf("replacement init took %s, want <= 1s", elapsed)
	}
	t.Logf("replacement init latency: %s", elapsed)
}

func TestSupersededSocketClosesEventually(t *testing.T) {
	ts, _ := setupTestServer(testAuthToken)
	defer ts.Close()

	android := dialTestRelay(t, ts.URL, "superseded-close", "android")
	defer android.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, android, 2*time.Second)

	mac1 := dialTestRelay(t, ts.URL, "superseded-close", "macos")
	defer mac1.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, mac1, 2*time.Second)

	mac2 := dialTestRelay(t, ts.URL, "superseded-close", "macos")
	defer mac2.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, mac2, 2*time.Second)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	start := time.Now()
	for {
		if _, _, err := mac1.Reader(ctx); err != nil {
			break
		}
	}
	if ctx.Err() != nil {
		t.Fatalf("superseded socket still open after %s", 5*time.Second)
	}
	t.Logf("superseded socket closed in %s", time.Since(start))
}

func TestRepeatedReconnectNoDeadlock(t *testing.T) {
	ts, _ := setupTestServer(testAuthToken)
	defer ts.Close()

	android := dialTestRelay(t, ts.URL, "reconnect-loop", "android")
	defer android.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, android, 2*time.Second)

	const rounds = 20
	conns := make([]*websocket.Conn, 0, rounds)
	defer func() {
		for _, conn := range conns {
			_ = conn.Close(websocket.StatusNormalClosure, "")
		}
	}()

	var maxLatency time.Duration
	for i := 0; i < rounds; i++ {
		start := time.Now()
		conn := dialTestRelay(t, ts.URL, "reconnect-loop", "macos")
		conns = append(conns, conn)
		_ = readTestInit(t, conn, 2*time.Second)
		latency := time.Since(start)
		if latency > maxLatency {
			maxLatency = latency
		}
		if latency > time.Second {
			t.Fatalf("round %d replacement init took %s, want <= 1s", i, latency)
		}
	}
	t.Logf("%d reconnects completed, max init latency: %s", rounds, maxLatency)
}

func TestReconnectPresenceOrdering(t *testing.T) {
	ts, _ := setupTestServer(testAuthToken)
	defer ts.Close()

	android := dialTestRelay(t, ts.URL, "presence-reconnect-order", "android")
	defer android.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, android, 2*time.Second)

	mac1 := dialTestRelay(t, ts.URL, "presence-reconnect-order", "macos")
	defer mac1.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, mac1, 2*time.Second)
	if presence := readTestPresence(t, mac1, 2*time.Second); presence.Peer != "android" || presence.Status != "online" {
		t.Fatalf("mac1 expected android online, got %+v", presence)
	}
	if presence := readTestPresence(t, android, 2*time.Second); presence.Peer != "macos" || presence.Status != "online" {
		t.Fatalf("android expected mac1 online, got %+v", presence)
	}

	// A normal disconnect must still emit offline before the replacement joins.
	_ = mac1.Close(websocket.StatusNormalClosure, "reconnect")
	if presence := readTestPresence(t, android, 2*time.Second); presence.Peer != "macos" || presence.Status != "offline" {
		t.Fatalf("android expected macos offline after disconnect, got %+v", presence)
	}

	mac2 := dialTestRelay(t, ts.URL, "presence-reconnect-order", "macos")
	defer mac2.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, mac2, 2*time.Second)
	if presence := readTestPresence(t, mac2, 2*time.Second); presence.Peer != "android" || presence.Status != "online" {
		t.Fatalf("replacement expected android online, got %+v", presence)
	}
	if presence := readTestPresence(t, android, 2*time.Second); presence.Peer != "macos" || presence.Status != "online" {
		t.Fatalf("android expected replacement macos online, got %+v", presence)
	}

	// The replacement is now current: no stale offline may arrive afterwards.
	deadline := time.Now().Add(300 * time.Millisecond)
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			break
		}
		ctx, cancel := context.WithTimeout(context.Background(), remaining)
		_, reader, err := android.Reader(ctx)
		cancel()
		if err != nil {
			break
		}
		data, err := io.ReadAll(reader)
		if err != nil {
			break
		}
		var presence PresenceMessage
		if json.Unmarshal(data, &presence) == nil &&
			presence.Type == "presence" &&
			presence.Peer == "macos" &&
			presence.Status == "offline" {
			t.Fatalf("stale macos offline arrived after replacement online: %+v", presence)
		}
	}
}

func TestConcurrentReconnectPresenceOrdering(t *testing.T) {
	ts, _ := setupTestServer(testAuthToken)
	defer ts.Close()

	android := dialTestRelay(t, ts.URL, "presence-concurrent-reconnect", "android")
	defer android.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, android, 2*time.Second)

	mac1 := dialTestRelay(t, ts.URL, "presence-concurrent-reconnect", "macos")
	defer mac1.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, mac1, 2*time.Second)
	if presence := readTestPresence(t, mac1, 2*time.Second); presence.Peer != "android" || presence.Status != "online" {
		t.Fatalf("mac1 expected android online, got %+v", presence)
	}
	if presence := readTestPresence(t, android, 2*time.Second); presence.Peer != "macos" || presence.Status != "online" {
		t.Fatalf("android expected mac1 online, got %+v", presence)
	}

	// Collect every presence event while the old socket disconnects and the
	// replacement connects at the same time.
	events := make(chan PresenceMessage, 32)
	go func() {
		defer close(events)
		ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
		defer cancel()
		for {
			_, reader, err := android.Reader(ctx)
			if err != nil {
				return
			}
			data, err := io.ReadAll(reader)
			if err != nil {
				return
			}
			var presence PresenceMessage
			if json.Unmarshal(data, &presence) != nil || presence.Type != "presence" {
				continue
			}
			events <- presence
		}
	}()

	closeDone := make(chan struct{})
	go func() {
		_ = mac1.Close(websocket.StatusNormalClosure, "reconnect")
		close(closeDone)
	}()

	mac2 := dialTestRelay(t, ts.URL, "presence-concurrent-reconnect", "macos")
	defer mac2.Close(websocket.StatusNormalClosure, "")
	_ = readTestInit(t, mac2, 2*time.Second)
	<-closeDone

	var macPresence []PresenceMessage
	for presence := range events {
		if presence.Peer == "macos" {
			macPresence = append(macPresence, presence)
		}
	}

	seenReplacementOnline := false
	for _, presence := range macPresence {
		switch presence.Status {
		case "online":
			seenReplacementOnline = true
		case "offline":
			if seenReplacementOnline {
				t.Fatalf("stale macos offline followed replacement online: %+v", macPresence)
			}
		}
	}
	if !seenReplacementOnline {
		t.Fatalf("replacement presence was never announced: %+v", macPresence)
	}
}

func TestRunFailsWithoutAuthToken(t *testing.T) {
	t.Setenv("RELAY_AUTH_TOKEN", "")
	t.Setenv("RELAY_AUTH_TOKEN_FILE", "")

	err := run([]string{"-port", ":0"}, io.Discard)
	if err == nil {
		t.Fatal("expected startup to fail without an auth token")
	}
	if !strings.Contains(strings.ToLower(err.Error()), "token") {
		t.Fatalf("expected token configuration error, got: %v", err)
	}
}

func TestResolveAuthTokenFromFile(t *testing.T) {
	tokenPath := filepath.Join(t.TempDir(), "relay-token")
	if err := os.WriteFile(tokenPath, []byte("  file-secret-token\n"), 0o600); err != nil {
		t.Fatalf("write token file: %v", err)
	}

	token, err := resolveAuthToken("", tokenPath)
	if err != nil {
		t.Fatalf("resolve token from file: %v", err)
	}
	if token != "file-secret-token" {
		t.Fatalf("unexpected token from file: %q", token)
	}
}

func TestResolveAuthTokenRejectsEmptyFile(t *testing.T) {
	tokenPath := filepath.Join(t.TempDir(), "relay-token")
	if err := os.WriteFile(tokenPath, []byte(" \n\t"), 0o600); err != nil {
		t.Fatalf("write token file: %v", err)
	}

	if _, err := resolveAuthToken("", tokenPath); err == nil {
		t.Fatal("expected empty token file to be rejected")
	}
}

func TestParseAllowedOrigins(t *testing.T) {
	origins, err := parseAllowedOrigins(" https://relay.example.com, *.example.net, ")
	if err != nil {
		t.Fatalf("parse allowed origins: %v", err)
	}
	if len(origins) != 2 || origins[0] != "relay.example.com" || origins[1] != "*.example.net" {
		t.Fatalf("unexpected origins: %#v", origins)
	}

	if _, err := parseAllowedOrigins("*"); err == nil {
		t.Fatal("expected bare wildcard origin to be rejected")
	}
}

func dialWithOrigin(t *testing.T, tsURL, origin string) (*websocket.Conn, *http.Response, error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	wsURL := "ws" + strings.TrimPrefix(tsURL, "http") +
		"/ws?room=origin-test&role=android&token=" + url.QueryEscape(testAuthToken)
	header := http.Header{}
	header.Set("Origin", origin)
	return websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: header})
}

func TestOriginAllowlistRejectsDisallowedOrigins(t *testing.T) {
	ts, _ := setupTestServer(testAuthToken, "allowed.example")
	defer ts.Close()

	for _, origin := range []string{"https://evil.example", "*", ts.URL} {
		conn, resp, err := dialWithOrigin(t, ts.URL, origin)
		if err == nil {
			_ = conn.Close(websocket.StatusNormalClosure, "")
			t.Fatalf("expected Origin %q to be rejected", origin)
		}
		if resp == nil || resp.StatusCode != http.StatusForbidden {
			t.Fatalf("expected Origin %q to be rejected with 403, got: %v", origin, resp)
		}
	}
}

func TestOriginAllowlistAcceptsConfiguredOrigin(t *testing.T) {
	ts, _ := setupTestServer(testAuthToken, "allowed.example")
	defer ts.Close()

	conn, _, err := dialWithOrigin(t, ts.URL, "https://allowed.example")
	if err != nil {
		t.Fatalf("expected allowed Origin to connect: %v", err)
	}
	defer conn.Close(websocket.StatusNormalClosure, "")

	init := readTestInit(t, conn, 2*time.Second)
	if init.Type != "init" || init.Role != "android" {
		t.Fatalf("unexpected init on allowed origin: %+v", init)
	}
}
