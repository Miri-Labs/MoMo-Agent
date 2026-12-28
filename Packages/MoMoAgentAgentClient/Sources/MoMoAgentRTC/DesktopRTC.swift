import Foundation
@preconcurrency import WebRTC

public struct DesktopControlPacket: Codable, Sendable {
    public let id: UUID
    public let operation: String
    public let body: Data
    public init(id: UUID = UUID(), operation: String, body: Data) { self.id = id; self.operation = operation; self.body = body }
}
private struct DesktopControlReply: Codable { let id: UUID; let status: Int; let body: Data }

public struct DesktopTransportTelemetry: Sendable, Equatable {
    public let routeLabel: String
    public let rttMs: Int?
    public let fps: Int?
    public let codec: String?
    public let resolutionLabel: String?

    public init(routeLabel: String, rttMs: Int?, fps: Int?, codec: String?, resolutionLabel: String? = nil) {
        self.routeLabel = routeLabel
        self.rttMs = rttMs
        self.fps = fps
        self.codec = codec
        self.resolutionLabel = resolutionLabel
    }

    public var compactBadge: String {
        var parts = [routeLabel]
        if let rttMs { parts.append("\(rttMs)ms") }
        if let resolutionLabel { parts.append(resolutionLabel) }
        if let fps, fps > 0 { parts.append("\(fps)fps") }
        if let codec { parts.append(codec) }
        return parts.joined(separator: " · ")
    }
}

/// Native WebRTC video + dual-channel control session for Remote Desktop.
///
/// Upgraded with UU-Remote-inspired low-latency techniques:
/// - Multi-path ICE with fast domestic + global STUN servers and 20ms connectivity-check pacing
///   (racing LAN host, IPv6, STUN P2P, and authenticated Tailnet bridge in parallel).
/// - HEVC (H.265) hardware codec preference with H.264 High fallback, 60fps / 12 Mbps adaptive cap,
///   and `maintainFramerate` degradation preference.
/// - Dual DataChannels: reliable ordered `"momo-desktop-v1"` for clicks/keys/lease RPCs, plus
///   unordered zero-retransmit `"momo-desktop-fast-v1"` for high-frequency `mouse_move`/`scroll`.
/// - 5-second grace period on transient ICE `.disconnected` so brief Wi-Fi/5G handoffs recover smoothly.
@MainActor public final class DesktopRTC: NSObject {
    public static let defaultSTUNServers: [String] = [
        "stun:stun.miwifi.com:3478",
        "stun:stun.qq.com:3478",
        "stun:stun.cloudflare.com:3478",
    ]

    public private(set) var videoTrack: RTCVideoTrack?
    public var onTrack: ((RTCVideoTrack) -> Void)?
    public var onClose: (() -> Void)?
    public var handleControl: ((DesktopControlPacket) async -> (Int, Data))?
    /// Synchronous fast-path callback for unordered fire-and-forget pointer/scroll payloads.
    public var handleFastInput: ((Data) -> Void)?
    public var controlReady: Bool { channel?.readyState == .open && !closed }
    public var fastInputReady: Bool { fastChannel?.readyState == .open && !closed }
    public let frames = DesktopVideoFrames()
    public private(set) var source: RTCVideoSource?
    public private(set) var capturer: RTCVideoCapturer?
    private var outgoingTrack: RTCVideoTrack?
    private var peer: RTCPeerConnection!
    private var channel: RTCDataChannel?
    private var fastChannel: RTCDataChannel?
    private var closed = false
    private let hasSTUN: Bool
    private var pending: [UUID: CheckedContinuation<Data, Error>] = [:]
    private var deadlines: [UUID: Task<Void, Never>] = [:]
    private var incoming: [DesktopControlPacket] = []
    private var inputWorker: Task<Void, Never>?
    private var disconnectGrace: Task<Void, Never>?
    private var appliedConnectedBWE = false

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let encoder = RTCDefaultVideoEncoderFactory()
        let supported = RTCDefaultVideoEncoderFactory.supportedCodecs()
        if let hevc = supported.first(where: { $0.name.uppercased() == "H265" || $0.name.uppercased() == "HEVC" }) {
            encoder.preferredCodec = hevc
        } else if let h264 = supported.first(where: { $0.name.uppercased() == "H264" }) {
            encoder.preferredCodec = h264
        }
        return RTCPeerConnectionFactory(encoderFactory: encoder, decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    public init(sending: Bool, iceServers: [String] = DesktopRTC.defaultSTUNServers) throws {
        self.hasSTUN = !iceServers.isEmpty
        super.init()
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.bundlePolicy = .maxBundle
        configuration.rtcpMuxPolicy = .require
        configuration.tcpCandidatePolicy = .disabled
        configuration.continualGatheringPolicy = .gatherContinually
        configuration.iceCandidatePoolSize = iceServers.isEmpty ? 0 : 2
        // 20ms ICE check pacing mirrors uu-remote-study's triggered-check hole-punching cadence (~50ms P2P).
        configuration.iceCheckMinInterval = NSNumber(value: 20)
        if !iceServers.isEmpty {
            configuration.iceServers = [RTCIceServer(urlStrings: iceServers)]
        }
        guard let created = Self.factory.peerConnection(
            with: configuration,
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
            delegate: self
        ) else { throw DesktopRTCError.unavailable }
        peer = created
        if sending {
            let source = Self.factory.videoSource(forScreenCast: true)
            self.source = source
            capturer = RTCVideoCapturer(delegate: source)
            outgoingTrack = Self.factory.videoTrack(with: source, trackId: "desktop")
        } else {
            let options = RTCRtpTransceiverInit()
            options.direction = .recvOnly
            guard let transceiver = peer.addTransceiver(of: .video, init: options) else { throw DesktopRTCError.unavailable }
            try configureVideo(transceiver)
            let channelOptions = RTCDataChannelConfiguration()
            channelOptions.isOrdered = true
            channel = peer.dataChannel(forLabel: "momo-desktop-v1", configuration: channelOptions)
            channel?.delegate = self

            let fastOptions = RTCDataChannelConfiguration()
            fastOptions.isOrdered = false
            fastOptions.maxRetransmits = 0
            fastChannel = peer.dataChannel(forLabel: "momo-desktop-fast-v1", configuration: fastOptions)
            fastChannel?.delegate = self
        }
    }

    private func configureVideo(_ transceiver: RTCRtpTransceiver) throws {
        let allCodecs = Self.factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo).codecs
        let hevc = allCodecs.filter { $0.mimeType.lowercased() == "video/h265" || $0.mimeType.lowercased() == "video/hevc" }
        let h264All = allCodecs.filter { $0.mimeType.lowercased() == "video/h264" }
        // Prefer H.264 High Profile (640c/6400) ahead of Constrained Baseline (42e0) for crisp desktop text.
        let h264High = h264All.filter { ($0.parameters["profile-level-id"] ?? "").lowercased().hasPrefix("64") }
        let h264Other = h264All.filter { !($0.parameters["profile-level-id"] ?? "").lowercased().hasPrefix("64") }
        let preferred = hevc + h264High + h264Other
        guard !preferred.isEmpty else { throw DesktopRTCError.remote(503, "Hardware video codec unavailable") }
        try transceiver.setCodecPreferences(preferred, error: ())
        applySenderEncodingParameters(to: transceiver)
    }

    /// Locks crisp 1:1 resolution (`maintainResolution`, `scaleResolutionDownBy = 1.0`), 30 fps desktop
    /// pacing, and a 1.2–12 Mbps BWE envelope so transient RTT jitter cannot trap libwebrtc in a
    /// low-bitrate 360p starvation loop.
    private func applySenderEncodingParameters(to transceiver: RTCRtpTransceiver? = nil) {
        guard !closed, outgoingTrack != nil else { return }
        let target = transceiver ?? peer.transceivers.first(where: { $0.mediaType == .video })
        if let target {
            let parameters = target.sender.parameters
            parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
            for encoding in parameters.encodings {
                encoding.minBitrateBps = NSNumber(value: 1_200_000)
                encoding.maxBitrateBps = NSNumber(value: 12_000_000)
                encoding.maxFramerate = NSNumber(value: 30)
                encoding.scaleResolutionDownBy = NSNumber(value: 1.0)
                encoding.networkPriority = .high
            }
            target.sender.parameters = parameters
        }
        _ = peer.setBweMinBitrateBps(
            NSNumber(value: 1_200_000),
            currentBitrateBps: NSNumber(value: 3_500_000),
            maxBitrateBps: NSNumber(value: 12_000_000)
        )
    }

    public func localDescription(answer: Bool = false) async throws -> String {
        let description: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            let callback: @Sendable (RTCSessionDescription?, Error?) -> Void = { value, error in
                if let value { continuation.resume(returning: value) } else { continuation.resume(throwing: error ?? DesktopRTCError.invalidSignal) }
            }
            let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            if answer { peer.answer(for: constraints, completionHandler: callback) } else { peer.offer(for: constraints, completionHandler: callback) }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            peer.setLocalDescription(description) { error in if let error { c.resume(throwing: error) } else { c.resume() } }
        }
        if answer {
            // Re-apply sender encoding limits & BWE floor AFTER setLocalDescription(answer),
            // because libwebrtc populates/normalizes sender encodings during SDP negotiation.
            applySenderEncodingParameters()
        }
        // Wait for local host candidates, plus a brief bounded window (<= 650ms) for STUN srflx
        // candidates when STUN is enabled so public P2P hole-punching works without slowing LAN connects.
        var hostSeenAt: ContinuousClock.Instant?
        for _ in 0..<120 {
            try Task.checkCancellation(); guard !closed else { throw DesktopRTCError.closed }
            if let sdp = peer.localDescription?.sdp, (try? DesktopSDP.endpoint(sdp)) != nil {
                if !hasSTUN { return sdp }
                if peer.iceGatheringState == .complete || sdp.contains(" typ srflx") {
                    // Give a tiny 40ms tail for any second STUN/IPv6 candidate, then ship immediately.
                    if hostSeenAt == nil { hostSeenAt = .now }
                    if peer.iceGatheringState == .complete || hostSeenAt!.duration(to: .now) >= .milliseconds(40) {
                        return sdp
                    }
                } else {
                    if hostSeenAt == nil { hostSeenAt = .now }
                    if hostSeenAt!.duration(to: .now) >= .milliseconds(650) {
                        return sdp
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        if let sdp = peer.localDescription?.sdp, (try? DesktopSDP.endpoint(sdp)) != nil {
            return sdp
        }
        throw DesktopRTCError.timeout
    }

    public func remoteDescription(_ sdp: String, answer: Bool) async throws {
        guard !closed else { throw DesktopRTCError.closed }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            peer.setRemoteDescription(RTCSessionDescription(type: answer ? .answer : .offer, sdp: sdp)) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
        if !answer, let outgoingTrack {
            guard let transceiver = peer.transceivers.first(where: { $0.mediaType == .video }) else { throw DesktopRTCError.invalidSignal }
            transceiver.sender.track = outgoingTrack
            transceiver.sender.streamIds = ["desktop"]
            var directionError: NSError?
            transceiver.setDirection(.sendOnly, error: &directionError)
            if let directionError { throw directionError }
            try configureVideo(transceiver)
        }
    }

    public func waitForControl(timeout: Duration = .seconds(12)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation(); guard !closed else { throw DesktopRTCError.closed }
            if controlReady { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw DesktopRTCError.timeout
    }

    /// Fires a high-frequency pointer/scroll payload over the unordered, zero-retransmit channel
    /// with zero ACK round-trip wait. Returns false only if no channel is ready or backpressured.
    @discardableResult
    public func sendFastInput(_ body: Data) -> Bool {
        guard !closed, body.count <= 4096 else { return false }
        if let fastChannel, fastChannel.readyState == .open, fastChannel.bufferedAmount < 16384 {
            return fastChannel.sendData(RTCDataBuffer(data: body, isBinary: false))
        }
        return false
    }

    public func request(_ operation: String, body: Data = Data("{}".utf8)) async throws -> Data {
        let packet = DesktopControlPacket(operation: operation, body: body)
        let data = try JSONEncoder().encode(packet)
        guard controlReady, data.count <= 32768, pending.count < 32, let channel, channel.bufferedAmount < 65536 else { throw DesktopRTCError.unavailable }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending[packet.id] = continuation
                deadlines[packet.id] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    self?.finish(packet.id, result: .failure(DesktopRTCError.timeout))
                }
                if !channel.sendData(RTCDataBuffer(data: data, isBinary: false)) { finish(packet.id, result: .failure(DesktopRTCError.closed)) }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.finish(packet.id, result: .failure(CancellationError())) } }
    }

    private func finish(_ id: UUID, result: Result<Data, Error>) {
        deadlines.removeValue(forKey: id)?.cancel(); pending.removeValue(forKey: id)?.resume(with: result)
    }

    private func receive(_ data: Data, from sourceChannel: RTCDataChannel) {
        if sourceChannel.label == "momo-desktop-fast-v1" {
            if fastChannel == nil, !closed { fastChannel = sourceChannel }
            guard !closed, fastChannel === sourceChannel, data.count <= 4096 else { return }
            handleFastInput?(data)
            return
        }
        if channel == nil, !closed, sourceChannel.label == "momo-desktop-v1" {
            channel = sourceChannel
        }
        guard !closed, channel === sourceChannel, data.count <= 32768 else { close(); return }
        if let handler = handleControl {
            guard let packet = try? JSONDecoder().decode(DesktopControlPacket.self, from: data), incoming.count < 128 else { close(); return }
            incoming.append(packet)
            guard inputWorker == nil else { return }
            inputWorker = Task { [weak self] in
                guard let self else { return }
                defer { self.inputWorker = nil }
                while !self.incoming.isEmpty, !self.closed, !Task.isCancelled {
                    let request = self.incoming.removeFirst()
                    let (status, result) = await handler(request)
                    guard !self.closed, result.count <= 20000,
                          let encoded = try? JSONEncoder().encode(DesktopControlReply(id: request.id, status: status, body: result)),
                          self.channel?.sendData(RTCDataBuffer(data: encoded, isBinary: false)) == true else { self.close(); return }
                }
            }
        } else if let reply = try? JSONDecoder().decode(DesktopControlReply.self, from: data) {
            if reply.status == 200 { finish(reply.id, result: .success(reply.body)) }
            else {
                let error = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any]
                let message = (error?["error"] as? [String: Any])?["message"] as? String ?? String(localized: "电脑操作未完成。")
                finish(reply.id, result: .failure(DesktopRTCError.remote(reply.status, message)))
            }
        } else { close() }
    }

    public func statistics() async -> [String: String] {
        guard !closed else { return [:] }
        return await withCheckedContinuation { c in
            peer.statistics { report in
                var result: [String: String] = [:]
                for item in report.statistics.values where ["inbound-rtp", "outbound-rtp", "codec", "media-source"].contains(item.type) {
                    for key in ["frames", "framesDecoded", "framesEncoded", "framesDropped", "bytesSent", "bytesReceived", "mimeType", "frameWidth", "frameHeight", "framesPerSecond", "qualityLimitationReason", "targetBitrate", "encoderImplementation", "decoderImplementation", "powerEfficientEncoder", "powerEfficientDecoder", "totalEncodeTime"] {
                        if let v = item.values[key] { result[item.type + "." + key] = String(describing: v) }
                    }
                }
                if let transport = report.statistics.values.first(where: { $0.type == "transport" && $0.values["selectedCandidatePairId"] != nil }),
                   let pairID = transport.values["selectedCandidatePairId"] as? String,
                   let pair = report.statistics[pairID] {
                    if let rtt = pair.values["currentRoundTripTime"] as? NSNumber {
                        result["pair.rttMs"] = String(Int((rtt.doubleValue * 1000.0).rounded()))
                    }
                    if let remoteID = pair.values["remoteCandidateId"] as? String,
                       let remote = report.statistics[remoteID] {
                        if let ip = remote.values["address"] as? String ?? remote.values["ip"] as? String {
                            result["pair.remoteIP"] = ip
                        }
                        if let ctype = remote.values["candidateType"] as? String {
                            result["pair.remoteType"] = ctype
                        }
                    }
                    if let localID = pair.values["localCandidateId"] as? String,
                       let local = report.statistics[localID],
                       let ctype = local.values["candidateType"] as? String {
                        result["pair.localType"] = ctype
                    }
                }
                c.resume(returning: result)
            }
        }
    }

    public func telemetry() async -> DesktopTransportTelemetry {
        let stats = await statistics()
        let remoteIP = stats["pair.remoteIP"] ?? ""
        let remoteType = stats["pair.remoteType"] ?? ""
        let localType = stats["pair.localType"] ?? ""
        let routeLabel: String
        if remoteIP == "127.0.0.1" || remoteIP.hasPrefix("100.") {
            routeLabel = "Tailnet"
        } else if remoteType == "relay" || localType == "relay" {
            routeLabel = "Relay"
        } else if remoteType == "srflx" || localType == "srflx" || remoteType == "prflx" || localType == "prflx" {
            routeLabel = "P2P"
        } else if remoteType == "host" && !remoteIP.isEmpty {
            routeLabel = "LAN"
        } else {
            routeLabel = "WebRTC"
        }
        let rttMs = stats["pair.rttMs"].flatMap(Int.init)
        let fps = (stats["inbound-rtp.framesPerSecond"] ?? stats["outbound-rtp.framesPerSecond"]).flatMap { Double($0) }.map { Int($0.rounded()) }
        let width = (stats["inbound-rtp.frameWidth"] ?? stats["outbound-rtp.frameWidth"]).flatMap(Int.init)
        let height = (stats["inbound-rtp.frameHeight"] ?? stats["outbound-rtp.frameHeight"]).flatMap(Int.init)
        let resolutionLabel: String? = if let width, let height, width > 0, height > 0 { "\(min(width, height))p" } else { nil }
        let rawMime = (stats["codec.mimeType"] ?? "").lowercased()
        let codec: String? = rawMime.contains("265") || rawMime.contains("hevc") ? "HEVC" : (rawMime.contains("264") ? "H.264" : nil)
        return DesktopTransportTelemetry(routeLabel: routeLabel, rttMs: rttMs, fps: fps, codec: codec, resolutionLabel: resolutionLabel)
    }

    public func close() {
        guard !closed else { return }; closed = true
        disconnectGrace?.cancel(); disconnectGrace = nil
        inputWorker?.cancel(); incoming.removeAll()
        for id in Array(pending.keys) { finish(id, result: .failure(DesktopRTCError.closed)) }
        videoTrack?.remove(frames); videoTrack = nil
        fastChannel?.delegate = nil; fastChannel?.close(); fastChannel = nil
        channel?.delegate = nil; channel?.close(); channel = nil
        peer?.delegate = nil; peer?.close()
        source = nil; capturer = nil; outgoingTrack = nil
        handleFastInput = nil
        onClose?(); onClose = nil
    }
}

public final class DesktopVideoFrames: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var value: (count: Int, size: CGSize, time: TimeInterval) = (0, .zero, 0)
    public func snapshot() -> (count: Int, size: CGSize, time: TimeInterval) { lock.withLock { value } }
    public func setSize(_ size: CGSize) {}
    public func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.withLock { value = (value.count + 1, CGSize(width: Int(frame.width), height: Int(frame.height)), ProcessInfo.processInfo.systemUptime) }
    }
}

extension DesktopRTC: RTCDataChannelDelegate {
    nonisolated public func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        let isPrimary = dataChannel.label == "momo-desktop-v1"
        if isPrimary && dataChannel.readyState == .closed {
            Task { @MainActor [weak self] in self?.close() }
        }
    }
    nonisolated public func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let data = buffer.data
        Task { @MainActor [weak self] in self?.receive(data, from: dataChannel) }
    }
}

extension DesktopRTC: RTCPeerConnectionDelegate {
    nonisolated public func peerConnection(_ p: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated public func peerConnection(_ p: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated public func peerConnection(_ p: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated public func peerConnectionShouldNegotiate(_ p: RTCPeerConnection) {}
    nonisolated public func peerConnection(_ p: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    nonisolated public func peerConnection(_ p: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated public func peerConnection(_ p: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated public func peerConnection(_ p: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            switch newState {
            case .connected, .completed:
                self.disconnectGrace?.cancel()
                self.disconnectGrace = nil
                if !self.appliedConnectedBWE {
                    self.appliedConnectedBWE = true
                    self.applySenderEncodingParameters()
                }
            case .disconnected:
                guard self.disconnectGrace == nil else { return }
                self.disconnectGrace = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    self?.close()
                }
            case .failed, .closed:
                self.close()
            default:
                break
            }
        }
    }
    nonisolated public func peerConnection(_ p: RTCPeerConnection, didOpen channel: RTCDataChannel) {
        guard channel.label == "momo-desktop-v1" || channel.label == "momo-desktop-fast-v1" else {
            channel.close()
            return
        }
        channel.delegate = self
        Task { @MainActor [weak self] in
            guard let self, !self.closed else {
                channel.delegate = nil
                channel.close()
                return
            }
            if channel.label == "momo-desktop-fast-v1" {
                guard self.fastChannel == nil || self.fastChannel === channel else {
                    channel.delegate = nil; channel.close(); return
                }
                self.fastChannel = channel
            } else {
                guard self.channel == nil || self.channel === channel else {
                    channel.delegate = nil; channel.close(); return
                }
                self.channel = channel
            }
        }
    }
    nonisolated public func peerConnection(_ p: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        guard let track = rtpReceiver.track as? RTCVideoTrack else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            self.videoTrack = track; track.add(self.frames); self.onTrack?(track)
        }
    }
}
