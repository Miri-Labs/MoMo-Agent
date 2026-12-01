import Foundation
import XCTest
@testable import MoMoMacSpeech

final class AcousticContextTests: XCTestCase {
    private func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testCanonicalizerSupportsBothAudioSetAndAppleSoundAnalysisLabels() {
        // Apple SoundAnalysis snake_case identifiers
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("computer_keyboard")?.canonical, "typing_computer_keyboard")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("typing_computer_keyboard")?.canonical, "typing_computer_keyboard")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("cat_meow")?.canonical, "cat_meow")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("cat_purr")?.canonical, "cat_purr")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("frying_food")?.canonical, "frying_food")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("rain_on_surface")?.canonical, "rain")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("water_tap_faucet")?.canonical, "water_household")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("dishes_pots_pans")?.canonical, "kitchen_dishes")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("background_music")?.canonical, "music")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("male_speech")?.canonical, "speech")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("throat_clearing")?.canonical, "cough")

        // MIT AudioSet 527-class labels
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("Computer keyboard")?.canonical, "typing_computer_keyboard")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("Meow")?.canonical, "cat_meow")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("Purr")?.canonical, "cat_purr")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("Frying (food)")?.canonical, "frying_food")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("Subway, metro, underground")?.canonical, "subway_train")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("Speech")?.canonical, "speech")
        XCTAssertEqual(AcousticContextAnalyzer.canonicalize("Music")?.canonical, "music")

        // Uninformative generic labels dropped
        XCTAssertNil(AcousticContextAnalyzer.canonicalize("Silence"))
        XCTAssertNil(AcousticContextAnalyzer.canonicalize("Inside, small room"))
        XCTAssertNil(AcousticContextAnalyzer.canonicalize("White noise"))
    }

    func testMultiWindowAggregationFiltersSingleFrameSpikesAndDetectsBGMAndLifeTags() {
        // 10 windows of a 60s chunk:
        // - `Music` in 8/10 windows (0.80) vs `Speech` in 2/10 (0.20) => bgmDominant = true
        // - `Computer keyboard` in 4 consecutive windows (0.40) => kept with streak=4
        // - `Rain` in 3 non-consecutive windows (0.30) => kept via ratio >= 0.25
        // - `Traffic` in 1 single noisy frame at 0.28 => filtered out (not sustained!)
        var windows: [AcousticWindowObservation] = []
        for idx in 0..<10 {
            var scores: [(label: String, confidence: Double)] = []
            if idx < 8 { scores.append(("Music", 0.72)) }
            if idx == 1 || idx == 5 { scores.append(("Speech", 0.65)) }
            if idx >= 2 && idx <= 5 { scores.append(("Computer keyboard", 0.55)) }
            if idx == 0 || idx == 4 || idx == 8 { scores.append(("Rain", 0.42)) }
            if idx == 7 { scores.append(("Traffic noise, roadway noise", 0.28)) }
            windows.append(AcousticWindowObservation(startSec: Double(idx) * 5.12, durationSec: 10.24, scores: scores))
        }

        let res = AcousticContextAnalyzer.aggregate(
            windows: windows,
            durationSec: 60.0,
            elapsedMs: 120.0,
            engine: "ast_audioset_coreml",
            hitThreshold: 0.16
        )

        XCTAssertEqual(res.totalWindows, 10)
        XCTAssertEqual(res.musicRatio, 0.8, accuracy: 0.001)
        XCTAssertEqual(res.speechRatio, 0.2, accuracy: 0.001)
        XCTAssertTrue(res.bgmDominant, "80% music vs 20% speech must trigger bgmDominant")
        XCTAssertTrue(res.mediaLikely)

        let byLabel = Dictionary(uniqueKeysWithValues: res.tags.map { ($0.label, $0) })
        XCTAssertEqual(byLabel["typing_computer_keyboard"]?.consecutiveWindows, 4)
        XCTAssertEqual(byLabel["typing_computer_keyboard"]?.windowRatio ?? 0, 0.4, accuracy: 0.001)
        XCTAssertEqual(byLabel["rain"]?.hitWindows, 3)
        XCTAssertNil(byLabel["traffic"], "Single transient frame noise must be filtered out on 10-window chunks")
        XCTAssertTrue(res.sceneHints.contains("背景音乐/外放占比高"))
        XCTAssertTrue(res.sceneHints.contains("键盘敲击(办公)"))
        XCTAssertTrue(res.sceneHints.contains("雨声"))
    }

    func testBGMFlagDoesNotSuppressRealConversationOverBackgroundMusic() {
        // 10 windows where both Music (70%) and Speech (60%) are sustained => NOT bgmDominant (0.70 <= 0.60 * 1.5)
        let windows = (0..<10).map { idx -> AcousticWindowObservation in
            var scores: [(label: String, confidence: Double)] = []
            if idx < 7 { scores.append(("Music", 0.60)) }
            if idx < 6 { scores.append(("Speech", 0.82)) }
            return AcousticWindowObservation(startSec: Double(idx) * 5.12, durationSec: 10.24, scores: scores)
        }
        let res = AcousticContextAnalyzer.aggregate(
            windows: windows,
            durationSec: 60.0,
            elapsedMs: 100.0,
            engine: "ast_audioset_coreml"
        )
        XCTAssertFalse(res.bgmDominant, "Real conversation with background music must NOT be marked bgmDominant")
    }

    func testAppleSoundAnalyzerCachesSingletonAndPadsShortTailsInMemory() throws {
        let sr = 16_000
        // 1. Short 0.4s clip (< 1.5s windowDuration) — Lesson #3 tail padding must still yield >= 1 window!
        let shortClip = (0..<Int(Double(sr) * 0.4)).map { i in Float(sin(Double(i) * 0.12)) * 0.25 }
        let first = try XCTUnwrap(AppleSoundAnalyzer.shared.analyze(samples: shortClip))
        XCTAssertGreaterThanOrEqual(first.windows.count, 1, "Short 0.4s clip must be padded so SoundAnalysis emits a result")
        let reqId1 = try XCTUnwrap(AppleSoundAnalyzer.shared.cachedRequestObjectIdentifier())

        // 2. 2.0s clip (1.5s window + 0.5s tail < 0.75s hop) — tail padding must emit >= 2 windows!
        let tailClip = (0..<Int(Double(sr) * 2.0)).map { i in Float(sin(Double(i) * 0.08)) * 0.25 }
        let second = try XCTUnwrap(AppleSoundAnalyzer.shared.analyze(samples: tailClip))
        XCTAssertGreaterThanOrEqual(second.windows.count, 2, "Trailing 0.5s tail must be padded to emit a second window")
        let reqId2 = try XCTUnwrap(AppleSoundAnalyzer.shared.cachedRequestObjectIdentifier())

        // Lesson #1: Exact same cached SNClassifySoundRequest instance reused across chunks.
        XCTAssertEqual(reqId1, reqId2, "SNClassifySoundRequest(.version1) must be cached as a singleton")

        // Lesson #2: 60s in-memory buffer completes rapidly with zero temp WAV files.
        let sixtySec = (0..<(sr * 60)).map { i in Float(sin(Double(i) * 0.05)) * 0.1 }
        let full = try XCTUnwrap(AppleSoundAnalyzer.shared.analyze(samples: sixtySec))
        XCTAssertGreaterThanOrEqual(full.windows.count, 75)
        XCTAssertLessThan(full.elapsedMs, 5_000.0, "60s in-memory SoundAnalysis should finish quickly: \(full.elapsedMs)ms")
    }

    func testFailOpenFallbackToAppleSoundAnalysisWhenASTBundleMissing() {
        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("momo-no-ast-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyDir) }

        let mgr = CoreMLBundleManager(modelsRoot: emptyDir, idleEvictionSeconds: 0)
        XCTAssertFalse(mgr.audioSetAvailable)

        let samples = (0..<32_000).map { i in Float(sin(Double(i) * 0.1)) * 0.2 }
        let autoRes = AcousticContextAnalyzer.analyze(samples: samples, bundleManager: mgr, preference: .auto)
        XCTAssertEqual(autoRes.engine, "apple_sound_analysis", "Auto mode must fail-open to Apple SoundAnalysis when AST bundle is absent")
        XCTAssertGreaterThanOrEqual(autoRes.totalWindows, 1)

        let astOnly = AcousticContextAnalyzer.analyze(samples: samples, bundleManager: mgr, preference: .ast)
        XCTAssertEqual(astOnly.engine, "ast_unavailable")
        XCTAssertEqual(astOnly.totalWindows, 0)
    }

    func testAudioSetASTCoreMLRealAudioAndLoopbackEndpoints() async throws {
        let mgr = CoreMLBundleManager(modelsRoot: CoreMLBundleManager.defaultModelsRoot, idleEvictionSeconds: 0)
        try XCTSkipUnless(mgr.audioSetAvailable, "AudioSetAST CoreML bundle not installed in defaultModelsRoot")

        let zhWav = repoRootURL().appendingPathComponent("Models/TestFixtures/zh.wav")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: zhWav.path), "zh.wav fixture missing")

        let decoded = try AudioDecoder.decodeFile(at: zhWav)
        let runner = try mgr.getAudioSetAST()
        // Warm up first Metal GPU compilation, then assert warm inference latency & accuracy.
        _ = try runner.analyze(samples: decoded.samples)
        let (windows, elapsedMs) = try runner.analyze(samples: decoded.samples)
        XCTAssertGreaterThanOrEqual(windows.count, 1)
        XCTAssertLessThan(elapsedMs, 3_000.0)
        let top = try XCTUnwrap(windows.first?.scores.first)
        XCTAssertEqual(top.label, "Speech", "Expected Speech as Top-1 AudioSet class for zh.wav, got \(top)")
        XCTAssertGreaterThan(top.confidence, 0.70)

        let aggregated = AcousticContextAnalyzer.analyze(samples: decoded.samples, bundleManager: mgr, preference: .auto)
        XCTAssertEqual(aggregated.engine, "ast_audioset_coreml")
        XCTAssertGreaterThanOrEqual(aggregated.speechRatio, 0.8)
        XCTAssertFalse(aggregated.bgmDominant)

        // End-to-end loopback HTTP check for /internal/v1/vad (enriched with acoustic) and /internal/v1/acoustic
        let port = UInt16.random(in: 24000...29000)
        let token = "acoustic-test-token"
        let server = MacSpeechHTTPServer(port: port, authToken: token, bundleManager: mgr)
        try server.start()
        defer { server.stop() }

        func postJSON(path: String, body: [String: Any]) async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        let vadResp = try await postJSON(path: "/internal/v1/vad", body: ["audio_path": zhWav.path])
        XCTAssertEqual(vadResp["has_speech"] as? Bool, true)
        let vadAcoustic = try XCTUnwrap(vadResp["acoustic"] as? [String: Any])
        XCTAssertEqual(vadAcoustic["engine"] as? String, "ast_audioset_coreml")
        XCTAssertGreaterThanOrEqual(vadAcoustic["speech_ratio"] as? Double ?? 0, 0.8)

        let saResp = try await postJSON(path: "/internal/v1/acoustic", body: [
            "audio_path": zhWav.path,
            "engine": "sound_analysis",
        ])
        XCTAssertEqual(saResp["engine"] as? String, "apple_sound_analysis")
        XCTAssertGreaterThanOrEqual(saResp["total_windows"] as? Int ?? 0, 1)
    }
}
