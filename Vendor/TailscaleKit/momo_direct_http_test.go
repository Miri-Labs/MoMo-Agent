// Copyright (c) MoMo Agent contributors. SPDX-License-Identifier: BSD-3-Clause
package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/h2c"
)

func TestMoMoDirectHTTPStreamSSEUploadTimeoutAndCancel(t *testing.T) {
	releaseSSE := make(chan struct{})
	mux := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/echo":
			body, _ := io.ReadAll(r.Body)
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			fmt.Fprintf(w, `{"method":%q,"proto":%q,"len":%d,"auth":%q}`, r.Method, r.Proto, len(body), r.Header.Get("Authorization"))
		case "/sse":
			w.Header().Set("Content-Type", "text/event-stream")
			fmt.Fprint(w, "data: first\n\n")
			w.(http.Flusher).Flush()
			select {
			case <-releaseSSE:
				fmt.Fprint(w, "data: second\n\n")
				w.(http.Flusher).Flush()
			case <-r.Context().Done():
			}
		case "/hang":
			<-r.Context().Done()
		}
	})
	backend := httptest.NewServer(h2c.NewHandler(mux, &http2.Server{}))
	defer backend.Close()
	peer := backend.Listener.Addr().String()

	var conns []*testBlackholeConn
	var mu sync.Mutex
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

	bridge, err := newMoMoClientBridge(dial, func(s string) (string, error) { return s, nil })
	if err != nil {
		t.Fatal(err)
	}
	defer bridge.close()

	// 1. Direct in-memory POST with 512 KiB payload (no loopback socket, no URLSession!).
	payload := bytes.Repeat([]byte("M"), 512*1024)
	id, meta, code, err := openDirectHTTPStream(1, bridge, momoDirectReq{
		Peer:      peer,
		Method:    "POST",
		Path:      "/echo",
		Headers:   map[string]string{"Authorization": "Bearer secret-ok"},
		Lane:      "bulk",
		TimeoutMs: 5000,
	}, payload)
	if err != nil || code != 0 || meta.Status != 200 || meta.ContentType != "application/json" || meta.Proto != "HTTP/2.0" {
		t.Fatalf("direct POST failed: id=%d meta=%+v code=%d err=%v", id, meta, code, err)
	}
	var out bytes.Buffer
	buf := make([]byte, 4096)
	for {
		n, rcode := readDirectHTTPStream(id, buf)
		if rcode != 0 {
			t.Fatalf("unexpected read code %d", rcode)
		}
		if n == 0 {
			break
		}
		out.Write(buf[:n])
	}
	closeDirectHTTPStream(id)
	if !bytes.Contains(out.Bytes(), []byte(`"len":524288`)) || !bytes.Contains(out.Bytes(), []byte(`"auth":"Bearer secret-ok"`)) {
		t.Fatalf("unexpected echo body: %s", out.String())
	}

	// 2. Streaming SSE survives past header TimeoutMs (header timer disarms once headers arrive!).
	sseID, sseMeta, sseCode, err := openDirectHTTPStream(1, bridge, momoDirectReq{
		Peer:      peer,
		Method:    "GET",
		Path:      "/sse",
		Lane:      "events",
		TimeoutMs: 150,
	}, nil)
	if err != nil || sseCode != 0 || sseMeta.Status != 200 || sseMeta.ContentType != "text/event-stream" {
		t.Fatalf("SSE open failed: meta=%+v code=%d err=%v", sseMeta, sseCode, err)
	}
	n, rcode := readDirectHTTPStream(sseID, buf)
	if rcode != 0 || string(buf[:n]) != "data: first\n\n" {
		t.Fatalf("SSE first chunk failed: n=%d code=%d data=%q", n, rcode, string(buf[:n]))
	}
	time.Sleep(250 * time.Millisecond) // Longer than header TimeoutMs (150ms)!
	close(releaseSSE)
	n2, rcode2 := readDirectHTTPStream(sseID, buf)
	if rcode2 != 0 || string(buf[:n2]) != "data: second\n\n" {
		t.Fatalf("SSE second chunk after header timeout failed: n=%d code=%d data=%q", n2, rcode2, string(buf[:n2]))
	}
	closeDirectHTTPStream(sseID)

	// 3. Header timeout returns momoDirectErrTimeout (-2).
	_, _, hangCode, hangErr := openDirectHTTPStream(1, bridge, momoDirectReq{
		Peer:      peer,
		Method:    "GET",
		Path:      "/hang",
		Lane:      "interactive",
		TimeoutMs: 120,
	}, nil)
	if hangErr == nil || hangCode != momoDirectErrTimeout {
		t.Fatalf("expected timeout code %d, got code=%d err=%v", momoDirectErrTimeout, hangCode, hangErr)
	}

	// 4. Blackhole interactive lane -> probe lane bypasses it AND ResetLane evicts zombie conn immediately!
	idWarm, _, _, err := openDirectHTTPStream(1, bridge, momoDirectReq{Peer: peer, Method: "GET", Path: "/echo", Lane: "interactive", TimeoutMs: 2000}, nil)
	if err != nil {
		t.Fatal(err)
	}
	closeDirectHTTPStream(idWarm)
	mu.Lock()
	for _, c := range conns {
		c.hole.Store(true)
	}
	mu.Unlock()

	probeID, probeMeta, probeCode, probeErr := openDirectHTTPStream(1, bridge, momoDirectReq{
		Peer: peer, Method: "GET", Path: "/echo", Lane: "probe", TimeoutMs: 1500,
	}, nil)
	if probeErr != nil || probeCode != 0 || probeMeta.Status != 200 {
		t.Fatalf("direct probe lane failed to bypass blackholed pool: code=%d err=%v", probeCode, probeErr)
	}
	closeDirectHTTPStream(probeID)

	resetID, resetMeta, resetCode, resetErr := openDirectHTTPStream(1, bridge, momoDirectReq{
		Peer: peer, Method: "GET", Path: "/echo", Lane: "interactive", ResetLane: true, TimeoutMs: 1500,
	}, nil)
	if resetErr != nil || resetCode != 0 || resetMeta.Status != 200 {
		t.Fatalf("direct reset_lane failed to evict blackholed pool: code=%d err=%v", resetCode, resetErr)
	}
	closeDirectHTTPStream(resetID)

	// 5. Closing an in-flight stream immediately unblocks Read.
	sse2Cancel := make(chan struct{})
	var readDone atomic.Bool
	blockSrv := httptest.NewServer(h2c.NewHandler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "hi")
		w.(http.Flusher).Flush()
		<-sse2Cancel
	}), &http2.Server{}))
	defer blockSrv.Close()
	defer close(sse2Cancel)
	b2, _ := newMoMoClientBridge((&net.Dialer{Timeout: 2 * time.Second}).DialContext, func(s string) (string, error) { return s, nil })
	defer b2.close()
	sid, _, _, err := openDirectHTTPStream(2, b2, momoDirectReq{Peer: blockSrv.Listener.Addr().String(), Method: "GET", Path: "/s", Lane: "events", TimeoutMs: 2000}, nil)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = readDirectHTTPStream(sid, buf[:2])
	doneCh := make(chan struct{})
	go func() {
		_, _ = readDirectHTTPStream(sid, buf)
		readDone.Store(true)
		close(doneCh)
	}()
	time.Sleep(40 * time.Millisecond)
	closeDirectHTTPStream(sid)
	select {
	case <-doneCh:
		if !readDone.Load() {
			t.Fatal("expected read to exit")
		}
	case <-time.After(1 * time.Second):
		t.Fatal("closeDirectHTTPStream did not unblock pending Read")
	}

	// 6. Pre-allocated stream ID allows cancelling an in-flight dial/header wait in <100ms
	//    even when TimeoutMs is 30s.
	hangRelease := make(chan struct{})
	hangSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-hangRelease:
		case <-r.Context().Done():
		}
	}))
	defer hangSrv.Close()
	defer close(hangRelease)
	preID := allocDirectHTTPStream(2)
	openDone := make(chan int, 1)
	go func() {
		_, _, code, _ := openDirectHTTPStreamWithID(2, preID, b2, momoDirectReq{
			Peer: hangSrv.Listener.Addr().String(), Method: "GET", Path: "/hang", Lane: "probe", TimeoutMs: 30000,
		}, nil)
		openDone <- int(code)
	}()
	time.Sleep(50 * time.Millisecond)
	tCancel := time.Now()
	closeDirectHTTPStream(preID)
	select {
	case code := <-openDone:
		if code != int(momoDirectErrCanceled) {
			t.Fatalf("expected momoDirectErrCanceled (-3) on mid-dial cancel, got %d", code)
		}
		if elapsed := time.Since(tCancel); elapsed > 500*time.Millisecond {
			t.Fatalf("mid-dial cancel took too long: %v", elapsed)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("closeDirectHTTPStream(preID) failed to cancel in-flight openDirectHTTPStreamWithID")
	}
}
