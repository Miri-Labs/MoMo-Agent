import AVFAudio
import Foundation
import Testing
@testable import MoMoRecording
@testable import MoMoWakeWord

struct WakeWordDetectorTests {
    @Test @MainActor func theChimeIsAShortPlayableFileThatNeverClips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        try WakeWordChime.wav().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 16_000 && file.length == 3_840)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 3_840))
        try file.read(into: buffer)
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 3_840)
        #expect(samples.map(abs).max()! < 0.5 && samples.first == 0 && abs(samples.last!) < 0.01)
        _ = try WakeWordChime()
    }

    @Test func scoresStartAfterFullHistoryAndComeOncePerFourFrames() throws {
        var detector = try makeDetector(stage1: 0)
        var scored: [Int] = []
        for index in 1...120 where try detector.feed(frame) != nil { scored.append(index) }
        // Mel starts at the 2nd hop, 76 mel frames exist at the 11th, 16 embeddings at the 26th.
        #expect(scored.first == 26 * 4)
        #expect(scored == Array(stride(from: 104, through: 120, by: 4)))
    }

    @Test func melInputIsScaledToSixteenBitRangeAndItsOutputIsRescaled() throws {
        let mel = StubModel { _ in [Float](repeating: 30, count: 256) }
        let embedding = StubModel { _ in [Float](repeating: 0, count: 96) }
        var detector = try makeDetector(stage1: 0, mel: mel, embedding: embedding)
        for _ in 0..<44 { _ = try detector.feed([Float](repeating: 0.5, count: 320)) }
        #expect(mel.lastInput?.count == 1_632 && mel.lastInput?.last == 0.5 * 32_767)
        #expect(embedding.lastShape == [1, 76, 32, 1] && embedding.lastInput?.allSatisfy { $0 == 5 } == true)
    }

    @Test func stageTwoRunsOnlyAboveTheFirstThresholdAndTakesTheLargerCrop() throws {
        let verifier = StubModel { [$0.count == 19_200 ? 0.2 : 0.8] }
        var quiet = try makeDetector(stage1: 0.4, stage2: verifier)
        #expect(try lastScore(&quiet, frames: 104)?.stage2 == nil && verifier.lastInput == nil)
        var loud = try makeDetector(stage1: 0.6, stage2: verifier)
        let score = try #require(try lastScore(&loud, frames: 104))
        #expect(score.stage2 == 0.8 && score.wake)
    }

    @Test func aWakeStaysQuietForTheRefractoryPeriodEvenAcrossARestart() throws {
        var detector = try makeDetector(stage1: 1, stage2: StubModel { _ in [1] })
        var wakes: [Int] = []
        for index in 1...260 {
            // A route switch right after the first wake; its 2.08 s of silence must not use up the quiet period.
            if index == 105 { detector.restartFromSilence() }
            if try detector.feed(frame)?.wake == true { wakes.append(index) }
        }
        #expect(wakes == [104, 204], "two seconds are 100 frames")
    }

    @Test func aRestartScoresTheFirstEightyMillisecondsAndDropsAPartialHop() throws {
        var detector = try makeDetector(stage1: 0)
        #expect(try lastScore(&detector, frames: 3) == nil)
        detector.restartFromSilence()
        #expect(try lastScore(&detector, frames: 3) == nil)
        #expect(try detector.feed(frame) != nil)
        #expect(detector.recentAudio.filter { $0 != 0 }.count == 1_280)
    }

    @Test func packageWithoutThresholdsOrWithAnotherFrameSizeIsRejected() throws {
        #expect(throws: (any Error).self) { try makeSpec(thresholds: #"{"stage1": null, "stage2": null, "refractory_s": 2}"#) }
        #expect(throws: WakeWordError.unsupportedPackage("audio format")) { try makeSpec(hop: 640) }
    }

    @Test func onlyTheAndRuleIsAcceptedAndAMissingRuleMeansAnd() throws {
        let and = try makeSpec(thresholds: #"{"rule": "and", "stage1": 0.5, "stage2": 0.5, "refractory_s": 2}"#)
        #expect(try and == makeSpec())
        // The fused rule has no stage1 or stage2 threshold; the log must still name the rule.
        #expect(throws: WakeWordError.unsupportedPackage("rule sum")) {
            try makeSpec(thresholds: #"{"rule": "sum", "stage1_floor": 0.05, "threshold": 0.9, "refractory_s": 2}"#)
        }
    }

    /// Runs a real model package against its reference scores. Models are never in the repository:
    /// `MOMO_WAKEWORD_PACKAGE=/path/to/package swift test --filter matchesReferenceVectors`
    @Test(.enabled(if: ReferencePackage.isAvailable))
    func matchesReferenceVectors() throws {
        let package = try ReferencePackage()
        let threshold = try WakeWordSpec(contentsOf: package.url.appendingPathComponent("spec.json")).thresholds.stage1
        var worst1: Float = 0, worst2: Float = 0, scores = 0, verified = 0, wakes = 0
        var busy: Duration = .zero, seconds = 0.0
        for clip in package.clips {
            let audio = try package.audio(clip)
            var detector = try WakeWordDetector(directory: package.url)
            var silence = 0.0
            if let steps = clip.prefillSteps {
                #expect(steps == 26, "\(clip.file)")
                detector.restartFromSilence()
                silence = 2.08
            }
            var got: [WakeWordScore] = []
            busy += try ContinuousClock().measure {
                for start in stride(from: 0, to: audio.count - 319, by: 320) {
                    if let score = try detector.feed(Array(audio[start..<start + 320])) { got.append(score) }
                }
            }
            seconds += Double(audio.count) / 16_000
            #expect(got.count == clip.steps.count && zip(got, clip.steps).allSatisfy { abs($0.time - silence - $1.t) < 0.001 }, "\(clip.file)")
            #expect(got.map(\.wake) == clip.steps.map(\.wake), "\(clip.file)")
            // The reference gives stage 2 on every step; the detector only runs it above the first threshold.
            #expect(got.map { $0.stage2 != nil } == clip.steps.map { $0.s1 >= threshold }, "\(clip.file)")
            for (score, step) in zip(got, clip.steps) {
                worst1 = max(worst1, abs(score.stage1 - step.s1))
                if let second = score.stage2 { worst2 = max(worst2, abs(second - step.s2)); verified += 1 }
                if score.wake { wakes += 1 }
            }
            scores += got.count
        }
        print("wake word parity: \(package.clips.count) clips, \(scores) scores, stage 2 ran \(verified) times, \(wakes) wakes, "
              + "largest difference stage 1 \(worst1), stage 2 \(worst2), "
              + "CPU \(busy / .seconds(seconds) * 100) % of real time")
        #expect(scores > 0 && worst1 <= 0.001 && worst2 <= 0.001)
    }

    /// The stored silence must equal feeding 26 steps of zeros, which is what the training side measured.
    @Test(.enabled(if: ReferencePackage.isAvailable))
    func restartingEqualsFeedingSilenceFirst() throws {
        let package = try ReferencePackage()
        for clip in package.clips {
            let audio = try package.audio(clip)
            var fed = try WakeWordDetector(directory: package.url), restarted = fed
            for _ in 0..<26 * 4 { _ = try fed.feed([Float](repeating: 0, count: 320)) }
            restarted.restartFromSilence()
            for start in stride(from: 0, to: audio.count - 319, by: 320) {
                let samples = Array(audio[start..<start + 320])
                #expect(try fed.feed(samples) == restarted.feed(samples), "\(clip.file)")
            }
        }
    }

    /// The same package through the live stream: every wake arrives and leaves a clip.
    @Test(.enabled(if: ReferencePackage.isAvailable))
    func listenerReportsEveryWakeFromTheLiveStream() async throws {
        let package = try ReferencePackage()
        let clips = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: clips) }
        let hub = LiveAudioHub()
        let wakes = AsyncStream<String?>.makeStream()
        let listener = WakeWordListener(hub: hub, model: package.url, clips: clips) { event in
            if case .candidate(let score, let clip, let audio) = event, score.wake, audio?.count == 25_600 { wakes.continuation.yield(clip) }
        }
        while hub.snapshot.subscribers == 0 { try await Task.sleep(for: .milliseconds(5)) }
        // The listener starts every clip from silence, unlike the reference vectors.
        var detector = try WakeWordDetector(directory: package.url)
        var expected = 0
        for clip in package.clips {
            let audio = try package.audio(clip)
            detector.restartFromSilence()
            hub.markDiscontinuity()
            for start in stride(from: 0, to: audio.count - 319, by: 320) {
                let samples = Array(audio[start..<start + 320])
                if try detector.feed(samples)?.wake == true { expected += 1 }
                hub.publish(samples, uptime: Double(hub.snapshot.frames) / 50)
                if start / 320 % 10 == 9 { try await Task.sleep(for: .milliseconds(10)) }
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        wakes.continuation.finish()
        var saved: [String?] = []
        for await clip in wakes.stream { saved.append(clip) }
        #expect(expected > 0 && saved.count == expected)
        #expect(saved.allSatisfy { $0 != nil && FileManager.default.fileExists(atPath: clips.appendingPathComponent($0!).path) })
        withExtendedLifetime(listener) {}
    }

    @Test func aBrokenPackageIsReportedInsteadOfTrapping() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let events = AsyncStream<Bool>.makeStream()
        let listener = WakeWordListener(hub: LiveAudioHub(), model: missing, clips: missing) { event in
            if case .failed = event { events.continuation.yield(true) } else { events.continuation.yield(false) }
        }
        var iterator = events.stream.makeAsyncIterator()
        #expect(await iterator.next() == true)
        withExtendedLifetime(listener) {}
    }

    private let frame = [Float](repeating: 0.1, count: 320)

    private func lastScore(_ detector: inout WakeWordDetector, frames: Int) throws -> WakeWordScore? {
        var last: WakeWordScore?
        for _ in 0..<frames { last = try detector.feed(frame) ?? last }
        return last
    }

    private func makeSpec(hop: Int = 1_280, thresholds: String? = nil, refractory: Double = 2) throws -> WakeWordSpec {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("""
        {"sample_rate_hz": 16000, "stage1": {"frame_samples": \(hop)}, "stage2": {"crop_samples": [19200, 25600]},
         "thresholds": \(thresholds ?? #"{"stage1": 0.5, "stage2": 0.5, "refractory_s": \#(refractory)}"#)}
        """.utf8).write(to: url)
        return try WakeWordSpec(contentsOf: url)
    }

    private func makeDetector(stage1: Float, stage2: StubModel = StubModel { _ in [0] },
                              mel: StubModel = StubModel { _ in [Float](repeating: 0, count: 256) },
                              embedding: StubModel = StubModel { _ in [Float](repeating: 0, count: 96) },
                              refractory: Double = 2) throws -> WakeWordDetector {
        try WakeWordDetector(spec: makeSpec(refractory: refractory),
                         models: .init(mel: mel, embedding: embedding, stage1: StubModel { _ in [stage1] }, stage2: stage2))
    }
}

/// A model package with the training side's `vectors/vectors.json` and its 16-bit WAV files.
private struct ReferencePackage {
    struct Clip: Decodable {
        let file: String
        let steps: [Step]
        /// Steps of zeros the reference was fed before the audio; its times do not count them.
        let prefillSteps: Int?
        enum CodingKeys: String, CodingKey { case file, steps, prefillSteps = "prefill_steps" }
    }
    struct Step: Decodable { let t: Double; let s1: Float; let s2: Float; let wake: Bool }
    private struct Vectors: Decodable { let vectors: [Clip] }

    private static let path = ProcessInfo.processInfo.environment["MOMO_WAKEWORD_PACKAGE"]
    static var isAvailable: Bool { path != nil }
    let url: URL
    let clips: [Clip]

    init() throws {
        url = URL(fileURLWithPath: Self.path!)
        clips = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url.appendingPathComponent("vectors/vectors.json"))).vectors
    }

    func audio(_ clip: Clip) throws -> [Float] {
        let file = try AVAudioFile(forReading: url.appendingPathComponent("vectors").appendingPathComponent(clip.file))
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
        else { throw WakeWordError.unsupportedPackage(clip.file) }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}

private final class StubModel: WakeWordModel {
    private let body: ([Float]) -> [Float]
    private(set) var lastInput: [Float]?
    private(set) var lastShape: [Int]?
    init(_ body: @escaping ([Float]) -> [Float]) { self.body = body }
    func run(_ input: [Float], shape: [Int]) throws -> [Float] {
        lastInput = input; lastShape = shape
        return body(input)
    }
}
