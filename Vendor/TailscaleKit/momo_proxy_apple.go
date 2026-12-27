// Copyright (c) MoMo Agent contributors
// SPDX-License-Identifier: BSD-3-Clause

//go:build darwin || ios

package main

/*
#cgo LDFLAGS: -framework CFNetwork -framework CoreFoundation
#include <CFNetwork/CFNetwork.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdlib.h>
#include <string.h>

static int momo_copy_cfstring(CFStringRef str, char **out) {
    if (!str || !out) return 0;
    CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(str), kCFStringEncodingUTF8) + 1;
    if (size <= 1) return 0;
    char *buf = (char *)malloc((size_t)size);
    if (!buf) return 0;
    if (!CFStringGetCString(str, buf, size, kCFStringEncodingUTF8)) {
        free(buf);
        return 0;
    }
    *out = buf;
    return 1;
}

// Return codes: 0=direct, 1=HTTP/HTTPS, 2=SOCKS, 3=PAC URL, 4=PAC inline JS, -1=failure
static int momo_pick_proxy_from_array(CFArrayRef proxies, int allow_pac, char **host, int *port, char **extra) {
    if (!proxies) return -1;
    CFIndex count = CFArrayGetCount(proxies);
    if (count == 0) return 0;
    CFDictionaryRef chosen = NULL;
    int chosenKind = 0;
    for (CFIndex i = 0; i < count; i++) {
        CFDictionaryRef proxy = (CFDictionaryRef)CFArrayGetValueAtIndex(proxies, i);
        if (!proxy) continue;
        CFStringRef type = (CFStringRef)CFDictionaryGetValue(proxy, kCFProxyTypeKey);
        int kind = 0;
        if (!type || CFEqual(type, kCFProxyTypeNone)) kind = 0;
        else if (CFEqual(type, kCFProxyTypeHTTP) || CFEqual(type, kCFProxyTypeHTTPS)) kind = 1;
        else if (CFEqual(type, kCFProxyTypeSOCKS)) kind = 2;
        else if (allow_pac && CFEqual(type, kCFProxyTypeAutoConfigurationURL)) kind = 3;
        else if (allow_pac && CFEqual(type, kCFProxyTypeAutoConfigurationJavaScript)) kind = 4;
        else continue;
        if (i == 0 && kind == 0) return 0;
        if (kind == 1) { chosen = proxy; chosenKind = 1; break; }
        if (chosen == NULL || ((chosenKind == 3 || chosenKind == 4) && kind == 2)) { chosen = proxy; chosenKind = kind; }
    }
    if (!chosen || chosenKind == 0) return 0;
    if (chosenKind == 1 || chosenKind == 2) {
        CFStringRef name = (CFStringRef)CFDictionaryGetValue(chosen, kCFProxyHostNameKey);
        CFNumberRef number = (CFNumberRef)CFDictionaryGetValue(chosen, kCFProxyPortNumberKey);
        if (!name || !number || !CFNumberGetValue(number, kCFNumberIntType, port)) return -1;
        return momo_copy_cfstring(name, host) ? chosenKind : -1;
    }
    if (chosenKind == 3 && extra) {
        CFTypeRef val = CFDictionaryGetValue(chosen, kCFProxyAutoConfigurationURLKey);
        if (!val) return -1;
        CFStringRef urlStr = CFGetTypeID(val) == CFURLGetTypeID() ? CFURLGetString((CFURLRef)val)
                           : (CFGetTypeID(val) == CFStringGetTypeID() ? (CFStringRef)val : NULL);
        return (urlStr && momo_copy_cfstring(urlStr, extra)) ? 3 : -1;
    }
    if (chosenKind == 4 && extra) {
        CFStringRef jsStr = (CFStringRef)CFDictionaryGetValue(chosen, kCFProxyAutoConfigurationJavaScriptKey);
        return (jsStr && momo_copy_cfstring(jsStr, extra)) ? 4 : -1;
    }
    return -1;
}

static int momo_system_proxy(const char *target, char **host, int *port, char **extra) {
    CFURLRef url = CFURLCreateWithBytes(NULL, (const UInt8 *)target, (CFIndex)strlen(target), kCFStringEncodingUTF8, NULL);
    if (!url) return -1;
    CFDictionaryRef settings = CFNetworkCopySystemProxySettings();
    if (!settings) { CFRelease(url); return 0; }
    CFArrayRef proxies = CFNetworkCopyProxiesForURL(url, settings);
    CFRelease(settings); CFRelease(url);
    if (!proxies) return -1;
    int result = momo_pick_proxy_from_array(proxies, 1, host, port, extra);
    CFRelease(proxies);
    return result;
}

static int momo_eval_pac_script(const char *script, const char *target, char **host, int *port) {
    if (!script || !target) return -1;
    CFStringRef cfScript = CFStringCreateWithCString(NULL, script, kCFStringEncodingUTF8);
    if (!cfScript) cfScript = CFStringCreateWithCString(NULL, script, kCFStringEncodingISOLatin1);
    if (!cfScript) return -1;
    CFURLRef cfURL = CFURLCreateWithBytes(NULL, (const UInt8 *)target, (CFIndex)strlen(target), kCFStringEncodingUTF8, NULL);
    if (!cfURL) { CFRelease(cfScript); return -1; }
    CFErrorRef cfErr = NULL;
    CFArrayRef proxies = CFNetworkCopyProxiesForAutoConfigurationScript(cfScript, cfURL, &cfErr);
    CFRelease(cfScript); CFRelease(cfURL);
    if (cfErr) CFRelease(cfErr);
    if (!proxies) return -1;
    int result = momo_pick_proxy_from_array(proxies, 0, host, port, NULL);
    CFRelease(proxies);
    return result;
}
*/
import "C"

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/net/http/httpproxy"
	"tailscale.com/net/netns"
	"tailscale.com/net/tshttpproxy"
)

func init() {
	netns.SetEnabled(false)
	_ = os.Unsetenv("ALL_PROXY")
	_ = os.Unsetenv("all_proxy")
	if err := tshttpproxy.SetProxyFunc(func(target *url.URL) (*url.URL, error) {
		appleProxy.RLock()
		policy := appleProxy.policy
		appleProxy.RUnlock()
		return resolveAppleProxy(target, policy, systemProxy)
	}); err != nil {
		panic(err)
	}
}

type appleProxyPolicy struct{ mode, address string }

var appleProxy = struct {
	sync.RWMutex
	policy appleProxyPolicy
}{}

// Generic generation-fenced TTL cache with singleflight deduplication.
type singleFlightCall[V any] struct {
	done chan struct{}
	val  V
}

type ttlEntry[V any] struct {
	val     V
	expires time.Time
}

type ttlSingleFlight[V any] struct {
	sync.Mutex
	gen      uint64
	m        map[string]ttlEntry[V]
	inflight map[string]*singleFlightCall[V]
}

func newTTLSingleFlight[V any]() *ttlSingleFlight[V] {
	return &ttlSingleFlight[V]{m: make(map[string]ttlEntry[V]), inflight: make(map[string]*singleFlightCall[V])}
}

func (c *ttlSingleFlight[V]) clear() {
	c.Lock()
	c.gen++
	c.m = make(map[string]ttlEntry[V])
	c.inflight = make(map[string]*singleFlightCall[V])
	c.Unlock()
}

func (c *ttlSingleFlight[V]) do(key string, accept func(V) bool, fn func() (V, time.Duration)) V {
	now := time.Now()
	c.Lock()
	startGen := c.gen
	if entry, ok := c.m[key]; ok && now.Before(entry.expires) && (accept == nil || accept(entry.val)) {
		c.Unlock()
		return entry.val
	}
	if call, ok := c.inflight[key]; ok {
		c.Unlock()
		<-call.done
		return call.val
	}
	call := &singleFlightCall[V]{done: make(chan struct{})}
	c.inflight[key] = call
	c.Unlock()

	val, ttl := fn()

	c.Lock()
	if c.gen == startGen {
		c.m[key] = ttlEntry[V]{val: val, expires: time.Now().Add(ttl)}
	}
	call.val = val
	if c.inflight[key] == call {
		delete(c.inflight, key)
	}
	close(call.done)
	c.Unlock()
	return val
}

type autoDirectEntry struct {
	reachable bool
	sysSig    string
}

type pacScriptResult struct {
	script string
	err    error
}

type pacEvalResult struct {
	kind int
	host string
	port int
	err  error
}

var (
	autoDirectCache   = newTTLSingleFlight[autoDirectEntry]()
	pacScriptCache    = newTTLSingleFlight[pacScriptResult]()
	pacEvalCache      = newTTLSingleFlight[pacEvalResult]()
	appleCFProxySem   = make(chan struct{}, 2)
	directProbeDNSSem = make(chan struct{}, 4)
	pacHTTPClient     = &http.Client{
		Timeout: 1500 * time.Millisecond,
		Transport: &http.Transport{
			Proxy:               nil,
			MaxIdleConns:        4,
			IdleConnTimeout:     30 * time.Second,
			TLSHandshakeTimeout: 1200 * time.Millisecond,
		},
	}
)

const maxPACScriptBytes = 1 << 20 // 1 MiB

func clearAutoDirectCache() {
	autoDirectCache.clear()
	pacScriptCache.clear()
	pacEvalCache.clear()
	pruneDeadSocksBridges()
}

func nat64EmbeddedIPv4(ip net.IP) (net.IP, bool) {
	ip16 := ip.To16()
	if ip16 == nil || ip.To4() != nil {
		return nil, false
	}
	if ip16[0] == 0x00 && ip16[1] == 0x64 && ip16[2] == 0xff && ip16[3] == 0x9b &&
		ip16[4] == 0 && ip16[5] == 0 && ip16[6] == 0 && ip16[7] == 0 &&
		ip16[8] == 0 && ip16[9] == 0 && ip16[10] == 0 && ip16[11] == 0 {
		return net.IPv4(ip16[12], ip16[13], ip16[14], ip16[15]), true
	}
	return nil, false
}

// isFakeIP returns true for RFC 2544 Fake-IP TUN pools (198.18.0.0/15) and NAT64-wrapped Fake-IPs.
func isFakeIP(ip net.IP) bool {
	if ip == nil {
		return false
	}
	if ip4 := ip.To4(); ip4 != nil {
		return ip4[0] == 198 && (ip4[1] == 18 || ip4[1] == 19)
	}
	if embedded, ok := nat64EmbeddedIPv4(ip); ok {
		return isFakeIP(embedded)
	}
	return false
}

// isDirectPublicIP returns true only for genuine globally routable unicast IPs.
func isDirectPublicIP(ip net.IP) bool {
	if ip == nil || ip.IsUnspecified() || ip.IsLoopback() || ip.IsPrivate() ||
		ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() || ip.IsMulticast() || isFakeIP(ip) {
		return false
	}
	if ip4 := ip.To4(); ip4 != nil {
		return !(ip4[0] == 100 && ip4[1] >= 64 && ip4[1] <= 127) // reject 100.64.0.0/10 CGNAT/Tailscale
	}
	if embedded, ok := nat64EmbeddedIPv4(ip); ok {
		return isDirectPublicIP(embedded)
	}
	if ip16 := ip.To16(); ip16 != nil && ip16[0] == 0x20 && ip16[1] == 0x01 && ip16[2] == 0x00 && ip16[3] == 0x02 && ip16[4] == 0 && ip16[5] == 0 {
		return false // RFC 5180 2001:2::/48
	}
	return true
}

func defaultProbeDirectHost(target *url.URL) bool { return defaultProbeDirectHostWithSig(target, "") }

func defaultProbeDirectHostWithSig(target *url.URL, sysSig string) bool {
	if target == nil || target.Hostname() == "" {
		return false
	}
	host, port := target.Hostname(), target.Port()
	useTLS := target.Scheme == "https" || target.Scheme == "wss" || port == "443"
	if port == "" || (port == "80" && (target.Scheme == "http" || target.Scheme == "ws")) {
		port, useTLS = "443", true
	}
	addr := net.JoinHostPort(host, port)
	res := autoDirectCache.do(addr, func(e autoDirectEntry) bool { return e.sysSig == sysSig }, func() (autoDirectEntry, time.Duration) {
		reachable, ttl := runDirectHostProbe(host, port, useTLS)
		return autoDirectEntry{reachable: reachable, sysSig: sysSig}, ttl
	})
	return res.reachable
}

func lookupDirectProbeIPs(ctx context.Context, host string, lookup func(context.Context, string, string) ([]net.IP, error)) ([]net.IP, error) {
	select {
	case directProbeDNSSem <- struct{}{}:
		defer func() { <-directProbeDNSSem }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	return lookup(ctx, "ip", host)
}

func runDirectHostProbe(host, port string, useTLS bool) (bool, time.Duration) {
	probeCtx, probeCancel := context.WithTimeout(context.Background(), 900*time.Millisecond)
	defer probeCancel()

	var candidates []net.IP
	if parsed := net.ParseIP(host); parsed != nil {
		if !isDirectPublicIP(parsed) {
			return false, 30 * time.Second
		}
		candidates = []net.IP{parsed}
	} else {
		ips, err := lookupDirectProbeIPs(probeCtx, host, net.DefaultResolver.LookupIP)
		if err != nil || len(ips) == 0 {
			return false, 15 * time.Second
		}
		var v4s, v6s []net.IP
		for _, ip := range ips {
			if !isDirectPublicIP(ip) {
				return false, 30 * time.Second
			}
			if ip.To4() != nil {
				v4s = append(v4s, ip)
			} else {
				v6s = append(v6s, ip)
			}
		}
		candidates = append(v4s, v6s...)
		if len(candidates) > 2 {
			candidates = candidates[:2]
		}
	}

	dialer := &net.Dialer{Timeout: 900 * time.Millisecond}
	dialOne := func(ctx context.Context, ip net.IP) bool {
		dialAddr := net.JoinHostPort(ip.String(), port)
		var conn net.Conn
		var err error
		if useTLS {
			conn, err = (&tls.Dialer{NetDialer: dialer, Config: &tls.Config{ServerName: host, MinVersion: tls.VersionTLS12}}).DialContext(ctx, "tcp", dialAddr)
		} else {
			conn, err = dialer.DialContext(ctx, "tcp", dialAddr)
		}
		if err == nil {
			_ = conn.Close()
			return true
		}
		return false
	}

	if len(candidates) == 1 {
		if dialOne(probeCtx, candidates[0]) {
			return true, 60 * time.Second
		}
		return false, 15 * time.Second
	}
	dialCtx, dialCancel := context.WithCancel(probeCtx)
	defer dialCancel()
	results := make(chan bool, len(candidates))
	for _, ip := range candidates {
		go func(targetIP net.IP) { results <- dialOne(dialCtx, targetIP) }(ip)
	}
	for range candidates {
		if <-results {
			dialCancel()
			return true, 60 * time.Second
		}
	}
	return false, 15 * time.Second
}

func cacheAutoDirectResult(addr string, reachable bool, ttl time.Duration, sysSig string) {
	autoDirectCache.Lock()
	autoDirectCache.m[addr] = ttlEntry[autoDirectEntry]{val: autoDirectEntry{reachable: reachable, sysSig: sysSig}, expires: time.Now().Add(ttl)}
	autoDirectCache.Unlock()
}

//export TsnetMoMoSetProxy
func TsnetMoMoSetProxy(mode, address *C.char) C.int {
	if mode == nil || address == nil {
		return C.int(syscall.EINVAL)
	}
	policy, err := parseAppleProxy(C.GoString(mode), C.GoString(address))
	if err != nil {
		return C.int(syscall.EINVAL)
	}
	appleProxy.Lock()
	appleProxy.policy = policy
	appleProxy.Unlock()
	clearAutoDirectCache()
	return 0
}

func parseAppleProxy(mode, address string) (appleProxyPolicy, error) {
	if mode == "auto" || mode == "system" || mode == "direct" {
		return appleProxyPolicy{mode: mode}, nil
	}
	u, err := url.Parse(address)
	if mode != "manual" || err != nil || u == nil || u.Hostname() == "" ||
		(u.Scheme != "http" && u.Scheme != "https") ||
		u.User != nil || (u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" {
		return appleProxyPolicy{}, errors.New("invalid proxy address")
	}
	port, err := strconv.Atoi(u.Port())
	if err != nil || port < 1 || port > 65535 {
		return appleProxyPolicy{}, errors.New("invalid proxy port")
	}
	u.Path = ""
	return appleProxyPolicy{mode: mode, address: u.String()}, nil
}

func resolveAppleProxy(target *url.URL, policy appleProxyPolicy, system func(*url.URL) (*url.URL, error)) (*url.URL, error) {
	return resolveAppleProxyWithSigProbe(target, policy, system, defaultProbeDirectHostWithSig)
}

func resolveAppleProxyWithProbe(target *url.URL, policy appleProxyPolicy, system func(*url.URL) (*url.URL, error), probeDirect func(*url.URL) bool) (*url.URL, error) {
	var sigProbe func(*url.URL, string) bool
	if probeDirect != nil {
		sigProbe = func(u *url.URL, _ string) bool { return probeDirect(u) }
	}
	return resolveAppleProxyWithSigProbe(target, policy, system, sigProbe)
}

func resolveAppleProxyWithSigProbe(target *url.URL, policy appleProxyPolicy, system func(*url.URL) (*url.URL, error), probeDirect func(*url.URL, string) bool) (*url.URL, error) {
	bypass := httpproxy.Config{HTTPProxy: "http://proxy.invalid", HTTPSProxy: "http://proxy.invalid"}
	if proxy, err := bypass.ProxyFunc()(target); proxy == nil || err != nil {
		return nil, err
	}
	if policy.mode == "direct" {
		return nil, nil
	}
	if policy.mode == "manual" {
		return (&httpproxy.Config{HTTPProxy: policy.address, HTTPSProxy: policy.address}).ProxyFunc()(target)
	}
	if policy.mode == "auto" {
		sysProxy, sysErr := system(target)
		sig := "none"
		if sysProxy != nil {
			sig = sysProxy.Redacted()
		} else if sysErr != nil {
			sig = "err:" + sysErr.Error()
		}
		if sysProxy == nil && sysErr == nil {
			return nil, nil
		}
		if probeDirect != nil && probeDirect(target, sig) {
			return nil, nil
		}
		return sysProxy, sysErr
	}
	return system(target)
}

func fetchPACScriptCached(pacURL string) (string, error) {
	parsed, err := url.Parse(strings.TrimSpace(pacURL))
	if err != nil || parsed == nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
		return "", errors.New("invalid PAC URL")
	}
	key := parsed.String()
	res := pacScriptCache.do(key, nil, func() (pacScriptResult, time.Duration) {
		script, fetchErr := fetchPACScriptHTTP(key)
		if fetchErr != nil {
			return pacScriptResult{err: fetchErr}, 10 * time.Second
		}
		return pacScriptResult{script: script}, 60 * time.Second
	})
	return res.script, res.err
}

func fetchPACScriptHTTP(pacURL string) (string, error) {
	req, err := http.NewRequest(http.MethodGet, pacURL, nil)
	if err != nil {
		return "", err
	}
	resp, err := pacHTTPClient.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", errors.New("PAC URL returned non-2xx status")
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxPACScriptBytes+1))
	if err != nil {
		return "", err
	}
	if len(body) == 0 || len(body) > maxPACScriptBytes {
		return "", errors.New("PAC script empty or too large")
	}
	return string(body), nil
}

func evalPACScript(script string, target *url.URL) (*url.URL, error) {
	if target == nil || strings.TrimSpace(script) == "" {
		return nil, errors.New("invalid PAC evaluation arguments")
	}
	sum := sha256.Sum256([]byte(script))
	cacheKey := hex.EncodeToString(sum[:8]) + "|" + target.Scheme + "|" + target.Host
	res := pacEvalCache.do(cacheKey, nil, func() (pacEvalResult, time.Duration) {
		r := runPACEval(script, target)
		if r.err != nil {
			return r, 10 * time.Second
		}
		return r, 60 * time.Second
	})
	return resolvedProxyURLFromEval(res)
}

func runPACEval(script string, target *url.URL) pacEvalResult {
	appleCFProxySem <- struct{}{}
	defer func() { <-appleCFProxySem }()
	cleanScript := strings.ToValidUTF8(script, " ")
	wrapped := cleanScript + "\n;(function(){try{if(typeof FindProxyForURL==='function'){var __momoOrig=FindProxyForURL;FindProxyForURL=function(u,h){var r=__momoOrig(u,h);return typeof r==='string'?r.replace(/\\bSOCKS5\\b/gi,'SOCKS'):r;};}}catch(e){}})();\n"
	cScript, cTarget := C.CString(wrapped), C.CString(target.String())
	defer C.free(unsafe.Pointer(cScript))
	defer C.free(unsafe.Pointer(cTarget))

	var host *C.char
	var port C.int
	kind := int(C.momo_eval_pac_script(cScript, cTarget, &host, &port))
	hostStr := ""
	if host != nil {
		hostStr = C.GoString(host)
		C.free(unsafe.Pointer(host))
	}
	if kind < 0 {
		return pacEvalResult{kind: kind, err: errors.New("cannot evaluate PAC script")}
	}
	return pacEvalResult{kind: kind, host: hostStr, port: int(port)}
}

func resolvedProxyURLFromEval(res pacEvalResult) (*url.URL, error) {
	if res.err != nil {
		return nil, res.err
	}
	switch res.kind {
	case 0:
		return nil, nil
	case 1:
		if res.host == "" || res.port < 1 || res.port > 65535 {
			return nil, errors.New("invalid system proxy address")
		}
		return &url.URL{Scheme: "http", Host: net.JoinHostPort(res.host, strconv.Itoa(res.port))}, nil
	case 2:
		if res.host == "" || res.port < 1 || res.port > 65535 {
			return nil, errors.New("invalid SOCKS5 proxy address")
		}
		return socksBridgeURL(net.JoinHostPort(res.host, strconv.Itoa(res.port)))
	default:
		return nil, errors.New("cannot resolve system proxy configuration")
	}
}

func querySystemProxyRaw(targetURL string) (kind int, hostStr, extraStr string, port int) {
	appleCFProxySem <- struct{}{}
	defer func() { <-appleCFProxySem }()
	raw := C.CString(targetURL)
	defer C.free(unsafe.Pointer(raw))
	var host, extra *C.char
	var cPort C.int
	kind = int(C.momo_system_proxy(raw, &host, &cPort, &extra))
	if host != nil {
		hostStr = C.GoString(host)
		C.free(unsafe.Pointer(host))
	}
	if extra != nil {
		extraStr = C.GoString(extra)
		C.free(unsafe.Pointer(extra))
	}
	return kind, hostStr, extraStr, int(cPort)
}

func systemProxy(target *url.URL) (*url.URL, error) {
	kind, hostStr, extraStr, port := querySystemProxyRaw(target.String())
	switch kind {
	case 0, 1, 2:
		return resolvedProxyURLFromEval(pacEvalResult{kind: kind, host: hostStr, port: port})
	case 3:
		if extraStr == "" {
			return nil, errors.New("system PAC URL missing")
		}
		script, err := fetchPACScriptCached(extraStr)
		if err != nil {
			return nil, err
		}
		return evalPACScript(script, target)
	case 4:
		if extraStr == "" {
			return nil, errors.New("system PAC script missing")
		}
		return evalPACScript(extraStr, target)
	default:
		return nil, errors.New("cannot read system proxy configuration")
	}
}
