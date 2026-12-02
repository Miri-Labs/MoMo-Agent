package main

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func sha256Hex(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

func TestRelayRejectsPlaintextHTTPAndBadRegistrationKey(t *testing.T) {
	srv := httptest.NewServer(NewRelayServer("top-secret-key", 16).Handler())
	defer srv.Close()

	// Plaintext HTTP route under /c/ must always be rejected with 403.
	resp, err := http.Get(srv.URL + "/c/routingTokenExample123456/v1/capabilities")
	if err != nil {
		t.Fatalf("GET plaintext route: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for plaintext /c/ route, got %d", resp.StatusCode)
	}

	// Health endpoint reports 0 agents.
	hresp, err := http.Get(srv.URL + "/healthz")
	if err != nil {
		t.Fatalf("GET /healthz: %v", err)
	}
	defer hresp.Body.Close()
	if hresp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 /healthz, got %d", hresp.StatusCode)
	}

	// Bad registration key closes with 4003.
	wsURL := strings.Replace(srv.URL, "http://", "ws://", 1)
	th := sha256Hex("routingTokenExample123456")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	conn, _, err := websocket.Dial(ctx, wsURL+"/agent?th="+th, nil)
	if err != nil {
		t.Fatalf("dial agent: %v", err)
	}
	defer conn.CloseNow()
	reg, _ := json.Marshal(relayFrame{T: "register", TokenHash: th, Name: "MoMo", Key: "wrong-key"})
	if err := conn.Write(ctx, websocket.MessageText, reg); err != nil {
		t.Fatalf("write register: %v", err)
	}
	_, _, err = conn.Read(ctx)
	if websocket.CloseStatus(err) != websocket.StatusCode(4003) {
		t.Fatalf("expected close code 4003 for wrong key, got status=%d err=%v", websocket.CloseStatus(err), err)
	}
}

func TestRelayEndToEndRoomAndAgentPreemption(t *testing.T) {
	srv := httptest.NewServer(NewRelayServer("reg-key", 16).Handler())
	defer srv.Close()

	wsURL := strings.Replace(srv.URL, "http://", "ws://", 1)
	routingToken := "routingTokenForMoMoE2E1234567890"
	th := sha256Hex(routingToken)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Register agent #1.
	agent1, _, err := websocket.Dial(ctx, wsURL+"/agent?th="+th, nil)
	if err != nil {
		t.Fatalf("dial agent1: %v", err)
	}
	defer agent1.CloseNow()
	reg, _ := json.Marshal(relayFrame{T: "register", TokenHash: th, Name: "MoMo", Key: "reg-key"})
	if err := agent1.Write(ctx, websocket.MessageText, reg); err != nil {
		t.Fatalf("write register: %v", err)
	}
	_, raw, err := agent1.Read(ctx)
	if err != nil {
		t.Fatalf("read registered: %v", err)
	}
	var regResp relayFrame
	if err := json.Unmarshal(raw, &regResp); err != nil || regResp.T != "registered" {
		t.Fatalf("unexpected register response: %s", string(raw))
	}

	// Agent loop echoes handshake text and binary ciphertext.
	agentDone := make(chan error, 1)
	go func() {
		for {
			_, data, err := agent1.Read(ctx)
			if err != nil {
				agentDone <- err
				return
			}
			var f relayFrame
			if err := json.Unmarshal(data, &f); err != nil {
				continue
			}
			switch f.T {
			case "wopen":
				out, _ := json.Marshal(relayFrame{T: "wopened", ID: f.ID})
				_ = agent1.Write(ctx, websocket.MessageText, out)
			case "wmsg":
				if f.S != "" {
					out, _ := json.Marshal(relayFrame{T: "wmsg", ID: f.ID, S: "echo:" + f.S})
					_ = agent1.Write(ctx, websocket.MessageText, out)
				} else if f.B != "" {
					rawBytes, _ := base64.StdEncoding.DecodeString(f.B)
					out, _ := json.Marshal(relayFrame{T: "wmsg", ID: f.ID, B: base64.StdEncoding.EncodeToString(append([]byte("ok:"), rawBytes...))})
					_ = agent1.Write(ctx, websocket.MessageText, out)
				}
			}
		}
	}()

	// Connect client over /c/<routingToken>/__alma_e2e__.
	client, _, err := websocket.Dial(ctx, wsURL+"/c/"+routingToken+"/__alma_e2e__", nil)
	if err != nil {
		t.Fatalf("dial client: %v", err)
	}
	defer client.CloseNow()

	// Text handshake frame roundtrip.
	if err := client.Write(ctx, websocket.MessageText, []byte(`{"t":"hi"}`)); err != nil {
		t.Fatalf("client write text: %v", err)
	}
	mType, data, err := client.Read(ctx)
	if err != nil || mType != websocket.MessageText || string(data) != `echo:{"t":"hi"}` {
		t.Fatalf("unexpected text reply: type=%v data=%q err=%v", mType, string(data), err)
	}

	// Binary ciphertext frame roundtrip.
	if err := client.Write(ctx, websocket.MessageBinary, []byte{0xde, 0xad, 0xbe, 0xef}); err != nil {
		t.Fatalf("client write binary: %v", err)
	}
	mType, data, err = client.Read(ctx)
	if err != nil || mType != websocket.MessageBinary || string(data) != "ok:\xde\xad\xbe\xef" {
		t.Fatalf("unexpected binary reply: type=%v data=%x err=%v", mType, data, err)
	}

	// Register agent #2 with same tokenHash -> preempts agent #1 with code 4000.
	agent2, _, err := websocket.Dial(ctx, wsURL+"/agent?th="+th, nil)
	if err != nil {
		t.Fatalf("dial agent2: %v", err)
	}
	defer agent2.CloseNow()
	if err := agent2.Write(ctx, websocket.MessageText, reg); err != nil {
		t.Fatalf("write register agent2: %v", err)
	}
	_, raw2, err := agent2.Read(ctx)
	if err != nil || !strings.Contains(string(raw2), `"registered"`) {
		t.Fatalf("expected agent2 registered, got %q err=%v", string(raw2), err)
	}

	agent1Err := <-agentDone
	if websocket.CloseStatus(agent1Err) != websocket.StatusCode(4000) {
		t.Fatalf("expected agent1 preempted with 4000, got status=%d err=%v", websocket.CloseStatus(agent1Err), agent1Err)
	}
}
