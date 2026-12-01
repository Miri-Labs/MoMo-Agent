import Foundation
import TailscaleKit
import MoMoAgentRTC

/// One native peer's datagram route. Closing desktop never closes the chat node.
/// Upgraded to avoid redundant status polling when the node is already running, to pin ALL
/// local libwebrtc host candidates (fixing multi-interface silent packet drops), and to support
/// multi-path ICE (LAN + IPv6 + STUN P2P + Tailnet bridge in parallel).
@MainActor final class DesktopMediaRoute {
    let node: TailscaleNode
    let route: TailscaleNode.MediaRoute
    private var closed = false
    private init(node: TailscaleNode, route: TailscaleNode.MediaRoute) { self.node = node; self.route = route }

    static func open(_ tailnet: EmbeddedTailnet) async throws -> DesktopMediaRoute {
        if tailnet.state != "Running" || tailnet.node == nil {
            try await tailnet.start()
            if tailnet.state != "Running" {
                await tailnet.refreshStatus()
            }
        }
        guard tailnet.state == "Running", let node = tailnet.node else { throw TailnetError.unavailable }
        let route = try await node.openMediaRoute()
        guard tailnet.node === node, !Task.isCancelled else { try? await node.closeMediaRoute(route); throw CancellationError() }
        return DesktopMediaRoute(node: node, route: route)
    }

    /// Attempts to open a Tailnet bridge route without failing or stalling the session when
    /// Tailscale is not active (e.g. Relay-paired or direct-HTTPS devices can still connect
    /// immediately via LAN / IPv6 / STUN P2P).
    static func openIfAvailable(_ tailnet: EmbeddedTailnet) async -> DesktopMediaRoute? {
        guard tailnet.state == "Running" || tailnet.node != nil else { return nil }
        return try? await open(tailnet)
    }

    /// Augments local SDP with the authenticated Tailnet UDP bridge candidate alongside real
    /// LAN/IPv6/STUN candidates so WebRTC ICE races direct LAN/P2P against Tailnet automatically.
    func advertised(_ sdp: String) throws -> String {
        try DesktopSDP.augmentWithBridge(sdp, bridgeEndpoint: route.tailnet)
    }

    /// Rewrites remote SDP to inject our local `127.0.0.1` UDP bridge candidate while keeping
    /// the peer's real LAN/IPv6/STUN candidates for direct P2P racing.
    func received(_ sdp: String) throws -> String {
        let hasRemoteTailnet = DesktopSDP.tailnetEndpoint(sdp) != nil
        return try DesktopSDP.augmentWithBridge(sdp, bridgeEndpoint: hasRemoteTailnet ? route.local : nil)
    }

    /// Pins ALL local libwebrtc host candidate endpoints to the remote peer's Tailnet bridge endpoint.
    func bind(local: String, remote: String) async throws {
        guard !closed else { throw DesktopRTCError.closed }
        guard let remoteTailnet = DesktopSDP.tailnetEndpoint(remote) else { return }
        let localSources = try DesktopSDP.allHostEndpoints(local).joined(separator: ",")
        try await node.configureMediaRoute(route, source: localSources, remote: remoteTailnet)
    }

    func close() async {
        guard !closed else { return }; closed = true
        try? await node.closeMediaRoute(route)
    }
}
