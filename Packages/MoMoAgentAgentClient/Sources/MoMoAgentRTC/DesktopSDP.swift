import Foundation

/// SDP candidate routing and sanitization for Remote Desktop WebRTC.
///
/// Supports BOTH:
/// 1. Legacy strict tailnet-only mode (`route(_:through:)`, `endpoint(_:)`), preserved for
///    backwards compatibility and isolated tailnet tests.
/// 2. UU-Remote-inspired multi-path ICE mode (`augmentWithBridge`, `allHostEndpoints`,
///    `tailnetEndpoint`): preserves real LAN IPv4 host, global IPv6, STUN srflx, and TURN relay
///    candidates (filtering Clash Fake-IP `198.18.0.0/15` and link-local noise) while ALSO
///    injecting the authenticated Tailnet UDP bridge candidate so libwebrtc ICE natively races
///    LAN (<5ms) + Direct P2P STUN/IPv6 (~45ms) + Tailnet fallback in parallel!
public enum DesktopSDP {
    /// Extracts the first IPv4 UDP host candidate (preferring real LAN over Clash Fake-IP / CGNAT).
    public static func endpoint(_ sdp: String) throws -> String {
        if let first = try allHostEndpoints(sdp).first {
            return first
        }
        throw DesktopRTCError.invalidSignal
    }

    /// Extracts ALL valid IPv4 UDP `typ host` endpoints from local SDP, ordered with loopback/LAN
    /// first and Clash Fake-IP (`198.18.0.0/15`) deprioritized/filtered so `momo_media.go` pins
    /// every real libwebrtc local socket without silent source-IP mismatch drops.
    public static func allHostEndpoints(_ sdp: String) throws -> [String] {
        guard sdp.utf8.count <= 131072 else { throw DesktopRTCError.invalidSignal }
        var preferred: [String] = []
        var fallback: [String] = []
        var seen = Set<String>()
        for line in sdp.components(separatedBy: .newlines) where line.hasPrefix("a=candidate:") {
            let fields = line.split(separator: " ")
            if fields.count >= 8, fields[1] == "1", fields[2].lowercased() == "udp",
               fields[6] == "typ", fields[7] == "host",
               let ip = parseIPv4(String(fields[4])), let port = UInt16(fields[5]), port > 0 {
                let ep = "\(fields[4]):\(port)"
                guard seen.insert(ep).inserted else { continue }
                if isClashFakeIP(ip) || isLinkLocalIPv4(ip) || isTailnetIPv4(ip) {
                    fallback.append(ep)
                } else {
                    preferred.append(ep)
                }
            }
        }
        // Only include Clash Fake-IP / link-local interfaces if no real IPv4 host exists.
        // Including unselected TUN sockets alongside the real LAN socket lets secondary ICE
        // STUN probes compete with the nominated media socket on the local UDP bridge.
        let combined = preferred.isEmpty ? fallback : preferred
        guard !combined.isEmpty else { throw DesktopRTCError.invalidSignal }
        return Array(combined.prefix(16))
    }

    /// Extracts the Tailscale (`100.64.0.0/10`) UDP candidate from a remote peer's SDP, if present.
    public static func tailnetEndpoint(_ sdp: String) -> String? {
        guard sdp.utf8.count <= 131072 else { return nil }
        for line in sdp.components(separatedBy: .newlines) where line.hasPrefix("a=candidate:") {
            let fields = line.split(separator: " ")
            if fields.count >= 8, fields[1] == "1", fields[2].lowercased() == "udp",
               let ip = parseIPv4(String(fields[4])), isTailnetIPv4(ip),
               let port = UInt16(fields[5]), port > 0 {
                return "\(fields[4]):\(port)"
            }
        }
        return nil
    }

    /// Validates that SDP contains only encrypted bundled video + data-channel sections.
    public static func validateMediaEnvelope(_ sdp: String) throws {
        let media = sdp.components(separatedBy: .newlines)
            .filter { $0.hasPrefix("m=") }
            .map { $0.split(separator: " ").first.map(String.init) ?? "" }
        guard sdp.utf8.count <= 131072,
              media == ["m=video", "m=application"],
              sdp.contains("a=fingerprint:sha-256 "),
              sdp.contains("a=group:BUNDLE "),
              sdp.contains("a=rtcp-mux") else {
            throw DesktopRTCError.invalidSignal
        }
    }

    /// Replaces all candidates with a single explicit UDP bridge endpoint (legacy strict mode).
    public static func route(_ sdp: String, through endpoint: String) throws -> String {
        let parts = endpoint.split(separator: ":")
        try validateMediaEnvelope(sdp)
        guard parts.count == 2, ipv4(String(parts[0])), let port = UInt16(parts[1]), port > 0 else {
            throw DesktopRTCError.invalidSignal
        }
        var result: [String] = [], inMedia = false
        func candidate() -> [String] { ["a=candidate:1 1 udp 2130706431 \(parts[0]) \(port) typ host", "a=end-of-candidates"] }
        for raw in sdp.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("a=candidate:") || line == "a=end-of-candidates" || line.hasPrefix("a=remote-candidates:") { continue }
            if line.hasPrefix("m=") {
                if inMedia { result += candidate() }; inMedia = true
            }
            if line.hasPrefix("c=IN IP4 ") { result.append("c=IN IP4 \(parts[0])") }
            else { result.append(line) }
        }
        if inMedia { result += candidate() }
        return result.joined(separator: "\r\n") + "\r\n"
    }

    /// Multi-path ICE augmentation: keeps real LAN host, global IPv6, STUN srflx, and TURN relay
    /// candidates (stripping Clash Fake-IP `198.18.0.0/15`, link-local `169.254.0.0/16`, and
    /// unroutable `100.64.0.0/10` raw candidates) and appends `bridgeEndpoint` (if provided) as an
    /// authenticated parallel ICE candidate.
    ///
    /// Priority design:
    /// - Real LAN / IPv6 host candidates keep libwebrtc's highest host priority (~2122260223),
    ///   so same-Wi-Fi LAN connects directly in <5ms bypassing tsnet/WireGuard.
    /// - STUN srflx candidates punch direct P2P across home-Wi-Fi <-> 5G (~45ms).
    /// - `bridgeEndpoint` (Tailnet UDP bridge) is injected with priority `1_850_000_000` (above
    ///   srflx relay fallback, below direct LAN) so it races simultaneously as an authenticated
    ///   fallback path when symmetric NAT blocks direct STUN P2P.
    public static func augmentWithBridge(_ sdp: String, bridgeEndpoint: String?) throws -> String {
        try validateMediaEnvelope(sdp)
        let bridgeParts: (String, UInt16)?
        if let bridgeEndpoint {
            let parts = bridgeEndpoint.split(separator: ":")
            guard parts.count == 2, ipv4(String(parts[0])), let port = UInt16(parts[1]), port > 0 else {
                throw DesktopRTCError.invalidSignal
            }
            bridgeParts = (String(parts[0]), port)
        } else {
            bridgeParts = nil
        }

        var result: [String] = []
        var inMedia = false
        func bridgeLines() -> [String] {
            var lines: [String] = []
            if let (ip, port) = bridgeParts {
                lines.append("a=candidate:momo-bridge 1 udp 1850000000 \(ip) \(port) typ host")
            }
            lines.append("a=end-of-candidates")
            return lines
        }

        for raw in sdp.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line == "a=end-of-candidates" || line.hasPrefix("a=remote-candidates:") {
                continue
            }
            if line.hasPrefix("m=") {
                if inMedia { result += bridgeLines() }
                inMedia = true
                result.append(line)
                continue
            }
            if line.hasPrefix("a=candidate:") {
                let fields = line.split(separator: " ")
                if fields.count >= 8 {
                    let ipStr = String(fields[4])
                    // Drop TCP candidates and unroutable fake-IP / link-local / raw tailnet candidates
                    // (tailnet traffic must enter via `momo-bridge`, never raw OS routing).
                    if fields[2].lowercased() != "udp" { continue }
                    if let ip = parseIPv4(ipStr) {
                        if isClashFakeIP(ip) || isLinkLocalIPv4(ip) || isLoopbackIPv4(ip) || isTailnetIPv4(ip) {
                            continue
                        }
                    } else if ipStr.lowercased().hasPrefix("fe80:") || ipStr == "::1" {
                        continue
                    }
                }
                result.append(line)
                continue
            }
            result.append(line)
        }
        if inMedia { result += bridgeLines() }
        return result.joined(separator: "\r\n") + "\r\n"
    }

    private static func ipv4(_ string: String) -> Bool {
        parseIPv4(string) != nil
    }

    private static func parseIPv4(_ string: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let bytes = string.split(separator: ".", omittingEmptySubsequences: false)
        guard bytes.count == 4,
              let a = UInt8(bytes[0]), let b = UInt8(bytes[1]),
              let c = UInt8(bytes[2]), let d = UInt8(bytes[3]) else { return nil }
        return (a, b, c, d)
    }

    /// Clash / Mihomo Enhanced-Mode Fake-IP range (`198.18.0.0/15`).
    private static func isClashFakeIP(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        ip.0 == 198 && (ip.1 == 18 || ip.1 == 19)
    }

    private static func isLinkLocalIPv4(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        ip.0 == 169 && ip.1 == 254
    }

    private static func isLoopbackIPv4(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        ip.0 == 127
    }

    /// Tailscale CGNAT range (`100.64.0.0/10`).
    private static func isTailnetIPv4(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        ip.0 == 100 && (ip.1 & 0xC0) == 64
    }
}

public enum DesktopRTCError: Error, LocalizedError, Sendable {
    case invalidSignal, closed, timeout, unavailable, remote(Int, String)
    public var errorDescription: String? {
        switch self {
        case .invalidSignal: String(localized: "电脑连接信息无效。")
        case .closed: String(localized: "电脑连接已断开。")
        case .timeout: String(localized: "连接电脑超时，请重试。")
        case .unavailable: String(localized: "视频通道尚未就绪。")
        case .remote(_, let text): text
        }
    }
}
