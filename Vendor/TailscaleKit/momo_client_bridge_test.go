// Copyright (c) MoMo Agent contributors. SPDX-License-Identifier: BSD-3-Clause
package main

import (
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

type testBlackholeConn struct {
	net.Conn
	hole    atomic.Bool
	unblock chan struct{}
	once    sync.Once
}

func (c *testBlackholeConn) Read(p []byte) (int, error) {
	if c.hole.Load() {
		<-c.unblock
		return 0, io.EOF
	}
	return c.Conn.Read(p)
}

func (c *testBlackholeConn) Write(p []byte) (int, error) {
	if c.hole.Load() {
		return len(p), nil
	}
	return c.Conn.Write(p)
}

func (c *testBlackholeConn) Close() error {
	c.once.Do(func() { close(c.unblock) })
	return c.Conn.Close()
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

func TestMoMoLaneTransportH2CMultiplexingIsolationFallbackAndReset(t *testing.T) {
	mux := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"proto":%q,"remote":%q}`, r.Proto, r.RemoteAddr)
	})
	backend := httptest.NewServer(h2c.NewHandler(mux, &http2.Server{MaxConcurrentStreams: 128}))
	defer backend.Close()
	peer := backend.Listener.Addr().String()

	var mu sync.Mutex
	var conns []*testBlackholeConn
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		raw, err := (&net.Dialer{Timeout: 2 * time.Second}).DialContext(ctx, network, addr)
		if err != nil {
			return nil, err
		}
		bc := &testBlackholeConn{Conn: raw, unblock: make(chan struct{})}
		mu.Lock()
		conns = append(conns, bc)
		mu.Unlock()
		return bc, nil
	}

	bridge, err := newMoMoClientBridge(dial, func(raw string) (string, error) { return raw, nil })
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.close()

	for name, lane := range bridge.lanes {
		st := lane.currentState()
		if st.h2.ReadIdleTimeout < 25*time.Second || st.h2.PingTimeout < 15*time.Second {
			t.Fatalf("lane %q h2c keepalive too aggressive for DERP: ReadIdleTimeout=%v PingTimeout=%v",
				name, st.h2.ReadIdleTimeout, st.h2.PingTimeout)
		}
	}

	callLane := func(lane string) string {
		t.Helper()
		req, _ := http.NewRequest("GET", "http://"+peer+"/ping", nil)
		resp, err := bridge.lanes[lane].RoundTrip(req)
		if err != nil {
			t.Fatalf("lane %s failed: %v", lane, err)
		}
		defer resp.Body.Close()
		body, _ := io.ReadAll(resp.Body)
		if resp.StatusCode != 200 || !strings.Contains(string(body), "HTTP/2.0") {
			t.Fatalf("expected HTTP/2.0 200 on lane %s, got %d %s", lane, resp.StatusCode, body)
		}
		return string(body)
	}

	inter1 := callLane("interactive")
	inter2 := callLane("interactive")
	att1 := callLane("attachments")
	bulk1 := callLane("bulk")
	if inter1 != inter2 {
		t.Fatalf("expected same-lane h2c reuse: %s vs %s", inter1, inter2)
	}
	if att1 == inter1 || att1 == bulk1 || inter1 == bulk1 {
		t.Fatalf("lanes must isolate upstream TCP conns: interactive=%s attachments=%s bulk=%s", inter1, att1, bulk1)
	}

	// Blackhole interactive conn -> lane.reset() evicts it cleanly without touching attachments/bulk.
	mu.Lock()
	conns[0].hole.Store(true)
	mu.Unlock()
	bridge.lanes["interactive"].reset()
	inter3 := callLane("interactive")
	if inter3 == inter1 {
		t.Fatalf("expected fresh TCP conn after interactive lane.reset()")
	}
	if att2 := callLane("attachments"); att2 != att1 {
		t.Fatalf("interactive reset disrupted attachments lane: %s vs %s", att1, att2)
	}

	// Blackhole everything -> bridge.resetUpstream() tears down all lanes cleanly.
	mu.Lock()
	for _, c := range conns {
		c.hole.Store(true)
	}
	mu.Unlock()
	bridge.resetUpstream()
	_ = callLane("interactive")
	_ = callLane("bulk")

	// Legacy HTTP/1.1-only Mac server automatically falls back and pins HTTP/1.1 for subsequent POSTs.
	legacy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, `{"proto":%q}`, r.Proto)
	}))
	defer legacy.Close()
	legacyPeer := strings.TrimPrefix(legacy.URL, "http://")
	legacyBridge, err := newMoMoClientBridge((&net.Dialer{Timeout: 2 * time.Second}).DialContext, func(raw string) (string, error) { return raw, nil })
	if err != nil {
		t.Fatal(err)
	}
	defer legacyBridge.close()
	req, _ := http.NewRequest("GET", "http://"+legacyPeer+"/v1/capabilities", nil)
	resp, err := legacyBridge.lanes["interactive"].RoundTrip(req)
	if err != nil {
		t.Fatalf("expected HTTP/1.1 fallback, got %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if !strings.Contains(string(body), "HTTP/1.1") {
		t.Fatalf("expected HTTP/1.1 fallback body, got %s", body)
	}
	upload, _ := http.NewRequest("POST", "http://"+legacyPeer+"/context/v1/audio/chunks", strings.NewReader("recording"))
	uploadResp, err := legacyBridge.lanes["bulk"].RoundTrip(upload)
	if err != nil {
		t.Fatalf("expected bulk POST to inherit HTTP/1.1 peer fallback, got %v", err)
	}
	uploadResp.Body.Close()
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
	served.Close()
	afterClose, err := h2Client.Get("http://" + ln.Addr().String() + "/v1/capabilities")
	if err == nil {
		afterClose.Body.Close()
		t.Fatalf("expected error after served.Close() tore down hijacked h2c conn, got HTTP %d", afterClose.StatusCode)
	}
}

func TestRunMoMoWakeActionsNeverBlocksOnRestun(t *testing.T) {
	// 1. Soft wake (breakDERP=false) returns immediately without waiting for rebind/restun,
	//    and repeated soft wakes coalesce cleanly.
	softCh := make(chan string, 4)
	var softInvocations atomic.Int32
	baseCtx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ws := &momoWakeState{ctx: baseCtx, cancel: cancel}
	start := time.Now()
	err := runMoMoWakeActions(baseCtx, func(ctx context.Context, action string) error {
		softInvocations.Add(1)
		select {
		case <-time.After(250 * time.Millisecond):
		case <-ctx.Done():
			return ctx.Err()
		}
		softCh <- action
		return nil
	}, false, nil, ws)
	if err != nil {
		t.Fatalf("soft wake returned unexpected error: %v", err)
	}
	_ = runMoMoWakeActions(baseCtx, func(ctx context.Context, action string) error {
		softInvocations.Add(1)
		return nil
	}, false, nil, ws)
	if elapsed := time.Since(start); elapsed > 120*time.Millisecond {
		t.Fatalf("soft wake blocked for %v; must return immediately", elapsed)
	}
	gotSoft := []string{<-softCh, <-softCh}
	if gotSoft[0] != "rebind" || gotSoft[1] != "restun" {
		t.Fatalf("expected async [rebind restun], got %v", gotSoft)
	}
	if got := softInvocations.Load(); got != 2 {
		t.Fatalf("expected single-flight 2 actions, got %d", got)
	}

	// 2. Hard wake (breakDERP=true) runs rebind -> break-derp-conns synchronously and restun async.
	var mu sync.Mutex
	var syncOrder []string
	restunDone := make(chan struct{}, 1)
	hardCtx, hardCancel := context.WithCancel(context.Background())
	defer hardCancel()
	wsHard := &momoWakeState{ctx: hardCtx, cancel: hardCancel}
	startHard := time.Now()
	err = runMoMoWakeActions(hardCtx, func(ctx context.Context, action string) error {
		if action == "restun" {
			select {
			case <-time.After(300 * time.Millisecond):
			case <-ctx.Done():
				return ctx.Err()
			}
			restunDone <- struct{}{}
			return nil
		}
		mu.Lock()
		syncOrder = append(syncOrder, action)
		mu.Unlock()
		return nil
	}, true, nil, wsHard)
	if err != nil {
		t.Fatalf("hard wake returned unexpected error: %v", err)
	}
	if elapsed := time.Since(startHard); elapsed > 150*time.Millisecond {
		t.Fatalf("hard wake blocked on restun for %v", elapsed)
	}
	mu.Lock()
	orderCopy := append([]string(nil), syncOrder...)
	mu.Unlock()
	if len(orderCopy) != 2 || orderCopy[0] != "rebind" || orderCopy[1] != "break-derp-conns" {
		t.Fatalf("expected sync [rebind break-derp-conns], got %v", orderCopy)
	}
	select {
	case <-restunDone:
	case <-time.After(2 * time.Second):
		t.Fatalf("expected async restun to complete in background")
	}

	// 3. Cancelling wake state stops in-flight async action cleanly on TsnetClose.
	cancelCtx, cancelFn := context.WithCancel(context.Background())
	wsCancel := &momoWakeState{ctx: cancelCtx, cancel: cancelFn}
	canceledCh := make(chan error, 1)
	_ = runMoMoWakeActions(cancelCtx, func(ctx context.Context, action string) error {
		<-ctx.Done()
		canceledCh <- ctx.Err()
		return ctx.Err()
	}, false, nil, wsCancel)
	time.Sleep(20 * time.Millisecond)
	cancelFn()
	select {
	case cerr := <-canceledCh:
		if cerr != context.Canceled {
			t.Fatalf("expected context.Canceled, got %v", cerr)
		}
	case <-time.After(time.Second):
		t.Fatalf("async wake goroutine did not exit when wake context was cancelled")
	}
}
