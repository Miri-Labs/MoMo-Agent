import Foundation
@main struct SDPCheck {
    static func main() throws {
        let sdp = "v=0\r\na=group:BUNDLE 0 1\r\na=fingerprint:sha-256 fixture\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\nc=IN IP4 192.168.1.2\r\na=rtcp-mux\r\na=candidate:1 1 udp 1 192.168.1.2 12345 typ host\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=candidate:2 1 udp 2 10.0.0.1 4567 typ host\r\n"
        let routed = try DesktopSDP.route(sdp, through: "100.64.0.2:2000")
        let endpoint = try DesktopSDP.endpoint(routed)
        precondition(endpoint == "100.64.0.2:2000")
        precondition(!routed.contains("192.168.") && !routed.contains("10.0.0.1"))
        precondition(routed.components(separatedBy: "a=candidate:").count == 3)
        for invalid in [sdp + "m=audio 9 UDP/TLS/RTP/SAVPF 96\r\n", String(repeating: "a", count: 131073), sdp.replacingOccurrences(of:"a=rtcp-mux",with:""), sdp.replacingOccurrences(of:"a=group:BUNDLE",with:"a=group:OTHER")] {
            do { _ = try DesktopSDP.route(invalid, through:"100.64.0.2:2000"); fatalError("invalid offer accepted") } catch {}
        }
        for endpoint in ["example.com:443", "127.0.0.1:0", "999.1.1.1:1", "127.0.0.1:65536"] {
            do { _ = try DesktopSDP.route(sdp, through:endpoint); fatalError("bad endpoint accepted") } catch {}
        }

        // Verify UU-style multi-path ICE augmentation: keeps LAN + STUN srflx, strips Clash Fake-IP / link-local / raw tailnet, injects bridge.
        let multi = """
        v=0\r
        a=group:BUNDLE 0 1\r
        a=fingerprint:sha-256 fixture\r
        m=video 9 UDP/TLS/RTP/SAVPF 96\r
        c=IN IP4 192.168.1.2\r
        a=rtcp-mux\r
        a=candidate:1 1 udp 2122260223 198.18.0.1 50001 typ host\r
        a=candidate:2 1 udp 2122194687 192.168.1.2 50002 typ host\r
        a=candidate:3 1 udp 2122129151 169.254.1.9 50003 typ host\r
        a=candidate:4 1 udp 2122063615 100.64.0.5 50004 typ host\r
        a=candidate:5 1 udp 1686052607 110.228.186.81 50002 typ srflx raddr 192.168.1.2 rport 50002\r
        m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r
        a=candidate:6 1 udp 2122194687 192.168.1.2 50002 typ host\r
        """
        let hosts = try DesktopSDP.allHostEndpoints(multi)
        precondition(hosts == ["192.168.1.2:50002"], "Real LAN must exclude Clash Fake-IP / link-local / raw tailnet: got \(hosts)")
        let augmented = try DesktopSDP.augmentWithBridge(multi, bridgeEndpoint: "100.64.0.9:43210")
        precondition(augmented.contains("192.168.1.2 50002 typ host"), "LAN candidate preserved")
        precondition(augmented.contains("110.228.186.81 50002 typ srflx"), "STUN srflx candidate preserved")
        precondition(!augmented.contains("198.18.0.1"), "Clash Fake-IP stripped")
        precondition(!augmented.contains("169.254.1.9"), "Link-local stripped")
        precondition(!augmented.contains("100.64.0.5"), "Raw unbridged tailnet stripped")
        precondition(DesktopSDP.tailnetEndpoint(augmented) == "100.64.0.9:43210", "Bridge tailnet candidate injected")
        print("PASS SDP candidate isolation, multi-path ICE augmentation, size, media and endpoint validation")
    }
}
