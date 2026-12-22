import Foundation
import Testing
@testable import MoMoRecording
@testable import MoMoWakeWord

struct WakeWordDetectorTests {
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

    @Test func aWakeStaysQuietForTheRefractoryPeriodEvenAcrossAReset() throws {
        var detector = try makeDetector(stage1: 1, stage2: StubModel { _ in [1] })
        var wakes: [Int] = []
        for index in 1...260 where try detector.feed(frame)?.wake == true { wakes.append(index) }
        #expect(wakes == [104, 204], "two seconds are 100 frames")
        detector.reset()
        #expect(try detector.feed(frame) == nil, "history is gone after a reset")

        var split = try makeDetector(stage1: 1, stage2: StubModel { _ in [1] }, refractory: 3)
        #expect(try lastScore(&split, frames: 104)?.wake == true)
        split.reset()
        #expect(try lastScore(&split, frames: 104)?.wake == false, "2.08 s after the wake")
    }

    @Test func packageWithoutThresholdsOrWithAnotherFrameSizeIsRejected() throws {
        #expect(throws: (any Error).self) { try makeSpec(thresholds: #"{"stage1": null, "stage2": null, "refractory_s": 2}"#) }
        #expect(throws: WakeWordError.unsupportedPackage("audio format")) { try makeSpec(hop: 640) }
    }

    /// Runs a real model package against its reference scores. Models are never in the repository:
    /// `MOMO_WAKEWORD_PACKAGE=/path/to/package swift test --filter matchesReferenceVectors`
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MOMO_WAKEWORD_PACKAGE"] != nil))
    func matchesReferenceVectors() throws {
        struct Reference: Decodable {
            struct Row: Decodable { let n: Int; let s1: Float; let s2: Float?; let wake: Bool }
            let rows: [Row]
        }
        let package = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MOMO_WAKEWORD_PACKAGE"]!)
        let files = try FileManager.default.contentsOfDirectory(at: package.appendingPathComponent("vectors"),
                                                                includingPropertiesForKeys: nil)
        let clips = files.filter { $0.pathExtension == "f32" }.sorted { $0.path < $1.path }
        #expect(!clips.isEmpty)
        var worst1: Float = 0, worst2: Float = 0, scores = 0, verified = 0, wakes = 0
        var busy: Duration = .zero, seconds = 0.0
        for clip in clips {
            let audio = try Data(contentsOf: clip).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let reference = try JSONDecoder().decode(Reference.self, from:
                Data(contentsOf: clip.deletingPathExtension().appendingPathExtension("json")))
            var detector = try WakeWordDetector(directory: package)
            var got: [WakeWordScore] = []
            busy += try ContinuousClock().measure {
                for start in stride(from: 0, to: audio.count - 319, by: 320) {
                    if let score = try detector.feed(Array(audio[start..<start + 320])) { got.append(score) }
                }
            }
            seconds += Double(audio.count) / 16_000
            #expect(got.map { Int(($0.time * 16_000).rounded()) } == reference.rows.map(\.n), "\(clip.lastPathComponent)")
            #expect(got.map(\.wake) == reference.rows.map(\.wake), "\(clip.lastPathComponent)")
            #expect(got.map { $0.stage2 != nil } == reference.rows.map { $0.s2 != nil }, "\(clip.lastPathComponent)")
            for (score, row) in zip(got, reference.rows) {
                worst1 = max(worst1, abs(score.stage1 - row.s1))
                if let a = score.stage2, let b = row.s2 { worst2 = max(worst2, abs(a - b)); verified += 1 }
                if score.wake { wakes += 1 }
            }
            scores += got.count
        }
        print("wake word parity: \(clips.count) clips, \(scores) scores, stage 2 ran \(verified) times, \(wakes) wakes, "
              + "largest difference stage 1 \(worst1), stage 2 \(worst2), "
              + "CPU \(busy / .seconds(seconds) * 100) % of real time")
        #expect(worst1 <= 0.001 && worst2 <= 0.001)
    }

    /// The same package through the live stream: every reference wake arrives and leaves a clip.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MOMO_WAKEWORD_PACKAGE"] != nil))
    func listenerReportsReferenceWakesFromTheLiveStream() async throws {
        struct Reference: Decodable {
            struct Row: Decodable { let wake: Bool }
            let rows: [Row]
        }
        let package = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MOMO_WAKEWORD_PACKAGE"]!)
        let vectors = package.appendingPathComponent("vectors")
        let clips = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: clips) }
        let names = try FileManager.default.contentsOfDirectory(atPath: vectors.path).filter { $0.hasSuffix(".json") }.sorted()
        let expected = try names.map { name in
            try JSONDecoder().decode(Reference.self, from: Data(contentsOf: vectors.appendingPathComponent(name))).rows.filter(\.wake).count
        }
        let hub = LiveAudioHub()
        let wakes = AsyncStream<String?>.makeStream()
        let listener = WakeWordListener(hub: hub, model: package, clips: clips) { event in
            if case .candidate(let score, let clip) = event, score.wake { wakes.continuation.yield(clip) }
        }
        while hub.snapshot.subscribers == 0 { try await Task.sleep(for: .milliseconds(5)) }
        for name in names {
            let audio = try Data(contentsOf: vectors.appendingPathComponent(name.replacingOccurrences(of: ".json", with: ".f32")))
                .withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            hub.markDiscontinuity()
            for start in stride(from: 0, to: audio.count - 319, by: 320) {
                hub.publish(Array(audio[start..<start + 320]), uptime: Double(hub.snapshot.frames) / 50)
                if start / 320 % 10 == 9 { try await Task.sleep(for: .milliseconds(10)) }
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        wakes.continuation.finish()
        var saved: [String?] = []
        for await clip in wakes.stream { saved.append(clip) }
        #expect(saved.count == expected.reduce(0, +))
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
        WakeWordDetector(spec: try makeSpec(refractory: refractory),
                         models: .init(mel: mel, embedding: embedding, stage1: StubModel { _ in [stage1] }, stage2: stage2))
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
