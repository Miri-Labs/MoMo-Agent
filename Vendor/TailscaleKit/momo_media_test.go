package main

import (
	"net"
	"net/netip"
	"testing"
	"time"
)

func udpFixture(t *testing.T) *net.UDPConn {
	t.Helper()
	c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}
func TestMediaRouteValidation(t *testing.T) {
	b := &momoMediaBridge{}
	source := netip.MustParseAddrPort("127.0.0.1:9000")
	good := netip.MustParseAddrPort("100.64.0.1:9001")
	for _, remote := range []string{"8.8.8.8:53", "192.168.0.1:123", "100.63.0.1:123", "100.128.0.1:123", "100.64.0.1:0", "[fd00::1]:123"} {
		if b.configure(source, netip.MustParseAddrPort(remote)) == nil {
			t.Fatalf("accepted %s", remote)
		}
	}
	if b.configure(netip.MustParseAddrPort("8.8.8.8:99"), good) == nil {
		t.Fatal("accepted nonlocal source")
	}
	if err := b.configure(source, good); err != nil {
		t.Fatal(err)
	}
	if err := b.configure(source, good); err != nil {
		t.Fatal(err)
	}
	if b.configure(source, netip.MustParseAddrPort("100.64.0.2:9001")) == nil {
		t.Fatal("route changed")
	}
}
func TestMediaPumpPinsBothEndpointsAndCloses(t *testing.T) {
	source, remote, intruder := udpFixture(t), udpFixture(t), udpFixture(t)
	b := &momoMediaBridge{local: udpFixture(t), tail: udpFixture(t), source: source.LocalAddr().(*net.UDPAddr).AddrPort(), remote: remote.LocalAddr().(*net.UDPAddr).AddrPort()}
	done := make(chan bool, 2)
	go func() { b.pump(true); done <- true }()
	go func() { b.pump(false); done <- true }()
	payload := []byte("encrypted-datagram-fixture")
	receive := func(c *net.UDPConn, want bool) {
		t.Helper()
		c.SetReadDeadline(time.Now().Add(80 * time.Millisecond))
		buf := make([]byte, 100)
		n, _, err := c.ReadFrom(buf)
		if want {
			if err != nil || string(buf[:n]) != string(payload) {
				t.Fatalf("receive: %d %v", n, err)
			}
		} else if err == nil {
			t.Fatal("unexpected forwarded datagram")
		}
	}
	intruder.WriteTo(payload, b.local.LocalAddr())
	receive(remote, false)
	source.WriteTo(payload, b.local.LocalAddr())
	receive(remote, true)
	intruder.WriteTo(payload, b.tail.LocalAddr())
	receive(source, false)
	remote.WriteTo(payload, b.tail.LocalAddr())
	receive(source, true)
	b.close()
	b.close()
	for i := 0; i < 2; i++ {
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Fatal("pump leaked on close")
		}
	}
}

func TestMediaPumpAcceptsMultiplePinnedSourcesAndLearnsActiveReplyPort(t *testing.T) {
	cand1, cand2, remote, intruder := udpFixture(t), udpFixture(t), udpFixture(t), udpFixture(t)
	s1 := cand1.LocalAddr().(*net.UDPAddr).AddrPort()
	s2 := cand2.LocalAddr().(*net.UDPAddr).AddrPort()
	r := remote.LocalAddr().(*net.UDPAddr).AddrPort()
	b := &momoMediaBridge{
		local:          udpFixture(t),
		tail:           udpFixture(t),
		source:         s1,
		allowedSources: map[netip.AddrPort]struct{}{s1: {}, s2: {}},
		remote:         r,
		remoteUDP:      net.UDPAddrFromAddrPort(r),
		configured:     true,
	}
	done := make(chan bool, 2)
	go func() { b.pump(true); done <- true }()
	go func() { b.pump(false); done <- true }()
	payload := []byte("multi-source-stun-binding")

	// Intruder port is still blocked.
	intruder.WriteTo(payload, b.local.LocalAddr())
	remote.SetReadDeadline(time.Now().Add(60 * time.Millisecond))
	buf := make([]byte, 64)
	if _, _, err := remote.ReadFrom(buf); err == nil {
		t.Fatal("intruder packet was forwarded")
	}

	// Second pinned candidate sends -> forwarded AND promoted as active return target.
	cand2.WriteTo(payload, b.local.LocalAddr())
	remote.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
	n, _, err := remote.ReadFrom(buf)
	if err != nil || string(buf[:n]) != string(payload) {
		t.Fatalf("cand2 forward failed: %d %v", n, err)
	}

	// Reply from remote goes to cand2 (the active verified local candidate).
	reply := []byte("remote-reply")
	remote.WriteTo(reply, b.tail.LocalAddr())
	cand2.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
	n, _, err = cand2.ReadFrom(buf)
	if err != nil || string(buf[:n]) != string(reply) {
		t.Fatalf("reply did not reach active candidate cand2: %d %v", n, err)
	}
	b.close()
	for i := 0; i < 2; i++ {
		<-done
	}
}

func TestMediaPumpIgnoresSecondarySTUNHijackWhilePrimaryActive(t *testing.T) {
	cand1, cand2, remote := udpFixture(t), udpFixture(t), udpFixture(t)
	s1 := cand1.LocalAddr().(*net.UDPAddr).AddrPort()
	s2 := cand2.LocalAddr().(*net.UDPAddr).AddrPort()
	r := remote.LocalAddr().(*net.UDPAddr).AddrPort()
	b := &momoMediaBridge{
		local:          udpFixture(t),
		tail:           udpFixture(t),
		source:         s1,
		allowedSources: map[netip.AddrPort]struct{}{s1: {}, s2: {}},
		remote:         r,
		remoteUDP:      net.UDPAddrFromAddrPort(r),
		configured:     true,
	}
	done := make(chan bool, 2)
	go func() { b.pump(true); done <- true }()
	go func() { b.pump(false); done <- true }()
	buf := make([]byte, 64)

	// 1. Primary socket sends an SRTP packet (RFC 7983 first byte 0x80) -> locks active socket.
	srtp := []byte{0x80, 0x60, 0x00, 0x01, 'o', 'k'}
	cand1.WriteTo(srtp, b.local.LocalAddr())
	remote.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
	n, _, err := remote.ReadFrom(buf)
	if err != nil || n != len(srtp) {
		t.Fatalf("primary srtp forward failed: %d %v", n, err)
	}

	// 2. Secondary socket sends a background STUN Binding Request (first byte 0x00).
	// Must be ignored and MUST NOT hijack return routing away from cand1.
	stun := []byte{0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xa4, 0x42}
	cand2.WriteTo(stun, b.local.LocalAddr())
	remote.SetReadDeadline(time.Now().Add(80 * time.Millisecond))
	if _, _, err := remote.ReadFrom(buf); err == nil {
		t.Fatal("secondary STUN probe should not forward while primary socket is active")
	}

	// 3. Return video packet from remote MUST still reach cand1 (not cand2).
	videoReply := []byte{0x80, 0x60, 0x00, 0x02, 'v', 'i', 'd'}
	remote.WriteTo(videoReply, b.tail.LocalAddr())
	cand1.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
	n, _, err = cand1.ReadFrom(buf)
	if err != nil || n != len(videoReply) {
		t.Fatalf("reply did not reach active primary cand1: %d %v", n, err)
	}

	// 4. Genuine ICE failover: cand2 sends DTLS/SRTP media (first byte 0x16) -> cleanly promotes cand2.
	failoverDTLS := []byte{0x16, 0xfe, 0xfd, 0x00, 'f', 'o'}
	cand2.WriteTo(failoverDTLS, b.local.LocalAddr())
	remote.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
	n, _, err = remote.ReadFrom(buf)
	if err != nil || n != len(failoverDTLS) {
		t.Fatalf("cand2 media failover forward failed: %d %v", n, err)
	}
	remote.WriteTo(videoReply, b.tail.LocalAddr())
	cand2.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
	n, _, err = cand2.ReadFrom(buf)
	if err != nil || n != len(videoReply) {
		t.Fatalf("reply did not follow failover to cand2: %d %v", n, err)
	}

	b.close()
	for i := 0; i < 2; i++ {
		<-done
	}
}
