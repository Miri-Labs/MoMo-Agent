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

// Read the OS configuration for each destination. CopyProxiesForURL applies
// the system bypass list; it does not execute PAC scripts.
// Prefers HTTP/HTTPS CONNECT proxies over SOCKS or PAC when multiple entries exist
// because Tailscale's derphttp client supports HTTP CONNECT natively but not SOCKS5.
static int momo_system_proxy(const char *target, char **host, int *port) {
    CFURLRef url = CFURLCreateWithBytes(NULL, (const UInt8 *)target, strlen(target), kCFStringEncodingUTF8, NULL);
    if (!url) return -1;
    CFDictionaryRef settings = CFNetworkCopySystemProxySettings();
    if (!settings) { CFRelease(url); return 0; }
    CFArrayRef proxies = CFNetworkCopyProxiesForURL(url, settings);
    CFRelease(settings); CFRelease(url);
    if (!proxies) return -1;
    int result = 0;
    CFIndex count = CFArrayGetCount(proxies);
    CFDictionaryRef chosen = NULL;
    int chosenKind = 0;
    for (CFIndex i = 0; i < count; i++) {
        CFDictionaryRef proxy = CFArrayGetValueAtIndex(proxies, i);
        CFStringRef type = CFDictionaryGetValue(proxy, kCFProxyTypeKey);
        int kind = 0;
        if (!type || CFEqual(type, kCFProxyTypeNone)) kind = 0;
        else if (CFEqual(type, kCFProxyTypeHTTP) || CFEqual(type, kCFProxyTypeHTTPS)) kind = 1;
        else if (CFEqual(type, kCFProxyTypeSOCKS)) kind = 2;
        else kind = 3; // PAC requires a separate asynchronous resolver.
        if (i == 0 && kind == 0) {
            chosen = proxy;
            chosenKind = 0;
            break;
        }
        if (kind == 1) {
            // Best choice: HTTP/HTTPS CONNECT works for both controlplane and DERP.
            chosen = proxy;
            chosenKind = 1;
            break;
        }
        if (chosen == NULL || (chosenKind == 3 && kind == 2)) {
            chosen = proxy;
            chosenKind = kind;
        }
    }
    result = chosenKind;
    if (chosen && (result == 1 || result == 2)) {
        CFStringRef name = CFDictionaryGetValue(chosen, kCFProxyHostNameKey);
        CFNumberRef number = CFDictionaryGetValue(chosen, kCFProxyPortNumberKey);
        if (!name || !number || !CFNumberGetValue(number, kCFNumberIntType, port)) result = -1;
        else {
            CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(name), kCFStringEncodingUTF8) + 1;
            *host = malloc(size);
            if (!*host || !CFStringGetCString(name, *host, size, kCFStringEncodingUTF8)) result = -1;
        }
    }
    CFRelease(proxies);
    return result;
}
*/
import "C"

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/net/http/httpproxy"
	"tailscale.com/net/netmon"
	"tailscale.com/net/tshttpproxy"
)

func init() {
	// This native app resolves one proxy at the HTTP transport. netns otherwise
	// wraps even that proxy connection in a second, cached ALL_PROXY SOCKS dialer.
	// Do not inherit a launcher's stale shell route into the application node.
	_ = os.Unsetenv("ALL_PROXY")
	_ = os.Unsetenv("all_proxy")
	// Register before the first tsnet server starts. This changes only the
	// control/DERP HTTP transport, not the tailnet-only application transport.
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

type autoDirectEntry struct {
	reachable bool
	expires   time.Time
	sysSig    string
}

type autoDirectInFlight struct {
	done      chan struct{}
	reachable bool
}

var autoDirectCache = struct {
	sync.Mutex
	m        map[string]autoDirectEntry
	inflight map[string]*autoDirectInFlight
}{
	m:        make(map[string]autoDirectEntry),
	inflight: make(map[string]*autoDirectInFlight),
}

func clearAutoDirectCache() {
	autoDirectCache.Lock()
	autoDirectCache.m = make(map[string]autoDirectEntry)
	autoDirectCache.Unlock()
}

// isDirectPublicIP returns true only for genuine globally routable unicast IPs.
// Specifically rejects Clash/Surge/Mihomo/Shadowrocket Fake-IP TUN ranges (198.18.0.0/15,
// RFC 6052 NAT64 64:ff9b::/96 wrapping Fake-IPs, and RFC 5180 2001:2::/48),
// CGNAT/Tailscale ranges (100.64.0.0/10), RFC1918 private networks, loopback, and link-local
// addresses so Fake-IP TUN adapters never trick "auto" mode into bypassing the system proxy.
func isDirectPublicIP(ip net.IP) bool {
	if ip == nil || ip.IsUnspecified() || ip.IsLoopback() || ip.IsPrivate() ||
		ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() || ip.IsMulticast() {
		return false
	}
	if ip4 := ip.To4(); ip4 != nil {
		// 198.18.0.0/15 (RFC 2544 benchmark / Fake-IP TUN pool)
		if ip4[0] == 198 && (ip4[1] == 18 || ip4[1] == 19) {
			return false
		}
		// 100.64.0.0/10 (RFC 6598 CGNAT / Tailscale)
		if ip4[0] == 100 && ip4[1] >= 64 && ip4[1] <= 127 {
			return false
		}
		return true
	}
	if ip16 := ip.To16(); ip16 != nil {
		// RFC 6052 Well-Known NAT64 prefix 64:ff9b::/96 -> validate embedded IPv4!
		if ip16[0] == 0x00 && ip16[1] == 0x64 && ip16[2] == 0xff && ip16[3] == 0x9b &&
			ip16[4] == 0 && ip16[5] == 0 && ip16[6] == 0 && ip16[7] == 0 &&
			ip16[8] == 0 && ip16[9] == 0 && ip16[10] == 0 && ip16[11] == 0 {
			embedded := net.IPv4(ip16[12], ip16[13], ip16[14], ip16[15])
			return isDirectPublicIP(embedded)
		}
		// RFC 5180 IPv6 benchmark range 2001:2::/48
		if ip16[0] == 0x20 && ip16[1] == 0x01 && ip16[2] == 0x00 && ip16[3] == 0x02 &&
			ip16[4] == 0 && ip16[5] == 0 {
			return false
		}
	}
	return true
}

func makePhysicalBoundDialer() *net.Dialer {
	d := &net.Dialer{Timeout: 900 * time.Millisecond}
	if ifIdx, err := netmon.DefaultRouteInterfaceIndex(); err == nil && ifIdx > 0 {
		d.Control = func(network, _ string, c syscall.RawConn) error {
			var sockErr error
			ctrlErr := c.Control(func(fd uintptr) {
				if strings.HasSuffix(network, "6") {
					sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, syscall.IPV6_BOUND_IF, ifIdx)
				} else {
					sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_BOUND_IF, ifIdx)
				}
			})
			if ctrlErr != nil {
				return ctrlErr
			}
			return sockErr
		}
	}
	return d
}

func defaultProbeDirectHost(target *url.URL) bool {
	return defaultProbeDirectHostWithSig(target, "")
}

func defaultProbeDirectHostWithSig(target *url.URL, sysSig string) bool {
	if target == nil {
		return false
	}
	host := target.Hostname()
	if host == "" {
		return false
	}
	port := target.Port()
	useTLS := target.Scheme == "https" || target.Scheme == "wss" || port == "443"
	if port == "" {
		if target.Scheme == "http" || target.Scheme == "ws" {
			// Port-80 targets (e.g. http://controlplane.tailscale.com/ts2021) are probed
			// on port 443 with real TLS SNI so GFW DPI that accepts TCP SYN on port 80
			// and resets on HTTP Host/Upgrade cannot spoof direct reachability.
			port = "443"
			useTLS = true
		} else {
			port = "443"
			useTLS = true
		}
	} else if port == "80" && (target.Scheme == "http" || target.Scheme == "ws") {
		port = "443"
		useTLS = true
	}
	addr := net.JoinHostPort(host, port)

	// Fast cache hit (keyed with per-target system proxy signature so macOS bypass lists or
	// differing HTTP/HTTPS proxy configs never thrash the global cache) + singleflight deduplication.
	now := time.Now()
	autoDirectCache.Lock()
	if entry, ok := autoDirectCache.m[addr]; ok && entry.sysSig == sysSig && now.Before(entry.expires) {
		autoDirectCache.Unlock()
		return entry.reachable
	}
	if call, ok := autoDirectCache.inflight[addr]; ok {
		autoDirectCache.Unlock()
		<-call.done
		return call.reachable
	}
	call := &autoDirectInFlight{done: make(chan struct{})}
	autoDirectCache.inflight[addr] = call
	autoDirectCache.Unlock()

	reachable, ttl := runDirectHostProbe(host, port, useTLS)
	cacheAutoDirectResult(addr, reachable, ttl, sysSig)

	autoDirectCache.Lock()
	call.reachable = reachable
	delete(autoDirectCache.inflight, addr)
	close(call.done)
	autoDirectCache.Unlock()
	return reachable
}

func runDirectHostProbe(host, port string, useTLS bool) (bool, time.Duration) {
	// Single shared tight deadline (900ms) covering BOTH DNS and TLS handshake so
	// blocked endpoints never starve netcheck's post-STUN budget.
	probeCtx, probeCancel := context.WithTimeout(context.Background(), 900*time.Millisecond)
	defer probeCancel()

	var candidates []net.IP
	if parsed := net.ParseIP(host); parsed != nil {
		if !isDirectPublicIP(parsed) {
			return false, 30 * time.Second
		}
		candidates = []net.IP{parsed}
	} else {
		ips, err := net.DefaultResolver.LookupIP(probeCtx, "ip", host)
		if err != nil || len(ips) == 0 {
			return false, 15 * time.Second
		}
		// Reject immediately if ANY resolved IP is a Fake-IP (e.g. 198.18.0.x from Clash TUN)
		// or non-public; prefer IPv4 candidates first on dual-stack networks.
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

	dialer := makePhysicalBoundDialer()
	dialOne := func(ctx context.Context, ip net.IP) bool {
		dialAddr := net.JoinHostPort(ip.String(), port)
		if useTLS {
			tlsDialer := &tls.Dialer{
				NetDialer: dialer,
				Config: &tls.Config{
					ServerName: host,
					MinVersion: tls.VersionTLS12,
				},
			}
			conn, err := tlsDialer.DialContext(ctx, "tcp", dialAddr)
			if err == nil {
				_ = conn.Close()
				return true
			}
			return false
		}
		conn, err := dialer.DialContext(ctx, "tcp", dialAddr)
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

	// Race up to 2 candidates in parallel so a blackholed IPv4 never starves IPv6 / secondary IP.
	dialCtx, dialCancel := context.WithCancel(probeCtx)
	defer dialCancel()
	results := make(chan bool, len(candidates))
	for _, ip := range candidates {
		targetIP := ip
		go func() {
			results <- dialOne(dialCtx, targetIP)
		}()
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
	autoDirectCache.m[addr] = autoDirectEntry{reachable: reachable, expires: time.Now().Add(ttl), sysSig: sysSig}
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

func resolveAppleProxyWithProbe(
	target *url.URL,
	policy appleProxyPolicy,
	system func(*url.URL) (*url.URL, error),
	probeDirect func(*url.URL) bool,
) (*url.URL, error) {
	var sigProbe func(*url.URL, string) bool
	if probeDirect != nil {
		sigProbe = func(u *url.URL, _ string) bool { return probeDirect(u) }
	}
	return resolveAppleProxyWithSigProbe(target, policy, system, sigProbe)
}

func resolveAppleProxyWithSigProbe(
	target *url.URL,
	policy appleProxyPolicy,
	system func(*url.URL) (*url.URL, error),
	probeDirect func(*url.URL, string) bool,
) (*url.URL, error) {
	// Loopback always stays local. System destination bypass rules are applied
	// by CFNetwork. Shell HTTP(S)_PROXY and NO_PROXY do not override GUI settings.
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
			sig = sysProxy.String()
		} else if sysErr != nil {
			sig = "err:" + sysErr.Error()
		}
		if sysProxy == nil && sysErr == nil {
			return nil, nil
		}
		// Prefer direct control/DERP links whenever directly reachable to avoid Clash/local
		// proxy reloads dropping long-lived DERP TCP sockets, and gracefully bypass PAC/SOCKS errors.
		if probeDirect != nil && probeDirect(target, sig) {
			return nil, nil
		}
		return sysProxy, sysErr
	}
	return system(target)
}

func systemProxy(target *url.URL) (*url.URL, error) {
	raw := C.CString(target.String())
	defer C.free(unsafe.Pointer(raw))
	var host *C.char
	var port C.int
	kind := C.momo_system_proxy(raw, &host, &port)
	if host != nil {
		defer C.free(unsafe.Pointer(host))
	}
	switch kind {
	case 0:
		return nil, nil
	case 1:
		if host == nil || C.GoString(host) == "" || port < 1 || port > 65535 {
			return nil, errors.New("invalid system proxy address")
		}
		// kCFProxyTypeHTTPS describes an HTTP CONNECT proxy.
		return &url.URL{Scheme: "http", Host: net.JoinHostPort(C.GoString(host), strconv.Itoa(int(port)))}, nil
	case 2:
		// Tailscale's derphttp transport speaks HTTP CONNECT, not SOCKS5. Fail explicitly instead
		// of handing socks5:// to derphttp (auto mode automatically falls back to direct when reachable).
		return nil, errors.New("system proxy uses SOCKS5 only; enable an HTTP/HTTPS proxy or use auto/direct mode")
	case 3:
		return nil, errors.New("system proxy uses PAC; automatic proxy scripts are not supported by embedded Tailscale")
	default:
		return nil, errors.New("cannot read system proxy configuration")
	}
}
