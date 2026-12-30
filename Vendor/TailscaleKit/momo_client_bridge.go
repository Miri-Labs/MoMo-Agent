// Copyright (c) MoMo Agent contributors. SPDX-License-Identifier: BSD-3-Clause
package main

/*
#include <errno.h>
*/
import "C"
import (
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/net/http2"
)

const (
	momoTailnetPort        = 8767
	momoDefaultDialTimeout = 10 * time.Second
)

var (
	momoTailnetCgnatPrefix = netip.MustParsePrefix("100.64.0.0/10")
	momoClientBridges      = struct { sync.Mutex; m map[C.int]*momoClientBridge }{m: make(map[C.int]*momoClientBridge)}
	momoWakeStates         = struct { sync.Mutex; m map[C.int]*momoWakeState }{m: make(map[C.int]*momoWakeState)}
)

type momoDialFunc func(ctx context.Context, network, addr string) (net.Conn, error)

type momoTrackedUpstreamConn struct {
	net.Conn
	owner *momoLaneState
	once  sync.Once
}

func (c *momoTrackedUpstreamConn) Close() error {
	var err error
	c.once.Do(func() {
		c.owner.mu.Lock(); delete(c.owner.conns, c); c.owner.mu.Unlock()
		err = c.Conn.Close()
	})
	return err
}

type momoLaneState struct {
	h2     *http2.Transport
	h1     *http.Transport
	mu     sync.Mutex
	closed bool
	conns  map[*momoTrackedUpstreamConn]struct{}
}

func newMoMoLaneState(baseDial momoDialFunc, dialTimeout time.Duration) *momoLaneState {
	st := &momoLaneState{conns: make(map[*momoTrackedUpstreamConn]struct{})}
	trackedDial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		dialCtx := ctx
		var cancel context.CancelFunc
		if dialTimeout > 0 {
			if deadline, ok := ctx.Deadline(); !ok || time.Until(deadline) > dialTimeout {
				dialCtx, cancel = context.WithTimeout(ctx, dialTimeout)
				defer cancel()
			}
		}
		conn, err := baseDial(dialCtx, network, addr)
		if err != nil { return nil, err }
		tracked := &momoTrackedUpstreamConn{Conn: conn, owner: st}
		st.mu.Lock()
		if st.closed { st.mu.Unlock(); _ = conn.Close(); return nil, net.ErrClosed }
		st.conns[tracked] = struct{}{}
		st.mu.Unlock()
		return tracked, nil
	}
	st.h2 = &http2.Transport{
		AllowHTTP: true,
		DialTLSContext: func(ctx context.Context, _, addr string, _ *tls.Config) (net.Conn, error) { return trackedDial(ctx, "tcp", addr) },
		ReadIdleTimeout: 25 * time.Second, PingTimeout: 15 * time.Second, MaxReadFrameSize: 16 << 10,
		DisableCompression: true, StrictMaxConcurrentStreams: false,
	}
	st.h1 = &http.Transport{
		Proxy: nil, DialContext: trackedDial, MaxIdleConns: 32, MaxIdleConnsPerHost: 16,
		IdleConnTimeout: 120 * time.Second, DisableCompression: true, ForceAttemptHTTP2: false,
	}
	return st
}

func (s *momoLaneState) closeIdle() { s.h2.CloseIdleConnections(); s.h1.CloseIdleConnections() }

func (s *momoLaneState) closeAll() {
	s.mu.Lock()
	s.closed = true
	active := make([]*momoTrackedUpstreamConn, 0, len(s.conns))
	for c := range s.conns { active = append(active, c) }
	s.conns = make(map[*momoTrackedUpstreamConn]struct{})
	s.mu.Unlock()
	for _, c := range active { _ = c.Close() }
	s.closeIdle()
}

type momoLaneTransport struct {
	dial          momoDialFunc
	fallbackPeers *sync.Map
	dialTimeout   time.Duration
	mu            sync.RWMutex
	state         *momoLaneState
}

func newMoMoLaneTransport(dial momoDialFunc, legacyPeers *sync.Map, dialTimeout time.Duration) *momoLaneTransport {
	return &momoLaneTransport{dial: dial, fallbackPeers: legacyPeers, dialTimeout: dialTimeout, state: newMoMoLaneState(dial, dialTimeout)}
}

func (t *momoLaneTransport) currentState() *momoLaneState { t.mu.RLock(); defer t.mu.RUnlock(); return t.state }

func isH2CProtocolRejection(err error) bool {
	if err == nil { return false }
	m := strings.ToLower(err.Error())
	return strings.Contains(m, "http/1.1 header") || strings.Contains(m, "malformed http response")
}

func (t *momoLaneTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	st := t.currentState()
	if st == nil { return nil, net.ErrClosed }
	peer := req.URL.Host
	if until, ok := t.fallbackPeers.Load(peer); ok && time.Now().Before(until.(time.Time)) { return st.h1.RoundTrip(req) }
	resp, err := st.h2.RoundTrip(req)
	if err == nil || req.Context().Err() != nil { return resp, err }
	rejected := isH2CProtocolRejection(err)
	if rejected { t.fallbackPeers.Store(peer, time.Now().Add(10*time.Minute)) }
	closed := err.Error() == "http2: client conn could not be established" || errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.EPIPE) || errors.Is(err, syscall.ECONNRESET)
	safeRead := (req.Method == http.MethodGet || req.Method == http.MethodHead) && (req.Body == nil || req.Body == http.NoBody)
	if safeRead && closed && !rejected {
		if r2, e2 := st.h2.RoundTrip(req); e2 == nil || req.Context().Err() != nil { return r2, e2 } else if isH2CProtocolRejection(e2) {
			rejected = true; t.fallbackPeers.Store(peer, time.Now().Add(10*time.Minute))
		}
	}
	if safeRead && (rejected || closed) {
		r1, e1 := st.h1.RoundTrip(req)
		if e1 == nil && rejected { t.fallbackPeers.Store(peer, time.Now().Add(10*time.Minute)) }
		return r1, e1
	}
	return nil, err
}

func (t *momoLaneTransport) CloseIdleConnections() { if st := t.currentState(); st != nil { st.closeIdle() } }

func (t *momoLaneTransport) reset() {
	t.mu.Lock(); old := t.state
	if old == nil { t.mu.Unlock(); return }
	t.state = newMoMoLaneState(t.dial, t.dialTimeout)
	t.mu.Unlock()
	go old.closeAll()
}

func (t *momoLaneTransport) close() {
	t.mu.Lock(); old := t.state; t.state = nil; t.mu.Unlock()
	if old != nil { old.closeAll() }
}

type momoClientBridge struct {
	mu           sync.Mutex
	dial         momoDialFunc
	legacyPeers  *sync.Map
	validatePeer func(string) (string, error)
	lanes        map[string]*momoLaneTransport
	baseCtx      context.Context
	cancel       context.CancelFunc
	closed       bool
}

func defaultValidateTailnetPeer(raw string) (string, error) {
	ap, err := netip.ParseAddrPort(strings.TrimSpace(raw))
	if err != nil || !ap.IsValid() || !ap.Addr().Is4() || !momoTailnetCgnatPrefix.Contains(ap.Addr()) || ap.Port() != momoTailnetPort {
		return "", errors.New("invalid tailnet peer")
	}
	return ap.String(), nil
}

func newMoMoClientBridge(dial momoDialFunc, validatePeer func(string) (string, error)) (*momoClientBridge, error) {
	if validatePeer == nil { validatePeer = defaultValidateTailnetPeer }
	ctx, cancel := context.WithCancel(context.Background())
	legacy, lanes := new(sync.Map), make(map[string]*momoLaneTransport)
	for _, name := range []string{"interactive", "attachments", "events", "playback", "stickers", "bulk", "context", "desktop-control", "desktop-media"} {
		lanes[name] = newMoMoLaneTransport(dial, legacy, momoDefaultDialTimeout)
	}
	return &momoClientBridge{dial: dial, legacyPeers: legacy, validatePeer: validatePeer, lanes: lanes, baseCtx: ctx, cancel: cancel}, nil
}

func (b *momoClientBridge) closeIdleUpstream() { for _, l := range b.lanes { l.CloseIdleConnections() } }
func (b *momoClientBridge) resetUpstream()     { for _, l := range b.lanes { l.reset() } }
func (b *momoClientBridge) close() {
	b.mu.Lock(); if b.closed { b.mu.Unlock(); return }; b.closed = true; b.mu.Unlock()
	b.cancel()
	for _, l := range b.lanes { l.close() }
}

func getOrCreateClientBridge(sd C.int, s *server) (*momoClientBridge, error) {
	momoClientBridges.Lock(); defer momoClientBridges.Unlock()
	if getServer(sd) == nil { return nil, net.ErrClosed }
	if b := momoClientBridges.m[sd]; b != nil { return b, nil }
	b, err := newMoMoClientBridge(s.s.Dial, nil)
	if err == nil { momoClientBridges.m[sd] = b }
	return b, err
}

type momoWakeState struct {
	mu             sync.Mutex
	ctx            context.Context
	cancel         context.CancelFunc
	asyncRunning   bool
	pendingActions []string
	pendingFn      func(ctx context.Context, action string) error
}

func getOrCreateWakeState(sd C.int) *momoWakeState {
	momoWakeStates.Lock(); defer momoWakeStates.Unlock()
	if st := momoWakeStates.m[sd]; st != nil { return st }
	ctx, cancel := context.WithCancel(context.Background())
	st := &momoWakeState{ctx: ctx, cancel: cancel}
	momoWakeStates.m[sd] = st
	return st
}

func closeMoMoClientBridge(sd C.int) {
	momoWakeStates.Lock(); ws := momoWakeStates.m[sd]; delete(momoWakeStates.m, sd); momoWakeStates.Unlock()
	if ws != nil { ws.cancel() }
	momoClientBridges.Lock(); b := momoClientBridges.m[sd]; delete(momoClientBridges.m, sd); momoClientBridges.Unlock()
	if b != nil { b.close() }
}

func (ws *momoWakeState) launchAsync(actions []string, fn func(ctx context.Context, action string) error, queueIfRunning bool) {
	ws.mu.Lock()
	if ws.ctx.Err() != nil { ws.mu.Unlock(); return }
	if ws.asyncRunning {
		if queueIfRunning { ws.pendingActions = append([]string(nil), actions...); ws.pendingFn = fn }
		ws.mu.Unlock(); return
	}
	ws.asyncRunning = true; baseCtx := ws.ctx; ws.mu.Unlock()
	go func() {
		cur, curFn := actions, fn
		for {
			for _, a := range cur {
				if baseCtx.Err() != nil { break }
				ctx, cancel := context.WithTimeout(baseCtx, 3*time.Second); _ = curFn(ctx, a); cancel()
			}
			ws.mu.Lock()
			if baseCtx.Err() != nil || len(ws.pendingActions) == 0 {
				ws.pendingActions, ws.pendingFn, ws.asyncRunning = nil, nil, false
				ws.mu.Unlock(); return
			}
			cur, curFn, ws.pendingActions, ws.pendingFn = ws.pendingActions, ws.pendingFn, nil, nil
			ws.mu.Unlock()
		}
	}()
}

func runMoMoWakeActions(baseCtx context.Context, runAction func(ctx context.Context, action string) error, breakDERP bool, bridge *momoClientBridge, ws *momoWakeState) error {
	if baseCtx == nil { baseCtx = ws.ctx }
	if !breakDERP {
		if bridge != nil { bridge.closeIdleUpstream() }
		ws.launchAsync([]string{"rebind", "restun"}, runAction, false)
		return nil
	}
	var firstErr error
	for _, a := range []string{"rebind", "break-derp-conns"} {
		ctx, cancel := context.WithTimeout(baseCtx, 1500*time.Millisecond)
		if err := runAction(ctx, a); err != nil && firstErr == nil { firstErr = err }
		cancel()
	}
	if bridge != nil { bridge.resetUpstream() }
	ws.launchAsync([]string{"restun"}, runAction, true)
	return firstErr
}

//export TsnetMoMoWake
func TsnetMoMoWake(sd C.int, breakDERP C.int) C.int {
	s := getServer(sd)
	if s == nil { return C.EBADF }
	momoClientBridges.Lock(); bridge := momoClientBridges.m[sd]; momoClientBridges.Unlock()
	ws := getOrCreateWakeState(sd)
	clearAutoDirectCache()
	lc, err := s.s.LocalClient()
	if err != nil { return s.recErr(err) }
	return s.recErr(runMoMoWakeActions(ws.ctx, lc.DebugAction, breakDERP != 0, bridge, ws))
}

//export TsnetMoMoLoginInteractive
func TsnetMoMoLoginInteractive(sd C.int) C.int {
	s := getServer(sd)
	if s == nil { return C.EBADF }
	lc, err := s.s.LocalClient()
	if err != nil { return s.recErr(err) }
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second); defer cancel()
	return s.recErr(lc.StartLoginInteractive(ctx))
}
