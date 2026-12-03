// Copyright (c) MoMoAgent contributors. SPDX-License-Identifier: BSD-3-Clause
package main

import "C"
import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strconv"
	"sync"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/h2c"
)

var momoProxies sync.Map // server handle -> *momoServedProxy

// momoTrackingListener tracks every accepted connection — including connections
// hijacked by h2c.NewHandler — so TsnetMoMoStopServe immediately tears down active
// h2c streams when remote access is disabled.
type momoTrackingListener struct {
	net.Listener
	mu     sync.Mutex
	closed bool
	conns  map[*momoTrackedConn]struct{}
}

func newMoMoTrackingListener(ln net.Listener) *momoTrackingListener {
	return &momoTrackingListener{
		Listener: ln,
		conns:    make(map[*momoTrackedConn]struct{}),
	}
}

type momoTrackedConn struct {
	net.Conn
	owner *momoTrackingListener
	once  sync.Once
}

func (c *momoTrackedConn) Close() error {
	var err error
	c.once.Do(func() {
		c.owner.mu.Lock()
		delete(c.owner.conns, c)
		c.owner.mu.Unlock()
		err = c.Conn.Close()
	})
	return err
}

func (l *momoTrackingListener) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	tracked := &momoTrackedConn{Conn: conn, owner: l}
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		_ = conn.Close()
		return nil, net.ErrClosed
	}
	l.conns[tracked] = struct{}{}
	l.mu.Unlock()
	return tracked, nil
}

func (l *momoTrackingListener) CloseAll() {
	l.mu.Lock()
	l.closed = true
	active := make([]*momoTrackedConn, 0, len(l.conns))
	for c := range l.conns {
		active = append(active, c)
	}
	l.conns = make(map[*momoTrackedConn]struct{})
	l.mu.Unlock()
	_ = l.Listener.Close()
	for _, c := range active {
		_ = c.Close()
	}
}

//export TsnetMoMoServe
func TsnetMoMoServe(sd C.int, localPort C.int) C.int {
	s := getServer(sd)
	if s == nil {
		return -1
	}
	if localPort < 1 || localPort > 65535 {
		return s.recErr(errors.New("invalid loopback port"))
	}
	if _, exists := momoProxies.Load(sd); exists {
		return 0
	}
	// HTTP stays inside the encrypted tailnet. No host socket, DNS or certificate setup.
	ln, err := s.s.Listen("tcp", ":8767")
	if err != nil {
		return s.recErr(err)
	}
	trackedLn := newMoMoTrackingListener(ln)
	served := newMoMoServedProxy(int(localPort))
	served.listener = trackedLn
	if _, loaded := momoProxies.LoadOrStore(sd, served); loaded {
		trackedLn.CloseAll()
		return 0
	}
	go func() { _ = served.server.Serve(trackedLn); momoProxies.CompareAndDelete(sd, served) }()
	return 0
}

type momoServedProxy struct {
	server    *http.Server
	transport *http.Transport
	listener  *momoTrackingListener
}

func (p *momoServedProxy) Close() {
	if p.listener != nil {
		p.listener.CloseAll()
	}
	_ = p.server.Close()
	p.transport.CloseIdleConnections()
}

func momoProxy(localPort int) *http.Server {
	return newMoMoServedProxy(localPort).server
}

func newMoMoServedProxy(localPort int) *momoServedProxy {
	target, _ := url.Parse("http://127.0.0.1:" + strconv.Itoa(localPort))
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.FlushInterval = -1
	transport := &http.Transport{
		Proxy:                 nil,
		DisableCompression:    true,
		MaxIdleConns:          64,
		MaxIdleConnsPerHost:   32,
		IdleConnTimeout:       120 * time.Second,
		ResponseHeaderTimeout: 310 * time.Second,
	}
	proxy.Transport = transport
	// Support both HTTP/1.1 (legacy clients) and unencrypted HTTP/2 (h2c) inside the
	// WireGuard-encrypted tailnet so mobile clients can multiplex chat, SSE, and sync
	// streams over a single warm TCP connection without per-request DERP handshakes.
	h2s := &http2.Server{
		MaxConcurrentStreams:         256,
		MaxUploadBufferPerConnection: 256 << 10, // Keep bounded flow-control window so bulk uploads never bloat slow DERP queues
		MaxUploadBufferPerStream:     64 << 10,  // 64 KiB per-stream upload window prevents 200 KB single-burst DERP starvation
		MaxReadFrameSize:             16 << 10,  // Keep 16 KiB frames to avoid readLoop head-of-line blocking on slow DERP
		IdleTimeout:                  120 * time.Second,
		ReadIdleTimeout:              45 * time.Second,
		PingTimeout:                  15 * time.Second,
	}
	srv := &http.Server{
		Handler:           h2c.NewHandler(proxy, h2s),
		ReadHeaderTimeout: 15 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    32768,
	}
	return &momoServedProxy{server: srv, transport: transport}
}

//export TsnetMoMoStopServe
func TsnetMoMoStopServe(sd C.int) C.int {
	if value, exists := momoProxies.LoadAndDelete(sd); exists {
		value.(*momoServedProxy).Close()
	}
	return 0
}

//export TsnetMoMoLogout
func TsnetMoMoLogout(sd C.int) C.int {
	s := getServer(sd)
	if s == nil {
		return -1
	}
	lc, err := s.s.LocalClient()
	if err != nil {
		return s.recErr(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return s.recErr(lc.Logout(ctx))
}
