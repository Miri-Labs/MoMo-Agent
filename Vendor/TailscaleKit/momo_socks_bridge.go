// Copyright (c) MoMo Agent contributors
// SPDX-License-Identifier: BSD-3-Clause

package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/proxy"
)

const (
	socksBridgeUser        = "momo"
	maxCachedSocksBridges  = 8
	socksBridgeDialTimeout = 10 * time.Second
)

type socksHTTPBridge struct {
	upstream   string
	listener   net.Listener
	server     *http.Server
	proxyURL   *url.URL
	expectAuth string
	createdAt  time.Time
	exited     atomic.Bool
}

func (b *socksHTTPBridge) close() {
	b.exited.Store(true)
	_ = b.server.Close()
	_ = b.listener.Close()
}

func (b *socksHTTPBridge) listenerAlive() bool {
	if b.exited.Load() {
		return false
	}
	conn, err := net.DialTimeout("tcp4", b.listener.Addr().String(), 80*time.Millisecond)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

var socksBridgePool = struct {
	mu      sync.Mutex
	bridges map[string]*socksHTTPBridge
}{bridges: make(map[string]*socksHTTPBridge)}

func pruneDeadSocksBridges() {
	socksBridgePool.mu.Lock()
	var dead []*socksHTTPBridge
	for k, b := range socksBridgePool.bridges {
		if !b.listenerAlive() {
			delete(socksBridgePool.bridges, k)
			dead = append(dead, b)
		}
	}
	socksBridgePool.mu.Unlock()
	for _, b := range dead {
		go b.close()
	}
}

func socksBridgeURL(socksAddr string) (*url.URL, error) {
	host, port, err := net.SplitHostPort(strings.TrimSpace(socksAddr))
	if err != nil || host == "" || port == "" {
		return nil, fmt.Errorf("invalid SOCKS5 proxy address %q", socksAddr)
	}
	normalized := net.JoinHostPort(host, port)

	socksBridgePool.mu.Lock()
	existing := socksBridgePool.bridges[normalized]
	socksBridgePool.mu.Unlock()
	if existing != nil {
		if existing.listenerAlive() {
			cloned := *existing.proxyURL
			return &cloned, nil
		}
		socksBridgePool.mu.Lock()
		if socksBridgePool.bridges[normalized] == existing {
			delete(socksBridgePool.bridges, normalized)
		}
		socksBridgePool.mu.Unlock()
		go existing.close()
	}

	socksBridgePool.mu.Lock()
	defer socksBridgePool.mu.Unlock()
	if existing, ok := socksBridgePool.bridges[normalized]; ok && !existing.exited.Load() {
		cloned := *existing.proxyURL
		return &cloned, nil
	}
	bridge, err := startSocksHTTPBridge(normalized)
	if err != nil {
		return nil, err
	}
	if len(socksBridgePool.bridges) >= maxCachedSocksBridges {
		var oldestKey string
		var oldest *socksHTTPBridge
		for k, v := range socksBridgePool.bridges {
			if oldest == nil || v.createdAt.Before(oldest.createdAt) {
				oldestKey, oldest = k, v
			}
		}
		if oldest != nil {
			delete(socksBridgePool.bridges, oldestKey)
			go oldest.close()
		}
	}
	socksBridgePool.bridges[normalized] = bridge
	cloned := *bridge.proxyURL
	return &cloned, nil
}

func startSocksHTTPBridge(socksAddr string) (*socksHTTPBridge, error) {
	var rawSecret [32]byte
	if _, err := rand.Read(rawSecret[:]); err != nil {
		return nil, err
	}
	secret := hex.EncodeToString(rawSecret[:])
	expectAuth := "Basic " + base64.StdEncoding.EncodeToString([]byte(socksBridgeUser+":"+secret))

	socksDialer, err := proxy.SOCKS5("tcp", socksAddr, nil, &net.Dialer{Timeout: socksBridgeDialTimeout, KeepAlive: 30 * time.Second})
	if err != nil {
		return nil, err
	}
	dialThroughSocks := func(ctx context.Context, network, addr string) (net.Conn, error) {
		if cd, ok := socksDialer.(proxy.ContextDialer); ok {
			return cd.DialContext(ctx, network, addr)
		}
		type result struct {
			conn net.Conn
			err  error
		}
		ch := make(chan result, 1)
		go func() { c, dialErr := socksDialer.Dial(network, addr); ch <- result{c, dialErr} }()
		select {
		case <-ctx.Done():
			go func() {
				if r := <-ch; r.conn != nil {
					_ = r.conn.Close()
				}
			}()
			return nil, ctx.Err()
		case r := <-ch:
			return r.conn, r.err
		}
	}

	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	httpTransport := &http.Transport{
		DialContext: dialThroughSocks, Proxy: nil, MaxIdleConns: 16, IdleConnTimeout: 60 * time.Second, ResponseHeaderTimeout: 30 * time.Second,
	}
	b := &socksHTTPBridge{
		upstream: socksAddr, listener: ln, expectAuth: expectAuth, createdAt: time.Now(),
		proxyURL: &url.URL{Scheme: "http", User: url.UserPassword(socksBridgeUser, secret), Host: ln.Addr().String()},
	}
	b.server = &http.Server{
		ReadHeaderTimeout: 15 * time.Second,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if subtle.ConstantTimeCompare([]byte(r.Header.Get("Proxy-Authorization")), []byte(b.expectAuth)) != 1 {
				w.Header().Set("Proxy-Authenticate", `Basic realm="momo-socks-bridge"`)
				http.Error(w, "Proxy Authentication Required", http.StatusProxyAuthRequired)
				return
			}
			if r.Method == http.MethodConnect {
				handleSocksConnect(w, r, dialThroughSocks)
				return
			}
			handleSocksHTTP(w, r, httpTransport)
		}),
	}
	go func() {
		defer func() {
			b.exited.Store(true)
			httpTransport.CloseIdleConnections()
			socksBridgePool.mu.Lock()
			if socksBridgePool.bridges[socksAddr] == b {
				delete(socksBridgePool.bridges, socksAddr)
			}
			socksBridgePool.mu.Unlock()
		}()
		_ = b.server.Serve(ln)
	}()
	return b, nil
}

func pipeHijacked(w http.ResponseWriter, preamble string, upstream io.ReadWriteCloser, halfClose bool) bool {
	hijacker, ok := w.(http.Hijacker)
	if !ok {
		return false
	}
	clientConn, clientBuf, err := hijacker.Hijack()
	if err != nil {
		return true
	}
	defer clientConn.Close()
	if _, err := io.WriteString(clientConn, preamble); err != nil {
		return true
	}
	var clientReader io.Reader = clientConn
	if clientBuf != nil && clientBuf.Reader.Buffered() > 0 {
		clientReader = io.MultiReader(io.LimitReader(clientBuf.Reader, int64(clientBuf.Reader.Buffered())), clientConn)
	}
	closeEnd := func(c io.Closer) {
		if halfClose {
			if cw, ok := c.(interface{ CloseWrite() error }); ok {
				_ = cw.CloseWrite()
				return
			}
		}
		_ = c.Close()
	}
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); _, _ = io.Copy(upstream, clientReader); closeEnd(upstream) }()
	go func() { defer wg.Done(); _, _ = io.Copy(clientConn, upstream); closeEnd(clientConn) }()
	wg.Wait()
	return true
}

func handleSocksConnect(w http.ResponseWriter, r *http.Request, dialSocks func(context.Context, string, string) (net.Conn, error)) {
	host, port, err := net.SplitHostPort(r.Host)
	if err != nil || host == "" || port == "" {
		http.Error(w, "Bad CONNECT target", http.StatusBadRequest)
		return
	}
	dialCtx, cancel := context.WithTimeout(r.Context(), socksBridgeDialTimeout)
	upstreamConn, err := dialSocks(dialCtx, "tcp", r.Host)
	cancel()
	if err != nil {
		http.Error(w, "SOCKS5 upstream dial failed", http.StatusBadGateway)
		return
	}
	defer upstreamConn.Close()
	if !pipeHijacked(w, "HTTP/1.1 200 Connection Established\r\n\r\n", upstreamConn, true) {
		http.Error(w, "Hijacking unsupported", http.StatusInternalServerError)
	}
}

func handleSocksHTTP(w http.ResponseWriter, r *http.Request, tr *http.Transport) {
	outReq := r.Clone(r.Context())
	outReq.RequestURI = ""
	if outReq.URL.Scheme == "" {
		outReq.URL.Scheme = "http"
	}
	if outReq.URL.Host == "" {
		outReq.URL.Host = r.Host
	}
	outReq.Header.Del("Proxy-Authorization")
	outReq.Header.Del("Proxy-Connection")

	resp, err := tr.RoundTrip(outReq)
	if err != nil {
		status := http.StatusBadGateway
		if errors.Is(err, context.Canceled) {
			status = http.StatusRequestTimeout
		}
		http.Error(w, "SOCKS5 HTTP forward failed", status)
		return
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusSwitchingProtocols {
		if rw, ok := resp.Body.(io.ReadWriteCloser); ok {
			var sb strings.Builder
			sb.WriteString("HTTP/1.1 101 Switching Protocols\r\n")
			for k, vals := range resp.Header {
				for _, v := range vals {
					sb.WriteString(k + ": " + v + "\r\n")
				}
			}
			sb.WriteString("\r\n")
			if pipeHijacked(w, sb.String(), rw, false) {
				return
			}
		}
	}

	for k, vals := range resp.Header {
		for _, v := range vals {
			w.Header().Add(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, resp.Body)
}
