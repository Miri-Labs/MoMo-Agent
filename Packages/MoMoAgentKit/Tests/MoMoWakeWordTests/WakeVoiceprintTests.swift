import AVFAudio
import Foundation
import Testing
@testable import MoMoWakeWord

struct WakeVoiceprintTests {
    @Test func aDeviceWithoutAVoiceprintHasNoGate() throws {
        #expect(try WakeVoiceprint.load(from: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)) == nil)
    }

    @Test func theModeOffIsTheSameAsNotEnrolled() throws {
        #expect(try enrolled(mode: "off") == nil)
        #expect(try enrolled(mode: "observe")?.mode == .observe)
        #expect(throws: (any Error).self) { try enrolled(mode: "strict") }
    }

    @Test func anEmptyVoiceprintOrAnImpossibleThresholdIsRejected() {
        #expect(throws: WakeWordError.unsupportedPackage("voiceprint")) { try enrolled(vector: "[]") }
        #expect(throws: WakeWordError.unsupportedPackage("voiceprint")) { try enrolled(vector: "[0, 0]") }
        #expect(throws: WakeWordError.unsupportedPackage("voiceprint")) { try enrolled(threshold: 4) }
    }

    @Test func enforcingLetsTheUserThroughAndStopsAnotherVoice() async throws {
        let user = try await run(mode: "enforce", heard: [2, 0])
        #expect(user.admitted && user.check.matches && user.check.score == 1)
        let other = try await run(mode: "enforce", heard: [0, 1])
        #expect(!other.admitted && !other.check.matches && other.check.score == 0)
    }

    @Test func aScoreAtTheThresholdIsTheUser() async throws {
        #expect(try await run(mode: "enforce", threshold: 0.6, heard: [3, 4]).admitted)
    }

    @Test func observingScoresAnotherVoiceButLetsItThrough() async throws {
        let other = try await run(mode: "observe", heard: [0, 1])
        #expect(other.admitted && !other.check.matches && other.check.score == 0)
    }

    @Test func aWakeThatCannotBeScoredGetsThrough() async throws {
        for heard: [Float] in [[1], [0, 0], [.nan, 1]] {
            let result = try await run(mode: "enforce", heard: heard)
            #expect(result.admitted && result.check.score == nil && result.check.error != nil)
        }
        let broken = try await run(mode: "enforce") { throw WakeWordError.runtime("no model") }
        #expect(broken.admitted && broken.check.error != nil)
    }

    @Test func aSlowModelDoesNotHoldTheCallAndItsLateScoreIsStillReported() async throws {
        let slow = try await run(mode: "enforce", patience: .milliseconds(20)) {
            Thread.sleep(forTimeInterval: 0.4)
            return { _ in [0, 1] }
        }
        #expect(slow.admitted && slow.waited < .milliseconds(300))
        #expect(!slow.check.matches && slow.check.seconds >= 0.4)
    }

    @Test func aModelOtherThanTheEnrolledOneNeverReachesTheLibrary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not a model".utf8).write(to: directory.appendingPathComponent("eres2netv2.onnx"))
        let voiceprint = try #require(try enrolled(mode: "enforce"))
        let gate = WakeVoiceprintGate(voiceprint, directory: directory)
        await #expect(throws: WakeWordError.unsupportedPackage("speaker model")) { _ = try await gate.rehearse() }
        #expect(await gate.admits([0]) { _ in })
    }

    /// Compares the vectors and decisions with those of the script that made the voiceprint. Neither the
    /// voiceprint nor the recordings are ever in the repository: `MOMO_WAKE_VOICEPRINT` names the folder
    /// for the phone, `MOMO_WAKE_VOICEPRINT_REFERENCE` one with `reference.json` and its WAV files.
    @Test(.enabled(if: Reference.isAvailable))
    func matchesTheReferenceVectors() async throws {
        let reference = try Reference()
        let voiceprint = try #require(try WakeVoiceprint.load(from: reference.directory))
        let clock = ContinuousClock()
        let before = residentMegabytes()
        var model: SpeakerEmbedding?
        let load = try clock.measure {
            model = try SpeakerEmbedding(contentsOf: reference.directory.appendingPathComponent("eres2netv2.onnx"),
                                         sha256: voiceprint.modelSHA256)
        }
        var times: [Duration] = [], worst: Float = 0, own = 0, others = 0, ownBlocked = 0, othersPassed = 0
        for clip in reference.clips {
            let audio = try reference.audio(clip.file)
            var vector: [Float] = []
            times.append(try clock.measure { vector = try model!.vector(audio) })
            let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
            for (value, expected) in zip(vector, clip.vector) { worst = max(worst, abs(value / length - expected)) }
            #expect(vector.count == clip.vector.count)
            let score = try voiceprint.similarity(to: vector)
            #expect(abs(score - clip.score) < 0.001, "\(clip.file)")
            let passes = score >= voiceprint.threshold
            if clip.own { own += 1; ownBlocked += passes ? 0 : 1 } else { others += 1; othersPassed += passes ? 1 : 0 }
        }
        times.sort()
        print("voiceprint parity: \(own) own, \(ownBlocked) below the threshold; \(others) others, \(othersPassed) at or above it; "
              + "largest difference \(worst); load \(load), median \(times[times.count / 2]), slowest \(times.last!), "
              + "memory \(before) -> \(residentMegabytes()) MB")
        #expect(!reference.clips.isEmpty && worst < 0.001)

        model = nil
        let gate = WakeVoiceprintGate(voiceprint, directory: reference.directory)
        var wakes: [TimeInterval] = []
        for _ in 0..<5 { wakes.append(try await gate.rehearse()) }
        print("voiceprint per wake, loading included: \(wakes.map { Int($0 * 1_000) }) ms, memory afterwards \(residentMegabytes()) MB")
    }

    private func run(mode: String, threshold: Float = 0.5, patience: Duration = .seconds(20),
                     heard: [Float]) async throws -> (admitted: Bool, waited: Duration, check: WakeVoiceprintGate.Check) {
        try await run(mode: mode, threshold: threshold, patience: patience) { { _ in heard } }
    }

    private func run(mode: String, threshold: Float = 0.5, patience: Duration = .seconds(20),
                     makeEmbed: @escaping @Sendable () throws -> ([Float]) throws -> [Float])
        async throws -> (admitted: Bool, waited: Duration, check: WakeVoiceprintGate.Check) {
        let voiceprint = try #require(try enrolled(mode: mode, threshold: threshold))
        let gate = WakeVoiceprintGate(voiceprint, patience: patience, makeEmbed: makeEmbed)
        let checks = AsyncStream<WakeVoiceprintGate.Check>.makeStream()
        let began = ContinuousClock.now
        let admitted = await gate.admits([0]) { checks.continuation.yield($0) }
        let waited = ContinuousClock.now - began
        var iterator = checks.stream.makeAsyncIterator()
        return (admitted, waited, try #require(await iterator.next()))
    }

    private func enrolled(mode: String = "enforce", threshold: Float = 0.5, vector: String = "[1, 0]") throws -> WakeVoiceprint? {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"mode": "\#(mode)", "threshold": \#(threshold), "model_sha256": "00", "voiceprint": \#(vector)}"#.utf8)
            .write(to: directory.appendingPathComponent("voiceprint.json"))
        return try WakeVoiceprint.load(from: directory)
    }

    private func residentMegabytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Int(info.phys_footprint / 1_048_576)
    }
}

private struct Reference {
    struct Clip: Decodable { let file: String; let own: Bool; let score: Float; let vector: [Float] }

    private static let environment = ProcessInfo.processInfo.environment
    static var isAvailable: Bool { environment["MOMO_WAKE_VOICEPRINT"] != nil && environment["MOMO_WAKE_VOICEPRINT_REFERENCE"] != nil }
    let directory = URL(fileURLWithPath: environment["MOMO_WAKE_VOICEPRINT"]!)
    let clips: [Clip]
    private let audio = URL(fileURLWithPath: environment["MOMO_WAKE_VOICEPRINT_REFERENCE"]!)

    init() throws {
        clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: audio.appendingPathComponent("reference.json")))
    }

    func audio(_ name: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: audio.appendingPathComponent(name))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { throw WakeWordError.unsupportedPackage(name) }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}
