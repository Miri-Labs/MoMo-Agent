// Copyright (c) MoMo Agent contributors. SPDX-License-Identifier: BSD-3-Clause
package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/h2c"
)

type countingListener struct {
	net.Listener
	accepts atomic.Int32
}

func (l *countingListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err == nil {
		l.accepts.Add(1)
	}
	return c, err
}

func TestDefaultValidateTailnetPeer(t *testing.T) {
	for _, valid := range []string{"100.64.0.1:8767", "100.118.16.18:8767", "100.127.255.254:8767"} {
		if _, err := defaultValidateTailnetPeer(valid); err != nil {
			t.Fatalf("expected valid peer %q, got %v", valid, err)
		}
	}
	for _, invalid := range []string{
		"", "127.0.0.1:8767", "192.168.1.1:8767", "100.63.255.255:8767",
		"100.128.0.1:8767", "100.64.0.1:80", "100.64.0.1:443", "[fd7a:115c:a1e0::1]:8767",
	} {
		if _, err := defaultValidateTailnetPeer(invalid); err == nil {
			t.Fatalf("expected invalid peer %q to be rejected", invalid)
		}
	}
}

func TestMoMoClientBridgeH2CMultiplexingLanesAndRebind(t *testing.T) {
	var seenHeaders sync.Map
	releaseSSE := make(chan struct{})
	backendMux := http.NewServeMux()
	backendMux.HandleFunc("/echo", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get(momoLocalProxyAuthHeader) != "" || r.Header.Get(momoTailnetPeerHeader) != "" || r.Header.Get(momoLaneHeader) != "" {
			t.Errorf("internal bridge headers leaked to upstream: %v", r.Header)
		}
		seenHeaders.Store(r.URL.Query().Get("id"), r.Proto)
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"proto":%q,"id":%q}`, r.Proto, r.URL.Query().Get("id"))
	})
	backendMux.HandleFunc("/sse", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: ready\n\n")
		w.(http.Flusher).Flush()
		<-releaseSSE
		fmt.Fprint(w, "data: done\n\n")
		w.(http.Flusher).Flush()
	})

	rawLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	cntLn := &countingListener{Listener: rawLn}
	h2s := &http2.Server{MaxConcurrentStreams: 128}
	backendSrv := &http.Server{Handler: h2c.NewHandler(backendMux, h2s)}
	go func() { _ = backendSrv.Serve(cntLn) }()
	defer backendSrv.Close()
	peerAddr := rawLn.Addr().String()

	dialer := &net.Dialer{Timeout: 5 * time.Second}
	bridge, err := newMoMoClientBridge(dialer.DialContext, func(raw string) (string, error) {
		if raw != peerAddr {
			return "", fmt.Errorf("unexpected peer %q", raw)
		}
		return raw, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.close()

	addr, token, err := bridge.ensureListener(false)
	if err != nil {
		t.Fatal(err)
	}
	client := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{Proxy: nil}}

	// 1. Auth rejection without token.
	unauthReq, _ := http.NewRequest("GET", "http://"+addr+"/echo?id=unauth", nil)
	unauthReq.Header.Set(momoTailnetPeerHeader, peerAddr)
	resp, err := client.Do(unauthReq)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 without bridge auth, got %d", resp.StatusCode)
	}

	// 2. Open SSE stream on interactive lane + run 4 concurrent interactive requests;
	// all 5 must multiplex over HTTP/2 on a SINGLE TCP connection to the backend.
	sseReq, _ := http.NewRequest("GET", "http://"+addr+"/sse", nil)
	sseReq.Header.Set(momoLocalProxyAuthHeader, token)
	sseReq.Header.Set(momoTailnetPeerHeader, peerAddr)
	sseReq.Header.Set(momoLaneHeader, "interactive")
	sseResp, err := client.Do(sseReq)
	if err != nil {
		t.Fatal(err)
	}
	defer sseResp.Body.Close()
	reader := bufio.NewReader(sseResp.Body)
	firstLine, err := reader.ReadString('\n')
	if err != nil || firstLine != "data: ready\n" {
		t.Fatalf("SSE failed to flush immediately: line=%q err=%v", firstLine, err)
	}

	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			req, _ := http.NewRequest("GET", fmt.Sprintf("http://%s/echo?id=i%d", addr, idx), nil)
			req.Header.Set(momoLocalProxyAuthHeader, token)
			req.Header.Set(momoTailnetPeerHeader, peerAddr)
			req.Header.Set(momoLaneHeader, "interactive")
			r, err := client.Do(req)
			if err != nil {
				t.Errorf("interactive request %d failed: %v", idx, err)
				return
			}
			body, _ := io.ReadAll(r.Body)
			r.Body.Close()
			if r.StatusCode != 200 || !strings.Contains(string(body), "HTTP/2.0") {
				t.Errorf("expected HTTP/2.0 200, got %d %s", r.StatusCode, string(body))
			}
		}(i)
	}
	wg.Wait()
	if got := cntLn.accepts.Load(); got != 1 {
		t.Fatalf("expected all 5 interactive streams (SSE + 4 GETs) on 1 TCP conn, got %d accepts", got)
	}

	// 3. Bulk lane must open its own separate TCP connection (2 total) so bulk cannot HoL-block interactive.
	bulkReq, _ := http.NewRequest("GET", "http://"+addr+"/echo?id=bulk1", nil)
	bulkReq.Header.Set(momoLocalProxyAuthHeader, token)
	bulkReq.Header.Set(momoTailnetPeerHeader, peerAddr)
	bulkReq.Header.Set(momoLaneHeader, "bulk")
	bulkResp, err := client.Do(bulkReq)
	if err != nil {
		t.Fatal(err)
	}
	bulkBody, _ := io.ReadAll(bulkResp.Body)
	bulkResp.Body.Close()
	if bulkResp.StatusCode != 200 || !strings.Contains(string(bulkBody), "HTTP/2.0") {
		t.Fatalf("expected bulk HTTP/2.0 200, got %d %s", bulkResp.StatusCode, string(bulkBody))
	}
	if got := cntLn.accepts.Load(); got != 2 {
		t.Fatalf("expected bulk lane to use separate TCP conn (2 total), got %d", got)
	}
	close(releaseSSE)

	// 4. Simulate iOS reclaiming the local 127.0.0.1 listener while suspended:
	// ensureListener(false) must detect the dead socket and rebind a fresh port with the same token!
	bridge.mu.Lock()
	_ = bridge.ln.Close()
	bridge.mu.Unlock()
	newAddr, newToken, err := bridge.ensureListener(false)
	if err != nil {
		t.Fatalf("expected seamless rebind after listener reclamation, got %v", err)
	}
	if newAddr == addr {
		t.Fatalf("expected fresh loopback port after rebind, got same %q", newAddr)
	}
	if newToken != token {
		t.Fatalf("expected bridge token preserved across rebind")
	}
	reboundReq, _ := http.NewRequest("GET", "http://"+newAddr+"/echo?id=rebound", nil)
	reboundReq.Header.Set(momoLocalProxyAuthHeader, newToken)
	reboundReq.Header.Set(momoTailnetPeerHeader, peerAddr)
	reboundReq.Header.Set(momoLaneHeader, "interactive")
	reboundResp, err := client.Do(reboundReq)
	if err != nil {
		t.Fatalf("request on rebound bridge failed: %v", err)
	}
	reboundResp.Body.Close()
	if reboundResp.StatusCode != 200 {
		t.Fatalf("expected 200 after rebind, got %d", reboundResp.StatusCode)
	}
}

func TestMoMoClientBridgeFallsBackToHTTP11AndClosesOnDialFailure(t *testing.T) {
	// Legacy HTTP/1.1-only Mac server (no h2c support).
	legacy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"proto":%q}`, r.Proto)
	}))
	defer legacy.Close()
	peerAddr := strings.TrimPrefix(legacy.URL, "http://")

	dialer := &net.Dialer{Timeout: 5 * time.Second}
	bridge, err := newMoMoClientBridge(dialer.DialContext, func(raw string) (string, error) {
		return raw, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.close()
	addr, token, err := bridge.ensureListener(false)
	if err != nil {
		t.Fatal(err)
	}
	client := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{Proxy: nil}}

	req, _ := http.NewRequest("GET", "http://"+addr+"/v1/capabilities", nil)
	req.Header.Set(momoLocalProxyAuthHeader, token)
	req.Header.Set(momoTailnetPeerHeader, peerAddr)
	req.Header.Set(momoLaneHeader, "interactive")
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("expected automatic fallback to HTTP/1.1, got %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 || !strings.Contains(string(body), "HTTP/1.1") {
		t.Fatalf("expected HTTP/1.1 fallback 200, got %d %s", resp.StatusCode, string(body))
	}

	// Negotiating with an older Mac on chat also prepares a new upload lane for its first POST.
	upload, _ := http.NewRequest("POST", "http://"+addr+"/context/v1/audio/chunks", strings.NewReader("recording"))
	upload.Header = req.Header.Clone()
	upload.Header.Set(momoLaneHeader, "bulk")
	uploadResp, err := client.Do(upload)
	if err != nil {
		t.Fatal(err)
	}
	uploadResp.Body.Close()
	if uploadResp.StatusCode != http.StatusOK {
		t.Fatalf("legacy upload returned %d", uploadResp.StatusCode)
	}

	// Verify closed/unreachable backend triggers clean socket close (transport error, NOT fake 502).
	legacy.Close()
	deadReq, _ := http.NewRequest("GET", "http://"+addr+"/v1/capabilities", nil)
	deadReq.Header.Set(momoLocalProxyAuthHeader, token)
	deadReq.Header.Set(momoTailnetPeerHeader, peerAddr)
	deadReq.Header.Set(momoLaneHeader, "interactive")
	if deadResp, err := client.Do(deadReq); err == nil {
		deadResp.Body.Close()
		t.Fatalf("expected transport error when backend is unreachable, got HTTP %d", deadResp.StatusCode)
	}
}

func TestMoMoProxySupportsH2CMultiplexing(t *testing.T) {
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"path":%q}`, r.URL.Path)
	}))
	defer backend.Close()
	_, port, _ := net.SplitHostPort(backend.Listener.Addr().String())
	var portNum int
	fmt.Sscanf(port, "%d", &portNum)

	served := newMoMoServedProxy(portNum)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	tracked := newMoMoTrackingListener(ln)
	served.listener = tracked
	go func() { _ = served.server.Serve(tracked) }()
	defer served.Close()

	h2Client := &http.Client{
		Timeout: 5 * time.Second,
		Transport: &http2.Transport{
			AllowHTTP: true,
			DialTLSContext: func(ctx context.Context, network, addr string, _ *tls.Config) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, network, addr)
			},
		},
	}
	resp, err := h2Client.Get("http://" + ln.Addr().String() + "/v1/capabilities")
	if err != nil {
		t.Fatalf("h2c request to momoProxy failed: %v", err)
	}
	defer resp.Body.Close()
	if resp.ProtoMajor != 2 || resp.StatusCode != 200 {
		t.Fatalf("expected HTTP/2 200 from momoProxy, got %s %d", resp.Proto, resp.StatusCode)
	}
	// Closing served must immediately tear down hijacked h2c connections so stopped Mac access rejects further requests.
	served.Close()
	afterClose, err := h2Client.Get("http://" + ln.Addr().String() + "/v1/capabilities")
	if err == nil {
		afterClose.Body.Close()
		t.Fatalf("expected error after served.Close() tore down hijacked h2c conn, got HTTP %d", afterClose.StatusCode)
	}
}

func TestIndependentTrafficProgressWithHeldChatAndSticker(t *testing.T) {
	// Hold chat before its receipt, a sticker partway through download, and the event stream open.
	hold := make(chan struct{})
	arrived := make(chan string, 4)
	payload := strings.Repeat("a", 128<<10)
	mux := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Test-Connection", r.RemoteAddr)
		switch r.URL.Path {
		case "/chat", "/stickers", "/events", "/backlog":
			if r.URL.Path == "/stickers" || r.URL.Path == "/events" {
				fmt.Fprint(w, "start")
				w.(http.Flusher).Flush()
			}
			arrived <- r.URL.Path
			select {
			case <-hold:
			case <-r.Context().Done():
				return
			}
		case "/upload":
			body, err := io.ReadAll(r.Body)
			if err != nil || string(body) != payload {
				t.Errorf("incomplete upload: size=%d err=%v", len(body), err)
			}
		}
		fmt.Fprint(w, "done")
	})
	backend := httptest.NewServer(h2c.NewHandler(mux, &http2.Server{}))
	defer backend.Close()
	peer := backend.Listener.Addr().String()
	bridge, err := newMoMoClientBridge((&net.Dialer{}).DialContext, func(string) (string, error) { return peer, nil })
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.close()
	addr, token, err := bridge.ensureListener(false)
	if err != nil {
		t.Fatal(err)
	}
	client := &http.Client{Timeout: 5 * time.Second}
	type result struct {
		path, connection string
		err              error
	}
	send := func(lane, path, method string, body io.Reader) <-chan result {
		ch := make(chan result, 1)
		go func() {
			req, _ := http.NewRequest(method, "http://"+addr+path, body)
			req.Header.Set(momoLocalProxyAuthHeader, token)
			req.Header.Set(momoTailnetPeerHeader, peer)
			req.Header.Set(momoLaneHeader, lane)
			resp, err := client.Do(req)
			var conn string
			if err == nil {
				conn = resp.Header.Get("X-Test-Connection")
				data, readErr := io.ReadAll(resp.Body)
				resp.Body.Close()
				err = readErr
				if err == nil && (resp.StatusCode != 200 || !strings.HasSuffix(string(data), "done")) {
					err = fmt.Errorf("incomplete response: %d", resp.StatusCode)
				}
			}
			ch <- result{path, conn, err}
		}()
		return ch
	}
	var release sync.Once
	unblock := func() { release.Do(func() { close(hold) }) }
	defer unblock()
	held := []<-chan result{
		send("interactive", "/chat", "POST", strings.NewReader("hello")),
		send("events", "/events", "GET", nil),
		send("stickers", "/stickers", "GET", nil),
		send("bulk", "/backlog", "POST", strings.NewReader(payload)),
	}
	for range held {
		select {
		case <-arrived:
		case <-time.After(3 * time.Second):
			t.Fatal("held requests did not reach the backend")
		}
	}
	uploads := send("bulk", "/upload", "POST", strings.NewReader(payload))
	clips := send("playback", "/clip", "GET", nil)
	chat := send("interactive", "/next-message", "POST", strings.NewReader("next"))
	byPath := map[string]string{}
	check := func(ch <-chan result) {
		t.Helper()
		select {
		case r := <-ch:
			if r.err != nil || r.connection == "" {
				t.Fatalf("%s failed: %v", r.path, r.err)
			}
			byPath[r.path] = r.connection
		case <-time.After(2 * time.Second):
			t.Fatal("unrelated request waited on a held lane")
		}
	}
	check(uploads)
	check(clips)
	check(chat)
	unblock()
	for _, ch := range held {
		check(ch)
	}
	if byPath["/next-message"] != byPath["/chat"] || byPath["/backlog"] != byPath["/upload"] {
		t.Fatal("same-lane streams did not reuse their HTTP/2 connection")
	}
	seen := map[string]string{}
	for _, path := range []string{"/chat", "/events", "/stickers", "/upload", "/clip"} {
		conn := byPath[path]
		if other, ok := seen[conn]; ok {
			t.Fatalf("%s and %s shared the same upstream TCP connection", path, other)
		}
		seen[conn] = path
	}
}
