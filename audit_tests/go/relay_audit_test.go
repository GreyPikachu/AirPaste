package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

const auditTestToken = "audit-test-token"

type wsMessage struct {
	Type   string `json:"type"`
	Peer   string `json:"peer"`
	Status string `json:"status"`
	Role   string `json:"role"`
	Room   string `json:"room"`
}

func dialRelay(t *testing.T, baseURL, room, role string, headers http.Header) (*websocket.Conn, *http.Response, error) {
	return dialRelayWithToken(t, baseURL, room, role, "", headers)
}

func dialRelayWithToken(t *testing.T, baseURL, room, role, token string, headers http.Header) (*websocket.Conn, *http.Response, error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	wsURL := "ws" + strings.TrimPrefix(baseURL, "http") + "/ws?room=" + room + "&role=" + role
	if token != "" {
		wsURL += "&token=" + token
	}
	return websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: headers})
}

func dialRelayQuery(t *testing.T, baseURL, pathAndQuery string, headers http.Header) (*websocket.Conn, *http.Response, error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	wsURL := "ws" + strings.TrimPrefix(baseURL, "http") + pathAndQuery
	return websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: headers})
}

func readMessage(t *testing.T, conn *websocket.Conn, timeout time.Duration) (wsMessage, error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	_, reader, err := conn.Reader(ctx)
	if err != nil {
		return wsMessage{}, err
	}
	var msg wsMessage
	err = json.NewDecoder(reader).Decode(&msg)
	return msg, err
}

func mustRead(t *testing.T, conn *websocket.Conn) wsMessage {
	t.Helper()
	msg, err := readMessage(t, conn, 2*time.Second)
	if err != nil {
		t.Fatalf("read failed: %v", err)
	}
	return msg
}

type replacementRoom struct {
	android *websocket.Conn
	mac1    *websocket.Conn
	mac2    *websocket.Conn
}

func connectReplacementRoom(t *testing.T, tsURL, room string) replacementRoom {
	t.Helper()
	android, _, err := dialRelayWithToken(t, tsURL, room, "android", auditTestToken, nil)
	if err != nil {
		t.Fatalf("android dial failed: %v", err)
	}
	if msg := mustRead(t, android); msg.Type != "init" {
		t.Fatalf("android expected init, got %+v", msg)
	}

	mac1, _, err := dialRelayWithToken(t, tsURL, room, "macos", auditTestToken, nil)
	if err != nil {
		android.Close(websocket.StatusNormalClosure, "")
		t.Fatalf("mac1 dial failed: %v", err)
	}
	_ = mustRead(t, mac1) // init
	_ = mustRead(t, mac1) // android online
	if msg := mustRead(t, android); msg.Type != "presence" || msg.Peer != "macos" || msg.Status != "online" {
		t.Fatalf("android expected mac online, got %+v", msg)
	}

	mac2, _, err := dialRelayWithToken(t, tsURL, room, "macos", auditTestToken, nil)
	if err != nil {
		android.Close(websocket.StatusNormalClosure, "")
		mac1.Close(websocket.StatusNormalClosure, "")
		t.Fatalf("mac2 dial failed: %v", err)
	}
	return replacementRoom{android: android, mac1: mac1, mac2: mac2}
}

// Audit expectation: a new socket must receive init without waiting for the
// replaced socket's close handshake. The relay must close the superseded
// socket asynchronously so init reaches the replacement promptly.
func TestReplacementMacInitIsNotBlockedByOldSocket(t *testing.T) {
	ts, _ := setupTestServer(auditTestToken)
	defer ts.Close()

	room := connectReplacementRoom(t, ts.URL, "replacement-init")
	defer room.android.Close(websocket.StatusNormalClosure, "")
	defer room.mac1.Close(websocket.StatusNormalClosure, "")
	defer room.mac2.Close(websocket.StatusNormalClosure, "")

	start := time.Now()
	msg, err := readMessage(t, room.mac2, 6*time.Second)
	if err != nil {
		t.Fatalf("replacement socket received no init: %v", err)
	}
	elapsed := time.Since(start)
	if msg.Type != "init" {
		t.Fatalf("replacement expected init, got %+v", msg)
	}
	t.Logf("replacement init latency: %s", elapsed)
	if elapsed > 1*time.Second {
		t.Fatalf("replacement init was blocked behind old socket close for %s", elapsed)
	}
}

// Audit expectation: a superseded same-role socket must not make the surviving
// peer look offline while the replacement socket is still connected.
func TestSupersededMacSocketDoesNotEmitFalseOffline(t *testing.T) {
	ts, _ := setupTestServer(auditTestToken)
	defer ts.Close()

	room := connectReplacementRoom(t, ts.URL, "reconnect-race")
	defer room.android.Close(websocket.StatusNormalClosure, "")
	defer room.mac1.Close(websocket.StatusNormalClosure, "")
	defer room.mac2.Close(websocket.StatusNormalClosure, "")
	if msg, err := readMessage(t, room.mac2, 7*time.Second); err != nil || msg.Type != "init" {
		t.Fatalf("replacement socket expected init, got msg=%+v err=%v", msg, err)
	}
	_ = mustRead(t, room.mac2) // android online

	// mac1 is closed by the hub as superseded. Its deferred unregister must not
	// announce "macos offline" while mac2 is online.
	var received []wsMessage
	deadline := time.Now().Add(1200 * time.Millisecond)
	for time.Now().Before(deadline) {
		remaining := time.Until(deadline)
		if remaining < 50*time.Millisecond {
			break
		}
		msg, err := readMessage(t, room.android, remaining)
		if err != nil {
			break
		}
		received = append(received, msg)
	}

	for _, msg := range received {
		if msg.Type == "presence" && msg.Peer == "macos" && msg.Status == "offline" {
			t.Fatalf("stale macos socket emitted false offline after replacement is online; messages=%+v", received)
		}
	}
	if len(received) == 0 {
		t.Fatalf("no replacement presence received; test could not exercise reconnect race")
	}
}

// Audit expectation: an unauthenticated deployment must not accept a
// cross-origin WebSocket. The relay must fail closed when no token is set.
func TestUnauthenticatedRelayRejectsCrossOriginClient(t *testing.T) {
	ts, _ := setupTestServer("")
	defer ts.Close()

	header := http.Header{}
	header.Set("Origin", "https://evil.example")
	conn, _, err := dialRelay(t, ts.URL, "open-room", "android", header)
	if err == nil {
		_ = conn.Close(websocket.StatusNormalClosure, "")
		t.Fatal("cross-origin client was accepted by an unauthenticated relay")
	}
}

// Audit expectation: a relay started without an auth token must fail closed.
func TestEmptyRelayTokenConfigurationRejectsAnonymousClient(t *testing.T) {
	ts, _ := setupTestServer("")
	defer ts.Close()

	// No Origin and no token: the defect is the missing server-side token
	// configuration, not an origin check.
	conn, _, err := dialRelay(t, ts.URL, "missing-token-config", "android", nil)
	if err == nil {
		_ = conn.Close(websocket.StatusNormalClosure, "")
		t.Fatal("relay with no configured auth token accepted an anonymous client; startup must fail closed")
	}
}

// Audit expectation: Origin is an allowlist even when authentication is
// enabled.
func TestRelayRejectsDisallowedOriginWithValidToken(t *testing.T) {
	ts, _ := setupTestServer("valid-secret-token")
	defer ts.Close()

	header := http.Header{}
	header.Set("Origin", "https://evil.example")
	conn, _, err := dialRelayQuery(
		t,
		ts.URL,
		"/ws?room=origin-room&role=android&token=valid-secret-token",
		header,
	)
	if err == nil {
		_ = conn.Close(websocket.StatusNormalClosure, "")
		t.Fatal("relay accepted a disallowed Origin even with a valid token; OriginPatterns must be an allowlist")
	}
}

// Audit expectation: startup exits non-zero when no token is configured.
func TestRelayStartupRequiresAuthToken(t *testing.T) {
	t.Setenv("RELAY_AUTH_TOKEN", "")
	t.Setenv("RELAY_AUTH_TOKEN_FILE", "")

	if err := run([]string{"-port", ":0"}, io.Discard); err == nil {
		t.Fatal("relay startup succeeded without an auth token; startup must fail closed")
	}
}

// Audit expectation: a wrong token is rejected with 401.
func TestRelayRejectsBadToken(t *testing.T) {
	ts, _ := setupTestServer("valid-secret-token")
	defer ts.Close()

	conn, resp, err := dialRelayQuery(t, ts.URL, "/ws?room=bad-token&role=android&token=wrong-token", nil)
	if err == nil {
		_ = conn.Close(websocket.StatusNormalClosure, "")
		t.Fatal("relay accepted an invalid auth token")
	}
	if resp == nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 Unauthorized for bad token, got: %v", resp)
	}
}

// Audit expectation: a bare wildcard Origin is never accepted.
func TestRelayRejectsWildcardOrigin(t *testing.T) {
	ts, _ := setupTestServer("valid-secret-token")
	defer ts.Close()

	header := http.Header{}
	header.Set("Origin", "*")
	conn, _, err := dialRelayQuery(
		t,
		ts.URL,
		"/ws?room=wildcard-origin&role=android&token=valid-secret-token",
		header,
	)
	if err == nil {
		_ = conn.Close(websocket.StatusNormalClosure, "")
		t.Fatal("relay accepted Origin: *")
	}
}

// Audit expectation: a valid token plus an explicitly allowed Origin succeeds.
func TestRelayAcceptsAllowedOriginWithValidToken(t *testing.T) {
	ts, _ := setupTestServer("valid-secret-token", "allowed.example")
	defer ts.Close()

	header := http.Header{}
	header.Set("Origin", "https://allowed.example")
	conn, _, err := dialRelayQuery(
		t,
		ts.URL,
		"/ws?room=allowed-origin&role=android&token=valid-secret-token",
		header,
	)
	if err != nil {
		t.Fatalf("allowed Origin was rejected: %v", err)
	}
	defer conn.Close(websocket.StatusNormalClosure, "")

	if msg := mustRead(t, conn); msg.Type != "init" {
		t.Fatalf("expected init on allowed Origin, got %+v", msg)
	}
}
