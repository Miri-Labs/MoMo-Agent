import Foundation
import XCTest
@testable import MoMoMacSpeech

final class MoMoMacSpeechTests: XCTestCase {
    func testMOSSSegmentParser() {
        let raw = "[0.15][S01]你好，我们今天讨论 MoMo Agent 的架构。[3.40]\n[3.55][S02]好的，我觉得声纹绑定很实用。[6.10]"
        let segs = MOSSTranscriber.parseSegments(raw, clipDurationSec: 10.0)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].speakerTag, "S01")
        XCTAssertEqual(segs[0].startSec, 0.15, accuracy: 0.001)
        XCTAssertEqual(segs[0].endSec, 3.40, accuracy: 0.001)
        XCTAssertEqual(segs[0].text, "你好，我们今天讨论 MoMo Agent 的架构。")
        XCTAssertEqual(segs[1].speakerTag, "S02")
        XCTAssertEqual(segs[1].text, "好的，我觉得声纹绑定很实用。")
    }

    func testMOSSSegmentParserSalvagesUnclosedTrailingSegmentAndSkipsEmptyTags() {
        // Unclosed trailing segment aborted mid-repetition loop must salvage valid prefix
        let raw = "[0.20][S01]第一句正常结束。[2.50]\n[2.80][S02]我们先把接口调通，然后但是但是但是但是[12."
        let segs = MOSSTranscriber.parseSegments(raw, clipDurationSec: 10.0)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].text, "第一句正常结束。")
        XCTAssertEqual(segs[1].speakerTag, "S02")
        XCTAssertEqual(segs[1].startSec, 2.80, accuracy: 0.001)
        XCTAssertEqual(segs[1].endSec, 10.0, accuracy: 0.001)
        XCTAssertEqual(segs[1].text, "我们先把接口调通，然后但是")

        // Unclosed empty tag preceding a real segment must not swallow the real segment
        let withEmpty = "[1.00][S01]\n[2.10][S01][2.30][3.00][S02]这里有真实说话内容。[5.50]"
        let parsed = MOSSTranscriber.parseSegments(withEmpty, clipDurationSec: 10.0)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].speakerTag, "S02")
        XCTAssertEqual(parsed[0].text, "这里有真实说话内容。")
    }

    func testMOSSEmptyTagLoopAndPhraseRepetitionDetectors() {
        let emptyLoop = "[2.91][S01][3.13][3.81][S01][4.03][4.25][S01][4.94][5.10][S01][5.60][6.00][S01][6.40][7.00][S01][7.30]"
        XCTAssertTrue(MOSSTranscriber.hasEmptyTagLoop(emptyLoop))

        let unclosedEmptyLoop = "[1.0][S01]\n[2.0][S01]\n[3.0][S01]\n[4.0][S01]\n[5.0][S01]\n[6.0][S01]"
        XCTAssertTrue(MOSSTranscriber.hasEmptyTagLoop(unclosedEmptyLoop))

        let normalSpeech = "[0.15][S01]你好[1.20][1.30][S02][1.50][1.60][S02]在的[2.40]"
        XCTAssertFalse(MOSSTranscriber.hasEmptyTagLoop(normalSpeech))

        XCTAssertTrue(MOSSTranscriber.hasTrailingPhraseRepetition("前面是正常内容但是但是但是但是"))
        XCTAssertFalse(MOSSTranscriber.hasTrailingPhraseRepetition("哈哈哈今天真开心嗯嗯嗯"))
        XCTAssertEqual(MOSSTranscriber.stripTrailingRepetitionLoop("正常前半句，可以可以可以可以"), "正常前半句，可以")
    }

    func testReDimNetBucketSelection() {
        XCTAssertEqual(ReDimNetMelFrontend.selectBucket(forSampleCount: 16_000 * 2), 200)
        XCTAssertEqual(ReDimNetMelFrontend.selectBucket(forSampleCount: 16_000 * 4), 400)
        XCTAssertEqual(ReDimNetMelFrontend.selectBucket(forSampleCount: 16_000 * 6), 600)
    }

    func testBPEQwenTokenizerAddedAndSpecialTokens() throws {
        let mossDir = CoreMLBundleManager.defaultModelsRoot.appendingPathComponent("MOSSCoreML")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: mossDir.appendingPathComponent("vocab.json").path), "MOSSCoreML bundle missing")
        let tok = try BPEQwenTokenizer(directory: mossDir)
        let special = tok.encode("<|im_start|>user\n<|audio_start|><|audio_end|><|im_end|>")
        XCTAssertEqual(special.first, 151644, "Expected <|im_start|> token ID 151644")
        XCTAssertEqual(special.last, 151645, "Expected <|im_end|> token ID 151645")
        XCTAssertTrue(special.contains(151669) && special.contains(151670), "Missing <|audio_start|>(151669) / <|audio_end|>(151670) special tokens")

        let sample = "今天讨论 MoMo Agent 声纹识别与 CoreML 加速！"
        let ids = tok.encode(sample)
        XCTAssertFalse(ids.isEmpty)
        XCTAssertEqual(tok.decode(ids), sample)
    }

    func testMelFrontendsFiniteAndDeterministic() throws {
        let root = CoreMLBundleManager.defaultModelsRoot
        let mossMelURL = root.appendingPathComponent("MOSSCoreML/whisper_mel_filters_80x201.bin")
        let redimMelURL = root.appendingPathComponent("ReDimNet2Plus/mel_filterbank_72x256.bin")
        let redimWinURL = root.appendingPathComponent("ReDimNet2Plus/hamming_window_400.bin")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: mossMelURL.path) &&
            FileManager.default.fileExists(atPath: redimMelURL.path) &&
            FileManager.default.fileExists(atPath: redimWinURL.path),
            "Frontend filterbank assets missing"
        )
        let samples = (0..<32_000).map { i in Float(sin(Double(i) * 0.08)) * 0.25 }

        let wMel = try WhisperMelFrontend(melFiltersURL: mossMelURL)
        let w1 = wMel.extractChunk(samples[...])
        let w2 = wMel.extractChunk(samples[...])
        XCTAssertEqual(w1.count, 80 * 3000)
        XCTAssertEqual(w1, w2)
        XCTAssertTrue(w1.allSatisfy(\.isFinite))

        let rMel = try ReDimNetMelFrontend(melFilterbankURL: redimMelURL, windowURL: redimWinURL)
        let r1 = rMel.extractForBucket(samples, bucketFrames: 600)
        let r2 = rMel.extractForBucket(samples, bucketFrames: 600)
        XCTAssertEqual(r1.count, 72 * 600)
        XCTAssertEqual(r1, r2)
        XCTAssertTrue(r1.allSatisfy(\.isFinite))
    }

    func testSileroVADDeterminismAndPingPongReset() throws {
        let vadURL = CoreMLBundleManager.defaultModelsRoot.appendingPathComponent("SileroVAD/SileroVAD.mlmodelc")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: vadURL.path), "SileroVAD bundle missing")
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let zhWav = repoRoot.appendingPathComponent("Models/TestFixtures/zh.wav")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: zhWav.path), "zh.wav fixture missing")

        let decoded = try AudioDecoder.decodeFile(at: zhWav)
        let vad = SileroVADRunner(modelURL: vadURL)
        let r1 = vad.detectSpeech(samples: decoded.samples)
        let r2 = vad.detectSpeech(samples: decoded.samples)
        XCTAssertTrue(r1.hasSpeech)
        XCTAssertEqual(r1.speechSeconds, r2.speechSeconds, accuracy: 1e-6)
        XCTAssertEqual(r1.intervals.count, r2.intervals.count)
    }

    func testSileroVADAndReDimNetCoreMLRealAudio() throws {
        let modelsRoot = CoreMLBundleManager.defaultModelsRoot
        let mgr = CoreMLBundleManager(modelsRoot: modelsRoot, idleEvictionSeconds: 0)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let zhWav = repoRoot.appendingPathComponent("Models/TestFixtures/zh.wav")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: zhWav.path), "zh.wav fixture missing")

        let decoded = try AudioDecoder.decodeFile(at: zhWav)
        XCTAssertEqual(decoded.sampleRate, 16_000)
        XCTAssertGreaterThan(decoded.durationSeconds, 2.0)

        let vad = mgr.getVAD()
        let vadRes = vad.detectSpeech(samples: decoded.samples)
        XCTAssertTrue(vadRes.hasSpeech)
        XCTAssertGreaterThan(vadRes.speechSeconds, 1.0)

        if mgr.redimnetAvailable {
            let enc = try mgr.getReDimNet()
            XCTAssertEqual(enc.acceleratorMask, 1, "ReDimNet2+ should run on ANE/GPU")
            let emb1 = try enc.extractEmbedding(samples: decoded.samples, vad: vad)
            XCTAssertEqual(emb1.embedding.count, 192)
            let norm = sqrt(emb1.embedding.reduce(0.0) { $0 + Double($1) * Double($1) })
            XCTAssertEqual(norm, 1.0, accuracy: 1e-4)

            // Same speaker split into two slices should have high self-similarity
            let half = decoded.samples.count / 2
            let firstHalf = Array(decoded.samples[0..<half])
            let secondHalf = Array(decoded.samples[half..<decoded.samples.count])
            if Double(firstHalf.count) / 16_000.0 >= 1.6 && Double(secondHalf.count) / 16_000.0 >= 1.6 {
                let eA = try enc.extractEmbedding(samples: firstHalf, vad: nil, requireMinSeconds: 1.0)
                let eB = try enc.extractEmbedding(samples: secondHalf, vad: nil, requireMinSeconds: 1.0)
                let sim = ReDimNetVoiceEncoder.cosineSimilarity(eA.embedding, eB.embedding)
                XCTAssertGreaterThan(sim, 0.55, "Same-speaker halves cosine too low: \(sim)")
            }
        }

        if mgr.mossAvailable {
            let moss = try mgr.getMOSS()
            XCTAssertEqual(moss.acceleratorMask, 3, "MOSS encoder and decoder should both run on ANE/GPU")
            let tx1 = try moss.transcribe(samples: decoded.samples)
            XCTAssertFalse(tx1.rawText.isEmpty)
            XCTAssertFalse(tx1.segments.isEmpty)

            // Exercise Dual-KV short -> long -> short exclusive MLState switching when Dual-KV bundle is installed
            if moss.shortKvLen > 0 {
                var longSamples = decoded.samples
                longSamples.append(contentsOf: [Float](repeating: 0, count: 16_000 * 80)) // ~85.6s -> forces 4096 KV slot
                let txLong = try moss.transcribe(samples: longSamples)
                XCTAssertFalse(txLong.rawText.isEmpty)
                let tx2 = try moss.transcribe(samples: decoded.samples)
                XCTAssertEqual(tx2.rawText, tx1.rawText, "Dual-KV short->long->short round-trip must be deterministic")
            }
        }
    }

    func testLoopbackHTTPServerHealthAndEmbed() async throws {
        let mgr = CoreMLBundleManager(modelsRoot: CoreMLBundleManager.defaultModelsRoot, idleEvictionSeconds: 0)
        let port = UInt16.random(in: 24000...29000)
        let token = "test-secret-token"
        let server = MacSpeechHTTPServer(port: port, authToken: token, bundleManager: mgr)
        try server.start()
        defer { server.stop() }

        let url = URL(string: "http://127.0.0.1:\(port)/internal/v1/health")!
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (bodyData, resp) = try await URLSession.shared.data(for: req)
        let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
        XCTAssertEqual(statusCode, 200)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertNotNil(obj["models_root"])
        XCTAssertNotNil(obj["redimnet_available"])
        XCTAssertEqual(obj["silero_available"] as? Bool, true)
    }

    func testStatusVADHealthAndUnloadDoNotBlockDuringSlowMOSSLoad() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-bundle-lock-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Seed minimal marker files so `mossAvailable` returns true and `getMOSS()` enters `mossLoader`.
        let mossRequired = [
            "MOSSCoreML/MOSSAudioEncoder.mlmodelc/weights/weight.bin",
            "MOSSCoreML/MOSSDecoder.mlmodelc/weights/weight.bin",
            "MOSSCoreML/embedding.int8.bin",
            "MOSSCoreML/moss_coreml_config.json",
            "MOSSCoreML/whisper_mel_filters_80x201.bin",
            "MOSSCoreML/vocab.json",
            "MOSSCoreML/merges.txt",
        ]
        for rel in mossRequired {
            let fileURL = tmpDir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("stub".utf8).write(to: fileURL)
        }

        let enteredMOSSLoad = DispatchSemaphore(value: 0)
        let releaseMOSSLoad = DispatchSemaphore(value: 0)
        let finishedMOSSLoad = DispatchSemaphore(value: 0)

        let mgr = CoreMLBundleManager(
            modelsRoot: tmpDir,
            idleEvictionSeconds: 0,
            mossLoader: { _ in
                enteredMOSSLoad.signal()
                _ = releaseMOSSLoad.wait(timeout: .now() + 10)
                throw SpeechEngineError.inferenceFailed("simulated slow MOSS compile")
            }
        )

        let port = UInt16.random(in: 24000...29000)
        let server = MacSpeechHTTPServer(port: port, authToken: "lock-test", bundleManager: mgr)
        try server.start()
        defer { server.stop() }

        DispatchQueue.global(qos: .utility).async {
            _ = try? mgr.getMOSS()
            finishedMOSSLoad.signal()
        }

        XCTAssertEqual(enteredMOSSLoad.wait(timeout: .now() + 5), .success, "MOSS loader should have started")

        // 1. `status()` must NOT block while `getMOSS()` is compiling/loading.
        let t0 = Date()
        let st = mgr.status()
        let statusElapsed = Date().timeIntervalSince(t0)
        XCTAssertTrue(st.mossAvailable)
        XCTAssertFalse(st.mossLoaded)
        XCTAssertLessThan(statusElapsed, 0.5, "status() blocked on slow MOSS load (\(statusElapsed)s)")

        // 2. `getVAD()` must NOT head-of-line block behind `getMOSS()`.
        let t1 = Date()
        let vad = mgr.getVAD()
        let vadElapsed = Date().timeIntervalSince(t1)
        XCTAssertFalse(vad.usesCoreML)
        XCTAssertLessThan(vadElapsed, 0.5, "getVAD() blocked on slow MOSS load (\(vadElapsed)s)")

        // 3. `unloadHeavyModels()` must NOT block while `getMOSS()` is in flight.
        let t2 = Date()
        mgr.unloadHeavyModels()
        let unloadElapsed = Date().timeIntervalSince(t2)
        XCTAssertLessThan(unloadElapsed, 0.5, "unloadHeavyModels() blocked on slow MOSS load (\(unloadElapsed)s)")

        // 4. `/internal/v1/health` must respond immediately while `getMOSS()` is blocked.
        let healthStart = Date()
        let url = URL(string: "http://127.0.0.1:\(port)/internal/v1/health")!
        let (_, resp) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertLessThan(Date().timeIntervalSince(healthStart), 1.0, "/internal/v1/health blocked on slow MOSS load")

        releaseMOSSLoad.signal()
        XCTAssertEqual(finishedMOSSLoad.wait(timeout: .now() + 5), .success)
    }

    func testUnloadAllDuringInFlightVADLoadDoesNotCacheStaleHandle() throws {
        final class LockedBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: T
            init(_ initial: T) { self.storage = initial }
            func withLock<R>(_ body: (inout T) -> R) -> R {
                lock.lock()
                defer { lock.unlock() }
                return body(&storage)
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-bundle-gen-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let enteredLoad = DispatchSemaphore(value: 0)
        let releaseLoad = DispatchSemaphore(value: 0)
        let finishedLoad = DispatchSemaphore(value: 0)
        let loadCalls = LockedBox(0)

        let mgr = CoreMLBundleManager(
            modelsRoot: tmpDir,
            idleEvictionSeconds: 0,
            vadLoader: { url in
                let callNumber = loadCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if callNumber == 1 {
                    enteredLoad.signal()
                    _ = releaseLoad.wait(timeout: .now() + 10)
                }
                return SileroVADRunner(modelURL: url)
            }
        )

        let firstRunnerBox = LockedBox<SileroVADRunner?>(nil)
        DispatchQueue.global(qos: .utility).async {
            let runner = mgr.getVAD()
            firstRunnerBox.withLock { $0 = runner }
            finishedLoad.signal()
        }

        XCTAssertEqual(enteredLoad.wait(timeout: .now() + 5), .success)
        // Evict while the first load is in flight; this bumps `vadGeneration`.
        mgr.unloadAll()
        releaseLoad.signal()
        XCTAssertEqual(finishedLoad.wait(timeout: .now() + 5), .success)
        let firstRunner = firstRunnerBox.withLock { $0 }
        XCTAssertNotNil(firstRunner)

        // Because `unloadAll()` bumped `vadGeneration`, the stale runner must not have been cached,
        // so the next `getVAD()` must invoke `vadLoader` a second time.
        let secondRunner = mgr.getVAD()
        XCTAssertFalse(secondRunner === firstRunner)
        XCTAssertEqual(loadCalls.withLock { $0 }, 2)
    }
}
