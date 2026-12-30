#if os(iOS) || os(macOS)
import Foundation
import MoMoRecording

public enum VoiceLinkError: Error, Equatable {
    case unreachable, busy, connectionLost, microphoneStopped
}

/// One conversation: from the wake until either side ends it, sends the live microphone to the
/// voice desk and plays what it says.
@MainActor public final class VoiceLinkCall {
    /// Opens a TCP connection and hands over its descriptor.
    public typealias Dial = @Sendable (_ host: String, _ port: UInt16) async throws -> Int32

    /// How the desk ended the conversation.
    public struct Ending: Equatable, Sendable {
        public let reason: String
        /// False when the desk already said goodbye in words.
        public let wantsChime: Bool
    }

    struct Limits {
        var answer: Duration = .seconds(8)
        /// The desk sends something at least once a second.
        var silentLink: TimeInterval = 10
        /// Capture left the headset, for example because another app started playing.
        var silentMicrophone: TimeInterval = 3
    }

    private struct Ready: Decodable { let rate: Double }
    private struct Control: Decodable { let `do`: String; let volume: Float? }
    private struct End: Decodable { let reason: String; let chime: Bool? }

    private let configuration: VoiceLinkConfiguration
    private let player: any VoiceLinkPlaying
    private let dial: Dial
    private let limits: Limits
    /// Subscribed on creation, so what is said before the desk answers is kept.
    private let microphone: AsyncStream<LiveAudioFrame>
    private var heardDesk = ProcessInfo.processInfo.systemUptime
    private var heardMicrophone = ProcessInfo.processInfo.systemUptime
    private var failure: VoiceLinkError?
    private let began = ProcessInfo.processInfo.systemUptime
    /// Seconds from the wake until the desk was ready to talk; nil before that.
    public private(set) var answeredAfter: TimeInterval?

    public convenience init(hub: LiveAudioHub, configuration: VoiceLinkConfiguration,
                            player: any VoiceLinkPlaying, dial: @escaping Dial) {
        self.init(hub: hub, configuration: configuration, player: player, limits: Limits(), dial: dial)
    }

    init(hub: LiveAudioHub, configuration: VoiceLinkConfiguration, player: any VoiceLinkPlaying,
         limits: Limits, dial: @escaping Dial) {
        self.configuration = configuration
        self.player = player
        self.limits = limits
        self.dial = dial
        // Twice the time the desk has to answer.
        microphone = hub.frames(buffering: 800)
    }

    /// Returns once the desk's last words were heard.
    public func run() async throws -> Ending {
        let connection = try await connect()
        defer {
            connection.close()
            player.close()
        }
        connection.send(VoiceLinkMessage(kind: "H", payload: try JSONEncoder().encode(["token": configuration.token])))
        heardDesk = ProcessInfo.processInfo.systemUptime
        heardMicrophone = heardDesk
        let sending = Task { [microphone] in
            for await frame in microphone {
                heardMicrophone = ProcessInfo.processInfo.systemUptime
                connection.send(VoiceLinkMessage(kind: "A", payload: Self.pcm(frame.samples)))
            }
        }
        let watching = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                let now = ProcessInfo.processInfo.systemUptime
                if now - heardDesk > limits.silentLink { failure = .connectionLost }
                else if now - heardMicrophone > limits.silentMicrophone { failure = .microphoneStopped }
                if failure != nil { return connection.close() }
            }
        }
        defer {
            sending.cancel()
            watching.cancel()
        }
        for await message in connection.messages {
            heardDesk = ProcessInfo.processInfo.systemUptime
            switch message.kind {
            case "R":
                answeredAfter = heardDesk - began
                try player.start(sampleRate: JSONDecoder().decode(Ready.self, from: message.payload).rate)
            case "A": player.play(message.payload)
            case "C": control(try JSONDecoder().decode(Control.self, from: message.payload))
            case "E":
                let end = try JSONDecoder().decode(End.self, from: message.payload)
                if end.reason == "busy" { throw VoiceLinkError.busy }
                sending.cancel()
                watching.cancel()
                try? await Task.sleep(for: .seconds(player.remaining))
                return Ending(reason: end.reason, wantsChime: end.chime ?? true)
            default: break
            }
        }
        try Task.checkCancellation()
        throw failure ?? .connectionLost
    }

    private func control(_ control: Control) {
        switch control.do {
        case "volume": player.setVolume(control.volume ?? 1)
        case "pause": player.pause()
        case "resume": player.resume()
        case "stop": player.stop()
        default: break
        }
    }

    private func connect() async throws -> VoiceLinkConnection {
        guard let descriptor = await Self.descriptor(from: dial, to: configuration, within: limits.answer) else {
            throw VoiceLinkError.unreachable
        }
        return VoiceLinkConnection(descriptor: descriptor)
    }

    /// The dial itself has no time limit; a connection that comes too late is closed.
    static func descriptor(from dial: @escaping Dial, to configuration: VoiceLinkConfiguration,
                           within limit: Duration) async -> Int32? {
        let dialing = Task { try await dial(configuration.host, configuration.port) }
        let pair = AsyncStream<Int32?>.makeStream()
        Task {
            let descriptor = try? await dialing.value
            if case .terminated = pair.continuation.yield(descriptor), let descriptor { Darwin.close(descriptor) }
        }
        let timeout = Task {
            try await Task.sleep(for: limit)
            pair.continuation.finish()
        }
        defer { timeout.cancel() }
        for await descriptor in pair.stream {
            pair.continuation.finish()
            return descriptor
        }
        return nil
    }

    nonisolated static func pcm(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            withUnsafeBytes(of: Int16(max(-1, min(1, sample)) * 32_767).littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }
}
#endif
