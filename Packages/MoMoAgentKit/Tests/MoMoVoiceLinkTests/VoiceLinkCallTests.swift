import Foundation
import Testing
@testable import MoMoRecording
@testable import MoMoVoiceLink

@MainActor private final class FakePlayer: VoiceLinkPlaying {
    var events: [String] = []
    var remaining: TimeInterval = 0
    func start(sampleRate: Double) throws { events.append("start \(Int(sampleRate))") }
    func play(_ pcm: Data) { events.append("play \(pcm.count)") }
    func setVolume(_ volume: Float) { events.append("volume \(volume)") }
    func pause() { events.append("pause") }
    func resume() { events.append("resume") }
    func stop() { events.append("stop") }
    func close() { events.append("close") }
}

/// The desk's end of a socket pair, on the same framing.
@MainActor private final class Desk {
    let connection: VoiceLinkConnection
    nonisolated let phoneEnd: Int32

    init() {
        var ends: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        phoneEnd = ends[1]
        connection = VoiceLinkConnection(descriptor: ends[0])
    }

    func send(_ kind: Character, _ payload: String = "") {
        connection.send(VoiceLinkMessage(kind: kind, payload: Data(payload.utf8)))
    }

    func next() async -> VoiceLinkMessage? {
        for await message in connection.messages { return message }
        return nil
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct VoiceLinkCallTests {
    private let hub = LiveAudioHub()
    private let player = FakePlayer()
    private let configuration = VoiceLinkConfiguration(host: "desk", port: 1, token: "secret")

    private func call(_ limits: VoiceLinkCall.Limits = .init(), dial: @escaping VoiceLinkCall.Dial) -> VoiceLinkCall {
        VoiceLinkCall(hub: hub, configuration: configuration, player: player, limits: limits, dial: dial)
    }

    private func speak() { hub.publish([Float](repeating: 0.5, count: LiveAudioFrame.length), uptime: 0) }

    @Test func aConversationKeepsEarlySpeechAndFollowsTheDesk() async throws {
        let desk = Desk()
        let call = call { _, _ in desk.phoneEnd }
        speak() // before anything is connected
        let run = Task { try await call.run() }

        let hello = await desk.next()
        #expect(hello?.kind == "H")
        #expect(try JSONDecoder().decode([String: String].self, from: #require(hello).payload) == ["token": "secret"])
        let audio = await desk.next()
        #expect(audio?.kind == "A" && audio?.payload.count == LiveAudioFrame.length * 2)
        #expect(audio?.payload.prefix(2) == Data([0xFF, 0x3F]))

        desk.send("R", #"{"rate": 32000}"#)
        desk.send("P")
        desk.send("A", "1234")
        desk.send("C", #"{"do": "volume", "volume": 0.25}"#)
        desk.send("C", #"{"do": "pause"}"#)
        desk.send("C", #"{"do": "resume"}"#)
        desk.send("C", #"{"do": "stop"}"#)
        desk.send("E", #"{"reason": "said_goodbye"}"#)
        #expect(try await run.value == .init(reason: "said_goodbye", wantsChime: true))
        #expect(call.answeredAfter != nil)
        #expect(player.events == ["start 32000", "play 4", "volume 0.25", "pause", "resume", "stop", "close"])
        #expect(await desk.next() == nil) // the phone hung up
    }

    @Test func aDeskThatSaidGoodbyeInWordsWantsNoChime() async throws {
        let desk = Desk()
        desk.send("E", #"{"reason": "silence", "chime": false}"#)
        let call = call { _, _ in desk.phoneEnd }
        #expect(try await call.run() == .init(reason: "silence", wantsChime: false))
        #expect(call.answeredAfter == nil)
    }

    @Test func aBusyDeskAndALostConnectionAreFailures() async throws {
        let busy = Desk()
        busy.send("E", #"{"reason": "busy"}"#)
        await #expect(throws: VoiceLinkError.busy) { try await call { _, _ in busy.phoneEnd }.run() }
        let gone = Desk()
        gone.send("R", #"{"rate": 32000}"#)
        let run = Task { try await call { _, _ in gone.phoneEnd }.run() }
        _ = await gone.next()
        gone.connection.close()
        await #expect(throws: VoiceLinkError.connectionLost) { try await run.value }
    }

    @Test func anUnreachableDeskGivesUp() async throws {
        await #expect(throws: VoiceLinkError.unreachable) {
            try await call(.init(answer: .milliseconds(50))) { _, _ in
                try await Task.sleep(for: .seconds(30))
                return -1
            }.run()
        }
        await #expect(throws: VoiceLinkError.unreachable) {
            try await call { _, _ in throw CancellationError() }.run()
        }
    }

    @Test func aSilentLinkOrMicrophoneEndsTheCall() async throws {
        let quiet = Desk()
        await #expect(throws: VoiceLinkError.connectionLost) {
            try await call(.init(silentLink: 0.3, silentMicrophone: 5)) { _, _ in quiet.phoneEnd }.run()
        }
        let deaf = Desk()
        await #expect(throws: VoiceLinkError.microphoneStopped) {
            try await call(.init(silentLink: 5, silentMicrophone: 0.3)) { _, _ in deaf.phoneEnd }.run()
        }
    }

    @Test func aMissingConfigurationLeavesTheFeatureOff() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(try VoiceLinkConfiguration.load(from: url) == nil)
        try Data(#"{"host": "100.64.0.1", "port": 8770, "token": "t"}"#.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try VoiceLinkConfiguration.load(from: url)?.port == 8770)
    }
}
