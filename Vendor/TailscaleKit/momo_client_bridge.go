// Copyright (c) MoMo Agent contributors. SPDX-License-Identifier: BSD-3-Clause
package main

/*
#include <errno.h>
#include <stdlib.h>
*/
import "C"
import (
	"context"
	crand "crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"golang.org/x/net/http2"
	"tailscale.com/tailcfg"
)

const (
	momoLocalProxyAuthHeader = "X-MoMo-Local-Proxy-Auth"
	momoTailnetPeerHeader    = "X-MoMo-Tailnet-Peer"
	momoLaneHeader           = "X-MoMo-Lane"
	momoTailnetPort          = 8767
)

var (
	momoTailnetCgnatPrefix = netip.MustParsePrefix("100.64.0.0/10")
	momoClientBridges      = struct {
		sync.Mutex
		m map[C.int]*momoClientBridge
	}{m: make(map[C.int]*momoClientBridge)}
)

type momoDialFunc func(ctx context.Context, network, addr string) (net.Conn, error)

// momoLaneTransport multiplexes all requests in one lane (interactive or bulk) over a
// persistent HTTP/2 (h2c) TCP connection dialed directly through tsnet.Server.Dial, with
// automatic sticky fallback to persistent HTTP/1.1 keep-alive for older HTTP/1.1-only Macs.
type momoLaneTransport struct {
	h2            *http2.Transport
	h1            *http.Transport
	fallbackPeers sync.Map // peer host:port -> struct{}
}

func newMoMoLaneTransport(dial momoDialFunc) *momoLaneTransport {
	return &momoLaneTransport{
		h2: &http2.Transport{
			AllowHTTP: true,
			DialTLSContext: func(ctx context.Context, _ string, addr string, _ *tls.Config) (net.Conn, error) {
				return dial(ctx, "tcp", addr)
			},
			ReadIdleTimeout:            30 * time.Second,
			PingTimeout:                15 * time.Second,
			MaxReadFrameSize:           16 << 10, // Keep 16 KiB frames so large responses never block PING/interactive streams over slow DERP
			DisableCompression:         true,
			StrictMaxConcurrentStreams: false,
		},
		h1: &http.Transport{
			Proxy:               nil,
			DialContext:         dial,
			MaxIdleConns:        32,
			MaxIdleConnsPerHost: 16,
			IdleConnTimeout:     120 * time.Second,
			DisableCompression:  true,
			ForceAttemptHTTP2:   false,
		},
	}
}

func isH2CProtocolRejection(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "http2: frame") ||
		strings.Contains(msg, "malformed http response") ||
		strings.Contains(msg, "protocol error") ||
		strings.Contains(msg, "received goaway") ||
		strings.Contains(msg, "server sent goaway")
}

func (t *momoLaneTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	peer := req.URL.Host
	if _, useH1 := t.fallbackPeers.Load(peer); useH1 {
		return t.h1.RoundTrip(req)
	}
	resp, err := t.h2.RoundTrip(req)
	if err == nil {
		return resp, nil
	}
	if isH2CProtocolRejection(err) {
		t.fallbackPeers.Store(peer, struct{}{})
		// Safe to retry on HTTP/1.1 immediately when the request has no body or is replayable.
		if req.Body == nil || req.Body == http.NoBody || req.ContentLength == 0 {
			return t.h1.RoundTrip(req)
		}
		if req.GetBody != nil {
			if clonedBody, bodyErr := req.GetBody(); bodyErr == nil {
				retryReq := req.Clone(req.Context())
				retryReq.Body = clonedBody
				return t.h1.RoundTrip(retryReq)
			}
		}
	}
	return nil, err
}

func (t *momoLaneTransport) CloseIdleConnections() {
	t.h2.CloseIdleConnections()
	t.h1.CloseIdleConnections()
}

// momoClientBridge exposes a rebindable 127.0.0.1 HTTP forwarder that feeds directly into
// tsnet.Server.Dial via dual-lane (interactive / bulk) multiplexed h2c transports.
//
// When iOS suspends the process and reclaims the loopback listening socket, ensureListener
// rebinds 127.0.0.1:0 in <1ms without tearing down or cold-restarting the tsnet.Server.
type momoClientBridge struct {
	mu                sync.Mutex
	token             string
	validatePeer      func(string) (string, error)
	interactive       *momoLaneTransport
	bulk              *momoLaneTransport
	activeInteractive atomic.Int32
	baseCtx           context.Context
	cancel            context.CancelFunc
	ln                net.Listener
	srv               *http.Server
	addr              string
	closed            bool
}

func defaultValidateTailnetPeer(raw string) (string, error) {
	ap, err := netip.ParseAddrPort(strings.TrimSpace(raw))
	if err != nil || !ap.IsValid() || !ap.Addr().Is4() || !momoTailnetCgnatPrefix.Contains(ap.Addr()) || ap.Port() != momoTailnetPort {
		return "", errors.New("invalid tailnet peer")
	}
	return ap.String(), nil
}

func newMoMoClientBridge(dial momoDialFunc, validatePeer func(string) (string, error)) (*momoClientBridge, error) {
	var raw [16]byte
	if _, err := crand.Read(raw[:]); err != nil {
		return nil, err
	}
	if validatePeer == nil {
		validatePeer = defaultValidateTailnetPeer
	}
	ctx, cancel := context.WithCancel(context.Background())
	return &momoClientBridge{
		token:        hex.EncodeToString(raw[:]),
		validatePeer: validatePeer,
		interactive:  newMoMoLaneTransport(dial),
		bulk:         newMoMoLaneTransport(dial),
		baseCtx:      ctx,
		cancel:       cancel,
	}, nil
}

func (b *momoClientBridge) newReverseProxy(lane *momoLaneTransport) *httputil.ReverseProxy {
	rp := &httputil.ReverseProxy{
		Transport:     lane,
		FlushInterval: -1,
		Director: func(req *http.Request) {
			peer := req.Header.Get(momoTailnetPeerHeader)
			req.Header.Del(momoLocalProxyAuthHeader)
			req.Header.Del(momoTailnetPeerHeader)
			req.Header.Del(momoLaneHeader)
			req.URL.Scheme = "http"
			req.URL.Host = peer
			req.Host = peer
		},
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			// On pre-header transport failures (peer offline / reset / timeout), close the
			// local connection cleanly instead of synthesizing a 502 HTML page so URLSession
			// observes a real URLError and transport retry/recovery policies behave accurately.
			if hj, ok := w.(http.Hijacker); ok {
				if conn, _, hijackErr := hj.Hijack(); hijackErr == nil {
					_ = conn.Close()
					return
				}
			}
			w.WriteHeader(http.StatusBadGateway)
		},
	}
	return rp
}

func isLongLivedInteractiveStream(r *http.Request) bool {
	if strings.Contains(strings.ToLower(r.Header.Get("Accept")), "text/event-stream") {
		return true
	}
	p := r.URL.Path
	return strings.HasSuffix(p, "/subscribe") || strings.HasSuffix(p, "/events") || p == "/desktop/v1/frames"
}

// pacedBulkReader yields bulk upload bandwidth while bounded interactive RPCs
// (capabilities, transcript sync, chat fetches, memories) are active so a 200 KB
// audio upload never creates 10-15s of WireGuard/DERP bufferbloat ahead of user UI.
type pacedBulkReader struct {
	ctx               context.Context
	rc                io.ReadCloser
	activeInteractive *atomic.Int32
	initialYielded    bool
}

func (p *pacedBulkReader) Read(buf []byte) (int, error) {
	if p.activeInteractive.Load() > 0 {
		if !p.initialYielded {
			p.initialYielded = true
			// Yield briefly once per bulk upload so short interactive RPCs clear the DERP
			// queue first, without ever starving a 200 KiB chunk into an HTTP timeout.
			deadline := time.Now().Add(400 * time.Millisecond)
			for p.activeInteractive.Load() > 0 && time.Now().Before(deadline) {
				timer := time.NewTimer(25 * time.Millisecond)
				select {
				case <-p.ctx.Done():
					timer.Stop()
					return 0, p.ctx.Err()
				case <-timer.C:
				}
			}
		} else {
			// Gentle pacing while a longer interactive RPC runs (~230 KiB/s = 8 KiB / 35ms),
			// keeping a 200 KiB audio upload under ~1.3s while leaving DERP headroom.
			timer := time.NewTimer(35 * time.Millisecond)
			select {
			case <-p.ctx.Done():
				timer.Stop()
				return 0, p.ctx.Err()
			case <-timer.C:
			}
		}
		if p.activeInteractive.Load() > 0 && len(buf) > 8*1024 {
			buf = buf[:8*1024]
		}
	}
	return p.rc.Read(buf)
}

func (p *pacedBulkReader) Close() error {
	return p.rc.Close()
}

func (b *momoClientBridge) handler() http.Handler {
	interactiveProxy := b.newReverseProxy(b.interactive)
	bulkProxy := b.newReverseProxy(b.bulk)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth := r.Header.Get(momoLocalProxyAuthHeader)
		if subtle.ConstantTimeCompare([]byte(auth), []byte(b.token)) != 1 {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		peer, err := b.validatePeer(r.Header.Get(momoTailnetPeerHeader))
		if err != nil {
			http.Error(w, "invalid peer", http.StatusBadRequest)
			return
		}
		r.Header.Set(momoTailnetPeerHeader, peer)
		if strings.EqualFold(r.Header.Get(momoLaneHeader), "interactive") {
			if !isLongLivedInteractiveStream(r) {
				b.activeInteractive.Add(1)
				defer b.activeInteractive.Add(-1)
			}
			interactiveProxy.ServeHTTP(w, r)
		} else {
			if r.Body != nil && r.Body != http.NoBody && (r.ContentLength > 8*1024 || r.ContentLength < 0) {
				r.Body = &pacedBulkReader{
					ctx:               r.Context(),
					rc:                r.Body,
					activeInteractive: &b.activeInteractive,
				}
			}
			bulkProxy.ServeHTTP(w, r)
		}
	})
}

func (b *momoClientBridge) listenerAliveLocked() bool {
	if b.ln == nil || b.addr == "" {
		return false
	}
	conn, err := net.DialTimeout("tcp", b.addr, 150*time.Millisecond)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

func (b *momoClientBridge) ensureListener(forceRebind bool) (string, string, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return "", "", errors.New("client bridge closed")
	}
	if !forceRebind && b.listenerAliveLocked() {
		return b.addr, b.token, nil
	}
	oldSrv := b.srv
	oldLn := b.ln
	b.srv = nil
	b.ln = nil
	b.addr = ""
	if oldSrv != nil {
		_ = oldSrv.Close()
	} else if oldLn != nil {
		_ = oldLn.Close()
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", "", err
	}
	srv := &http.Server{
		Handler:           b.handler(),
		BaseContext:       func(net.Listener) context.Context { return b.baseCtx },
		ReadHeaderTimeout: 15 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    32768,
	}
	b.ln = ln
	b.srv = srv
	b.addr = ln.Addr().String()
	go func(s *http.Server, l net.Listener) {
		_ = s.Serve(l)
	}(srv, ln)
	return b.addr, b.token, nil
}

func (b *momoClientBridge) closeIdleUpstream() {
	b.interactive.CloseIdleConnections()
	b.bulk.CloseIdleConnections()
}

func (b *momoClientBridge) close() {
	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		return
	}
	b.closed = true
	srv := b.srv
	ln := b.ln
	b.srv = nil
	b.ln = nil
	b.addr = ""
	b.mu.Unlock()
	b.cancel()
	if srv != nil {
		_ = srv.Close()
	} else if ln != nil {
		_ = ln.Close()
	}
	b.closeIdleUpstream()
}

func getOrCreateClientBridge(sd C.int, s *server) (*momoClientBridge, error) {
	momoClientBridges.Lock()
	defer momoClientBridges.Unlock()
	if existing := momoClientBridges.m[sd]; existing != nil {
		return existing, nil
	}
	bridge, err := newMoMoClientBridge(s.s.Dial, nil)
	if err != nil {
		return nil, err
	}
	momoClientBridges.m[sd] = bridge
	return bridge, nil
}

func closeMoMoClientBridge(sd C.int) {
	momoClientBridges.Lock()
	bridge := momoClientBridges.m[sd]
	delete(momoClientBridges.m, sd)
	momoClientBridges.Unlock()
	if bridge != nil {
		bridge.close()
	}
}

//export TsnetMoMoEnsureClientProxy
func TsnetMoMoEnsureClientProxy(sd C.int, forceRebind C.int, addrOut *C.char, addrLen C.size_t, tokenOut *C.char) C.int {
	if addrOut == nil || addrLen == 0 || tokenOut == nil {
		return -1
	}
	*addrOut = '\x00'
	*tokenOut = '\x00'
	s := getServer(sd)
	if s == nil {
		return C.EBADF
	}
	bridge, err := getOrCreateClientBridge(sd, s)
	if err != nil {
		return s.recErr(err)
	}
	addr, token, err := bridge.ensureListener(forceRebind != 0)
	if err != nil {
		return s.recErr(err)
	}
	if len(token) != 32 {
		return s.recErr(fmt.Errorf("libtailscale: unexpected bridge token length %d", len(token)))
	}
	out := unsafe.Slice((*byte)(unsafe.Pointer(addrOut)), addrLen)
	n := copy(out, addr)
	if n >= len(out) {
		out[len(out)-1] = '\x00'
		return C.ERANGE
	}
	out[n] = '\x00'
	tok := unsafe.Slice((*byte)(unsafe.Pointer(tokenOut)), 33)
	copy(tok, token)
	tok[32] = '\x00'
	return 0
}

//export TsnetMoMoWake
func TsnetMoMoWake(sd C.int, breakDERP C.int) C.int {
	s := getServer(sd)
	if s == nil {
		return C.EBADF
	}
	momoClientBridges.Lock()
	bridge := momoClientBridges.m[sd]
	momoClientBridges.Unlock()
	if bridge != nil {
		bridge.closeIdleUpstream()
	}
	lc, err := s.s.LocalClient()
	if err != nil {
		return s.recErr(err)
	}
	// Run Tailscale's official mobile foreground resume sequence over in-memory LocalClient:
	// rebind local UDP sockets -> trigger fresh STUN -> optionally recycle stale DERP sockets.
	actions := []string{"rebind", "restun"}
	if breakDERP != 0 {
		actions = append(actions, "break-derp-conns")
	}
	var firstErr error
	for _, action := range actions {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		err := lc.DebugAction(ctx, action)
		cancel()
		if err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return s.recErr(firstErr)
}

//export TsnetMoMoPing
func TsnetMoMoPing(sd C.int, peerIP *C.char, kind *C.char, timeoutMs C.int, jsonOut **C.char) C.int {
	if peerIP == nil || kind == nil || jsonOut == nil {
		return -1
	}
	*jsonOut = nil
	s := getServer(sd)
	if s == nil {
		return C.EBADF
	}
	ip, err := netip.ParseAddr(strings.TrimSpace(C.GoString(peerIP)))
	if err != nil || !ip.Is4() || !momoTailnetCgnatPrefix.Contains(ip) {
		return s.recErr(errors.New("invalid tailnet peer IP"))
	}
	var pingType tailcfg.PingType
	switch strings.ToLower(strings.TrimSpace(C.GoString(kind))) {
	case "disco":
		pingType = tailcfg.PingDisco
	case "tsmp":
		pingType = tailcfg.PingTSMP
	default:
		return s.recErr(errors.New("unsupported ping type"))
	}
	lc, err := s.s.LocalClient()
	if err != nil {
		return s.recErr(err)
	}
	timeout := time.Duration(timeoutMs) * time.Millisecond
	if timeout <= 0 {
		timeout = 3 * time.Second
	}
	if timeout > 15*time.Second {
		timeout = 15 * time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	res, err := lc.Ping(ctx, ip, pingType)
	if err != nil {
		return s.recErr(err)
	}
	payload, err := json.Marshal(res)
	if err != nil {
		return s.recErr(err)
	}
	*jsonOut = C.CString(string(payload))
	return 0
}

//export TsnetMoMoLoginInteractive
func TsnetMoMoLoginInteractive(sd C.int) C.int {
	s := getServer(sd)
	if s == nil {
		return C.EBADF
	}
	lc, err := s.s.LocalClient()
	if err != nil {
		return s.recErr(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return s.recErr(lc.StartLoginInteractive(ctx))
}
