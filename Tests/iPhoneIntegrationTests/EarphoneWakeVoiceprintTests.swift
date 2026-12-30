import AVFAudio
import XCTest
import MoMoArchive
@testable import MoMoRecording
@testable import MoMoAgent

/// Replays recorded wakes through the real wake word and speaker models and counts the calls to the
/// voice desk. Models, voiceprint and recordings are private and never in the repository, so it only runs with
/// `TEST_RUNNER_MOMO_WAKEWORD_PACKAGE`, `TEST_RUNNER_MOMO_WAKE_VOICEPRINT` and
/// `TEST_RUNNER_MOMO_WAKE_VOICEPRINT_REFERENCE` set as for the package tests.
@MainActor
final class EarphoneWakeVoiceprintTests: XCTestCase {
    private struct Clip: Decodable { let file: String; let own: Bool }
    private struct Result { var wakes = 0, dials = 0, checks: [[String: String]] = [] }

    func testEnforcingDialsForTheUserAndNotForAnotherVoice() async throws {
        let own = try await replay(own: true, mode: "enforce")
        XCTAssertGreaterThan(own.wakes, 0)
        XCTAssertEqual(own.dials, own.wakes)
        let other = try await replay(own: false, mode: "enforce")
        XCTAssertGreaterThan(other.wakes, 0)
        XCTAssertEqual(other.dials, 0)
        XCTAssertEqual(other.checks.count, other.wakes)
    }

    func testObservingScoresAnotherVoiceAndStillDials() async throws {
        let other = try await replay(own: false, mode: "observe")
        XCTAssertGreaterThan(other.wakes, 0)
        XCTAssertEqual(other.dials, other.wakes)
        XCTAssertEqual(other.checks.count, other.wakes)
        XCTAssertTrue(other.checks.allSatisfy { $0["matches"] == "false" })
    }

    func testWithoutAVoiceprintEveryWakeDialsUnchecked() async throws {
        let other = try await replay(own: false, mode: nil)
        XCTAssertGreaterThan(other.wakes, 0)
        XCTAssertEqual(other.dials, other.wakes)
        XCTAssertTrue(other.checks.isEmpty)
    }

    /// `mode` replaces the one in `voiceprint.json`; nil leaves the voiceprint out.
    private func replay(own: Bool, mode: String?) async throws -> Result {
        let environment = ProcessInfo.processInfo.environment
        guard let model = environment["MOMO_WAKEWORD_PACKAGE"], let voiceprint = environment["MOMO_WAKE_VOICEPRINT"],
              let reference = environment["MOMO_WAKE_VOICEPRINT_REFERENCE"].map({ URL(fileURLWithPath: $0) })
        else { throw XCTSkip("needs private models and recordings") }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("MoMoWakeVoiceprint-\(UUID())", isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let directory = root.appendingPathComponent("Earphone", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try files.copyItem(at: URL(fileURLWithPath: model), to: directory.appendingPathComponent("WakeWordModel"))
        try Data(#"{"host": "desk.invalid", "port": 1, "token": "test"}"#.utf8).write(to: directory.appendingPathComponent("VoiceLink.json"))
        if let mode {
            let copy = directory.appendingPathComponent("WakeVoiceprint")
            try files.copyItem(at: URL(fileURLWithPath: voiceprint), to: copy)
            let url = copy.appendingPathComponent("voiceprint.json")
            var values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            values["mode"] = mode
            try JSONSerialization.data(withJSONObject: values).write(to: url)
        }

        let suiteName = "com.momoagent.tests.wakevoiceprint.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let runtime = EarphoneCaptureRuntime(
            store: try RecordingStore(rootURL: root.appendingPathComponent("Recording")),
            archive: try ArchiveStore(rootURL: root.appendingPathComponent("Archive"), receiverDeviceID: UUID()),
            deviceID: UUID(), sourceBuild: "wake-voiceprint-test", directory: directory,
            settings: CaptureDeviceSettings(defaults: defaults))
        let dials = AsyncStream<Void>.makeStream()
        runtime.dialVoiceDesk = { _, _ in
            dials.continuation.yield()
            throw CancellationError()
        }

        func events(_ name: String) -> [[String: String]] {
            let text = (try? String(contentsOf: directory.appendingPathComponent("events.jsonl"), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
                .filter { $0["event"] == name }
        }
        for name in mode == nil ? ["wakeword.ready"] : ["wakeword.ready", "voiceprint.ready"] {
            for _ in 0..<400 where events(name).isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(events(name).count, 1, name)
        }

        let clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: reference.appendingPathComponent("reference.json")))
        for clip in clips.filter({ $0.own == own }).prefix(8) {
            // Quiet before each clip outlasts the detector's own pause after a wake.
            let samples = quiet(seconds: 2.4) + (try audio(reference.appendingPathComponent(clip.file))) + quiet(seconds: 1)
            for (index, start) in stride(from: 0, to: samples.count - 319, by: 320).enumerated() {
                runtime.liveAudio.publish(Array(samples[start..<start + 320]), uptime: ProcessInfo.processInfo.systemUptime)
                if index % 5 == 4 { try await Task.sleep(for: .milliseconds(20)) }
            }
            try await Task.sleep(for: .seconds(1.5))
        }
        dials.continuation.finish()
        var result = Result(wakes: events("wakeword.wake").count, checks: events("voiceprint.check"))
        for await _ in dials.stream { result.dials += 1 }
        print("wake replay own=\(own) mode=\(mode ?? "none"): \(result.wakes) wakes, \(result.dials) dials, "
              + "scores \(result.checks.map { $0["score"] ?? "" }), ms \(result.checks.map { $0["ms"] ?? "" }), "
              + "first run \(events("voiceprint.ready").first?["ms"] ?? "-") ms")
        return result
    }

    private func quiet(seconds: Double) -> [Float] {
        (0..<Int(seconds * 16_000)).map { _ in Float.random(in: -0.0002...0.0002) }
    }

    private func audio(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}
