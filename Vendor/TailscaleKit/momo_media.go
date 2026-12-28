// Copyright (c) MoMo Agent contributors. SPDX-License-Identifier: BSD-3-Clause
package main

/*
#include <stdlib.h>
*/
import "C"
import (
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Session-scoped datagram bridge for native libwebrtc over the embedded tailnet.
// Pins all local candidate endpoints + 127.0.0.1 aliases and uses zero-alloc ReadFromUDPAddrPort.
type momoMediaBridge struct {
	owner          int
	local          *net.UDPConn
	tail           net.PacketConn
	mu             sync.RWMutex
	source         netip.AddrPort
	allowedSources map[netip.AddrPort]struct{}
	lastActive     time.Time
	mediaLocked    bool
	remote         netip.AddrPort
	remoteUDP      *net.UDPAddr
	configured     bool
	once           sync.Once
}

var momoMedia = struct {
	sync.Mutex
	items map[int]*momoMediaBridge
}{items: make(map[int]*momoMediaBridge)}
var momoMediaID atomic.Int32

func (b *momoMediaBridge) close() { b.once.Do(func() { b.local.Close(); b.tail.Close() }) }

func (b *momoMediaBridge) isAllowedLocalSource(addr netip.AddrPort, firstByte byte) (netip.AddrPort, *net.UDPAddr, bool) {
	now := time.Now()
	// RFC 7983: 0..3 = STUN, 20..63 = DTLS, 128..191 = SRTP/SRTCP.
	isMedia := (firstByte >= 20 && firstByte <= 63) || (firstByte >= 128 && firstByte <= 191)

	b.mu.RLock()
	if !b.remote.IsValid() {
		b.mu.RUnlock()
		return netip.AddrPort{}, nil, false
	}
	if addr == b.source {
		r, ru := b.remote, b.remoteUDP
		needTS := b.lastActive.IsZero() || now.Sub(b.lastActive) > 250*time.Millisecond || (isMedia && !b.mediaLocked)
		b.mu.RUnlock()
		if needTS {
			b.mu.Lock()
			if b.source == addr {
				b.lastActive = now
				if isMedia {
					b.mediaLocked = true
				}
			}
			b.mu.Unlock()
		}
		return r, ru, true
	}
	if _, ok := b.allowedSources[addr]; !ok {
		b.mu.RUnlock()
		return netip.AddrPort{}, nil, false
	}
	samePort, active, age, locked := addr.Port() == b.source.Port(), !b.lastActive.IsZero(), now.Sub(b.lastActive), b.mediaLocked
	r, ru := b.remote, b.remoteUDP
	b.mu.RUnlock()

	if !samePort && !isMedia && active {
		holdWindow := 1500 * time.Millisecond
		if locked {
			holdWindow = 2500 * time.Millisecond
		}
		if age < holdWindow {
			return netip.AddrPort{}, nil, false
		}
	}

	b.mu.Lock()
	b.source, b.lastActive = addr, now
	if isMedia {
		b.mediaLocked = true
	} else if !samePort {
		b.mediaLocked = false
	}
	b.mu.Unlock()
	return r, ru, true
}

func (b *momoMediaBridge) replyTarget(from netip.AddrPort) (netip.AddrPort, bool) {
	b.mu.RLock()
	defer b.mu.RUnlock()
	if !b.source.IsValid() || !b.remote.IsValid() || from != b.remote {
		return netip.AddrPort{}, false
	}
	return b.source, true
}

func isTimeoutErr(err error) bool {
	ne, ok := err.(net.Error)
	return ok && ne.Timeout()
}

func (b *momoMediaBridge) pump(toTail bool) {
	defer b.close()
	buf := make([]byte, 65536)
	var lastDeadline time.Time
	for {
		if toTail {
			n, addr, err := b.local.ReadFromUDPAddrPort(buf)
			if err != nil {
				return
			}
			if n == 0 {
				continue
			}
			remote, remoteUDP, ok := b.isAllowedLocalSource(netip.AddrPortFrom(addr.Addr().Unmap(), addr.Port()), buf[0])
			if !ok {
				continue
			}
			if now := time.Now(); now.Sub(lastDeadline) > 250*time.Millisecond {
				_ = b.tail.SetWriteDeadline(now.Add(500 * time.Millisecond))
				lastDeadline = now
			}
			if remoteUDP == nil {
				remoteUDP = net.UDPAddrFromAddrPort(remote)
			}
			if _, err = b.tail.WriteTo(buf[:n], remoteUDP); err != nil && !isTimeoutErr(err) {
				return
			}
		} else {
			n, from, err := b.tail.ReadFrom(buf)
			if err != nil {
				return
			}
			var ap netip.AddrPort
			if ua, ok := from.(*net.UDPAddr); ok {
				ap = ua.AddrPort()
			} else if ap, err = netip.ParseAddrPort(from.String()); err != nil {
				continue
			}
			src, ok := b.replyTarget(netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port()))
			if !ok {
				continue
			}
			if _, err = b.local.WriteToUDPAddrPort(buf[:n], src); err != nil && !isTimeoutErr(err) {
				return
			}
		}
	}
}

func localMediaAddress(ip netip.Addr) bool {
	if ip.IsLoopback() {
		return ip.Is4()
	}
	list, _ := net.InterfaceAddrs()
	for _, a := range list {
		if p, err := netip.ParsePrefix(a.String()); err == nil && p.Addr() == ip {
			return true
		}
	}
	return false
}

func (b *momoMediaBridge) configure(source, remote netip.AddrPort) error {
	return b.configureSources([]netip.AddrPort{source}, remote)
}

func (b *momoMediaBridge) configureSources(sources []netip.AddrPort, remote netip.AddrPort) error {
	if len(sources) == 0 || len(sources) > 16 || !remote.IsValid() || remote.Port() == 0 ||
		!netip.MustParsePrefix("100.64.0.0/10").Contains(remote.Addr()) {
		return errors.New("invalid media endpoints")
	}
	allowed := make(map[netip.AddrPort]struct{}, len(sources)*2)
	loopback4 := netip.AddrFrom4([4]byte{127, 0, 0, 1})
	for _, s := range sources {
		s = netip.AddrPortFrom(s.Addr().Unmap(), s.Port())
		if !s.IsValid() || s.Port() == 0 || !s.Addr().Is4() || !localMediaAddress(s.Addr()) {
			return errors.New("invalid media endpoints")
		}
		allowed[s] = struct{}{}
		allowed[netip.AddrPortFrom(loopback4, s.Port())] = struct{}{}
	}
	primary := netip.AddrPortFrom(sources[0].Addr().Unmap(), sources[0].Port())
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.configured {
		if b.remote != remote || len(b.allowedSources) != len(allowed) {
			return errors.New("media route is immutable")
		}
		for k := range allowed {
			if _, exists := b.allowedSources[k]; !exists {
				return errors.New("media route is immutable")
			}
		}
		return nil
	}
	b.source, b.allowedSources, b.remote, b.remoteUDP, b.configured = primary, allowed, remote, net.UDPAddrFromAddrPort(remote), true
	return nil
}

//export TsnetMoMoMediaOpen
func TsnetMoMoMediaOpen(sd C.int, out **C.char) C.int {
	s := getServer(sd)
	if s == nil || out == nil {
		return -1
	}
	*out = nil
	momoMedia.Lock()
	defer momoMedia.Unlock()
	count := 0
	for _, b := range momoMedia.items {
		if b.owner == int(sd) {
			count++
		}
	}
	if count >= 4 {
		return s.recErr(errors.New("too many media sessions"))
	}
	ip, _ := s.s.TailscaleIPs()
	if !ip.IsValid() {
		return s.recErr(errors.New("tailnet is not ready"))
	}
	tail, err := s.s.ListenPacket("udp4", netip.AddrPortFrom(ip, 0).String())
	if err != nil {
		return s.recErr(err)
	}
	local, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		tail.Close()
		return s.recErr(err)
	}
	_ = local.SetReadBuffer(2 * 1024 * 1024)
	_ = local.SetWriteBuffer(2 * 1024 * 1024)
	b := &momoMediaBridge{owner: int(sd), local: local, tail: tail}
	id := int(momoMediaID.Add(1))
	momoMedia.items[id] = b
	value, _ := json.Marshal(map[string]any{"id": id, "local": local.LocalAddr().String(), "tailnet": tail.LocalAddr().String()})
	*out = C.CString(string(value))
	go b.pump(true)
	go b.pump(false)
	return 0
}

//export TsnetMoMoMediaConfigure
func TsnetMoMoMediaConfigure(sd C.int, id C.int, source *C.char, remote *C.char) C.int {
	s := getServer(sd)
	if s == nil || source == nil || remote == nil {
		return -1
	}
	momoMedia.Lock()
	b := momoMedia.items[int(id)]
	momoMedia.Unlock()
	if b == nil || b.owner != int(sd) {
		return s.recErr(errors.New("unknown media session"))
	}
	var parsedSources []netip.AddrPort
	for _, token := range strings.Split(C.GoString(source), ",") {
		if trimmed := strings.TrimSpace(token); trimmed != "" {
			src, err := netip.ParseAddrPort(trimmed)
			if err != nil {
				return s.recErr(errors.New("invalid media endpoint"))
			}
			parsedSources = append(parsedSources, src)
		}
	}
	dst, err := netip.ParseAddrPort(C.GoString(remote))
	if len(parsedSources) == 0 || err != nil {
		return s.recErr(errors.New("invalid media endpoint"))
	}
	return s.recErr(b.configureSources(parsedSources, dst))
}

//export TsnetMoMoMediaClose
func TsnetMoMoMediaClose(sd C.int, id C.int) C.int {
	momoMedia.Lock()
	b := momoMedia.items[int(id)]
	if b != nil && b.owner == int(sd) {
		delete(momoMedia.items, int(id))
	} else {
		b = nil
	}
	momoMedia.Unlock()
	if b != nil {
		b.close()
	}
	return 0
}

func closeMoMoMedia(sd C.int) {
	momoMedia.Lock()
	defer momoMedia.Unlock()
	for id, b := range momoMedia.items {
		if b.owner == int(sd) {
			delete(momoMedia.items, id)
			b.close()
		}
	}
}
