import CryptoKit
import Foundation
import XCTest
import MoMoAgentClient
import MoMoArchive
import MoMoContracts
import MoMoRecording
@testable import MoMoAgent

/// Matt Pocock TDD Vertical-Slice Robustness Tests for iPhone -> Mac Audio Transfer Seams.
///
/// Exercises REAL `ArchiveStore`, REAL `AudioUploadCoordinator`, REAL `PhoneContextDelivery`,
/// and REAL `AgentClient` with ONLY the external HTTP wire boundary stubbed via `URLProtocol`.
@MainActor
final class MacAudioTransferRobustnessTests: XCTestCase {
    private final class StubHTTPProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var handler: (@Sendable (URLRequest, Data) -> (Int, [String: String], Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 16_384)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buf, maxLength: buf.count)
                    if read > 0 { body.append(buf, count: read) } else { break }
                }
            }
            let (status, headers, data) = Self.handler?(request, body) ?? (500, [:], Data())
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "http://127.0.0.1:9999")!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeStubClient(
        handler: @escaping @Sendable (URLRequest, Data) -> (Int, [String: String], Data)
    ) throws -> AgentClient {
        StubHTTPProtocol.handler = handler
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubHTTPProtocol.self]
        return try AgentClient(
            baseURL: URL(string: "http://127.0.0.1:19876/context")!,
            credential: "test-token-1234",
            assistantID: UUID(),
            configuration: cfg
        )
    }

    func testSpeechSettingsProbeDistinguishesFailedRequestsFromEngineHealthAndRecovers() async throws {
        let failing = try makeStubClient { _, _ in (503, [:], Data()) }
        let probe = MacSpeechStatusProbe(client: failing)
        XCTAssertEqual(probe.state, .checking)
        XCTAssertNil(probe.lastResponseAt)
        _ = try? await probe.refresh()
        guard case .failed = probe.state else { return XCTFail("A finished failure must leave the checking state") }

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let settings = try JSONSerialization.jsonObject(with: encoder.encode(MacSpeechSettings()))
        for reachable in [false, nil, true] as [Bool?] {
            var response: [String: Any] = [
                "settings": settings,
                "queue": ["pending": 0, "processing": 0, "done": 1, "silent": 0, "failed": 0],
                "storage": ["chunk_count": 1, "total_bytes": 100, "total_mb": 0.01],
                "voiceprint_count": 0,
            ]
            if let reachable { response["engine"] = ["reachable": reachable] }
            let body = try JSONSerialization.data(withJSONObject: response)
            StubHTTPProtocol.handler = { request, _ in
                XCTAssertEqual(request.url?.path, "/context/v1/transcription/status")
                return (200, ["Content-Type": "application/json"], body)
            }
            _ = try await probe.refresh(force: true)
            guard case .connected(let status) = probe.state else { return XCTFail("Mac replied to the authenticated request") }
            XCTAssertEqual(status.engine?.reachable, reachable)
        }
        let lastResponse = try XCTUnwrap(probe.lastResponseAt)
        StubHTTPProtocol.handler = { _, _ in (503, [:], Data()) }
        _ = try? await probe.refresh(force: true)
        guard case .failed = probe.state else { return XCTFail("Report the latest failure") }
        XCTAssertEqual(probe.lastResponseAt, lastResponse)
    }

    func testConcurrentStatusRefreshesShareOneRequestAndReuseTheReply() async throws {
        let entered = expectation(description: "Mac received one status request")
        entered.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let settings = try JSONSerialization.jsonObject(with: encoder.encode(MacSpeechSettings()))
        let response = try JSONSerialization.data(withJSONObject: [
            "settings": settings, "voiceprint_count": 0,
            "queue": ["pending": 0, "processing": 0, "done": 0, "silent": 0, "failed": 0],
            "storage": ["chunk_count": 0, "total_bytes": 0, "total_mb": 0],
        ])
        let client = try makeStubClient { _, _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return (200, [:], response)
        }
        let probe = MacSpeechStatusProbe(client: client)
        let background = Task { try await probe.refresh() }
        await fulfillment(of: [entered], timeout: 2)
        let joining = expectation(description: "Settings join the pending request")
        let settingsPage = Task {
            joining.fulfill()
            return try await probe.refresh(force: true)
        }
        await fulfillment(of: [joining], timeout: 2)
        background.cancel()
        release.signal()
        _ = try await settingsPage.value
        let received = try XCTUnwrap(probe.lastResponseAt)
        StubHTTPProtocol.handler = { _, _ in (503, [:], Data()) }
        _ = try await probe.refresh()
        XCTAssertEqual(probe.lastResponseAt, received)
        _ = try? await probe.refresh(force: true)
        guard case .failed = probe.state else { return XCTFail("Explicit retry must contact the Mac") }
    }

    func testLostUploadReceiptIsRecoveredOnlyForVerifiedMatchingAudio() async throws {
        enum Reply: CaseIterable { case verified, legacy, missingFile, wrongHash, wrongSource }
        for reply in Reply.allCases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            addTeardownBlock { try? FileManager.default.removeItem(at: root) }
            let device = UUID()
            let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
            let session = UUID()
            let chunk = try await stagePCMChunk(in: archive, root: root, sessionID: session, seconds: 1, wallClock: Date())
            let id = chunk.chunkID.uuidString.lowercased()
            let source = "\(archive.libraryInstanceID.uuidString.lowercased())/\(session.uuidString.lowercased())"
            let sent = expectation(description: "Audio payloads for \(reply)")
            sent.expectedFulfillmentCount = reply == .verified ? 1 : 2
            sent.assertForOverFulfill = true
            let checked = expectation(description: "One disk verification after the lost reply")
            checked.assertForOverFulfill = true
            let client = try makeStubClient { request, body in
                if request.url?.lastPathComponent == "chunks" {
                    sent.fulfill()
                    XCTAssertEqual(Self.sha256Hex(body), chunk.sha256)
                    return (503, [:], Data())
                }
                return (200, [:], Data(#"{"revision":1,"items":[]}"#.utf8))
            }
            let probe = MacSpeechStatusProbe(client: client)
            let first = AudioUploadCoordinator(archive: archive, deviceID: device, speechStatusProvider: { probe })
            await first.drainUploadQueue()
            XCTAssertEqual(first.failedCount, 1)
            try await archive.resetTransientMacAudioUploadBackoff()

            StubHTTPProtocol.handler = { request, body in
                let path = request.url?.lastPathComponent
                if path == "batch-status" {
                    let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                    if payload?["verify_files"] as? Bool == true {
                        checked.fulfill()
                        XCTAssertEqual(payload?["chunk_ids"] as? [String], [id])
                    }
                    var entry: [String: Any] = ["uploaded": true, "sha256": reply == .wrongHash ? "wrong" : chunk.sha256]
                    if reply != .legacy && reply != .missingFile {
                        entry["verified_source_id"] = reply == .wrongSource ? "other/session" : source
                    }
                    var result: [String: Any] = ["statuses": [id: entry]]
                    if reply != .legacy { result["files_verified"] = true }
                    return (200, [:], try! JSONSerialization.data(withJSONObject: result))
                }
                if path == "chunks" {
                    sent.fulfill()
                    let receipt: [String: Any] = [
                        "accepted": true, "deduplicated": true, "chunk_id": id, "source_id": source,
                        "sha256": Self.sha256Hex(body), "transcription_status": "pending",
                    ]
                    return (200, [:], try! JSONSerialization.data(withJSONObject: receipt))
                }
                return (200, [:], Data(#"{"revision":1,"items":[]}"#.utf8))
            }
            let restarted = AudioUploadCoordinator(archive: archive, deviceID: device, speechStatusProvider: { probe })
            await restarted.drainUploadQueue()
            await fulfillment(of: [sent, checked], timeout: 2)
            XCTAssertEqual(restarted.uploadedCount, 1)
            XCTAssertEqual(restarted.failedCount, 0)
        }
    }

    // Run with Tests/Support/run-audio-receipt-e2e.py against the Mac access and context services.
    func testLostReceiptOverRealMacConnection() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["MOMO_RECEIPT_E2E_URL"], let key = env["MOMO_RECEIPT_E2E_KEY"] else {
            throw XCTSkip("Requires the Mac receipt fault fixture")
        }
        let client = try AgentClient(baseURL: try XCTUnwrap(URL(string: endpoint)),
                                     credential: key, assistantID: UUID())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let device = UUID()
        let session = UUID()
        let clock = Date().addingTimeInterval(-3600)
        let checkPlayback = env["MOMO_PLAYBACK_E2E"] == "1"
        do {
            let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
            _ = try await stagePCMChunk(in: archive, root: root, sessionID: session, seconds: checkPlayback ? 20 : 2, wallClock: clock)
            let probe = MacSpeechStatusProbe(client: client)
            let uploader = AudioUploadCoordinator(archive: archive, deviceID: device, speechStatusProvider: { probe })
            await uploader.drainUploadQueue()
            XCTAssertEqual(uploader.failedCount, 1, "The first reply was lost after the Mac committed the file")
            XCTAssertEqual(uploader.uploadedCount, 0)
        }
        let reopened = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        try await reopened.resetTransientMacAudioUploadBackoff()
        let probe = MacSpeechStatusProbe(client: client)
        let uploader = AudioUploadCoordinator(archive: reopened, deviceID: device, speechStatusProvider: { probe })
        await uploader.drainUploadQueue()
        let counts = try await reopened.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 1)
        XCTAssertEqual(counts.failed, 0)
        guard checkPlayback else { return }
        let spans = [3.0, 13.0].map { offset in
            MacRemoteTranscriptSpanInput(id: UUID(), text: "Test sentence", recordedAt: clock.addingTimeInterval(offset),
                endAt: clock.addingTimeInterval(offset + 0.75), speaker: nil, isOwner: false, timezoneOffset: 28800)
        }
        try await reopened.cacheMacRemoteTranscript(sessionID: session, spans: spans, macGeneration: 0, macVersion: 1)
        let reclaimed = try await reopened.pruneUploadedMacAudio(keepRecentSeconds: 0, maxUploadedLocalBytes: 0, limit: 2)
        XCTAssertEqual(reclaimed.count, 1)
        let snapshot = try await reopened.transcriptSnapshot(sessionID: session)
        XCTAssertTrue(snapshot.locations.values.allSatisfy(\.audioAvailable))
        XCTAssertEqual(snapshot.document.spans.count, 2)
        let sources = snapshot.document.spans.map { snapshot.document.source(for: $0) }
        let window = try await reopened.timelineWindow(containing: sources[0])
        XCTAssertEqual(window?.paragraphs.filter(\.audioAvailable).count, 2)
        let player = AudioPlaybackController(archive: reopened)
        player.remoteClientProvider = { client }
        try await player.playRecording(sessionID: session, generation: snapshot.document.generation)
        XCTAssertEqual(player.playbackState, .playing)
        for source in sources {
            try await player.toggle(source)
            XCTAssertEqual(player.activeTarget, .transcript(source))
            XCTAssertEqual(player.snapshot?.duration ?? 0, 0.75, accuracy: 0.01)
        }
        for _ in 0..<50 where player.playbackState == .playing { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(player.playbackState, .ended)
        XCTAssertEqual(player.snapshot?.position ?? 0, 0.75, accuracy: 0.01)
        await player.stop()

    }

    func testStatusResponsePreservesScheduledUploadRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        let now = Date()
        let chunk = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now)
        try await archive.markMacAudioChunkFailed(chunkID: chunk.chunkID, error: "timeout", now: now, retryDelay: 3600)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let settings = try JSONSerialization.jsonObject(with: encoder.encode(MacSpeechSettings()))
        let status = try JSONSerialization.data(withJSONObject: [
            "settings": settings,
            "queue": ["pending": 0, "processing": 0, "done": 1, "silent": 0, "failed": 0],
            "storage": ["chunk_count": 1, "total_bytes": 100, "total_mb": 0.01],
            "voiceprint_count": 0,
        ])
        let client = try makeStubClient { request, _ in
            switch request.url?.lastPathComponent {
            case "sources": return (200, [:], Data(#"{"revision":1,"items":[]}"#.utf8))
            case "status": return (200, [:], status)
            default: return (503, [:], Data())
            }
        }
        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.refreshCounts()
        XCTAssertEqual(uploader.failedCount, 1)
        await uploader.syncRemoteTranscriptsFromMac()
        XCTAssertNotNil(uploader.macStatus)
        let dueNow = try await archive.pendingMacAudioUploads(limit: 1)
        let dueLater = try await archive.pendingMacAudioUploads(limit: 1, now: now.addingTimeInterval(3601))
        XCTAssertTrue(dueNow.isEmpty)
        XCTAssertEqual(dueLater.first?.chunkID, chunk.chunkID)
    }

    private func stagePCMChunk(
        in archive: ArchiveStore,
        root: URL,
        sessionID: UUID,
        seconds: Int,
        wallClock: Date
    ) async throws -> (chunkID: UUID, sha256: String, byteCount: Int64) {
        let frames = seconds * 16_000
        var writer = try PCM16SegmentWriter(
            directory: root.appendingPathComponent("writer-\(UUID().uuidString)"),
            sessionID: sessionID,
            epochID: UUID(),
            sourceDeviceID: UUID(),
            sourceBuild: "robustness-tdd",
            sourceKind: .watch,
            targetFrames: frames,
            wallClockAnchor: wallClock,
            timezoneOffset: 28_800
        )
        // Non-silent 440 Hz sine wave so AAC encoder and VAD see valid audio
        var pcm = [Int16](repeating: 0, count: frames)
        for i in 0..<frames {
            pcm[i] = Int16(sin(Double(i) * 2.0 * .pi * 440.0 / 16_000.0) * 12_000.0)
        }
        let produced = try XCTUnwrap(writer.append(pcm).first)
        let res = try await archive.commitReceivedChunk(
            archive.inbox.preserve(fileURL: produced.audioURL, envelope: produced.envelope)
        )
        switch res {
        case .accepted(let receipt), .restored(let receipt), .duplicate(let receipt):
            _ = try await archive.applyReceipts([ReceiptApplied(receipt: receipt)])
        default:
            XCTFail("Expected accepted chunk, got \(res)")
        }
        return (
            produced.envelope.manifest.chunkID,
            produced.envelope.manifest.audioSHA256,
            produced.envelope.manifest.byteCount
        )
    }

    nonisolated private static func decodeMeta(from request: URLRequest) -> [String: Any]? {
        guard let b64 = request.value(forHTTPHeaderField: "X-MoMo-Chunk-Meta"),
              let raw = Data(base64Encoded: b64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
    }

    nonisolated private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Slice 2: A newest poison chunk returning HTTP 422 MUST NOT head-of-line block older healthy chunks,
    /// and MUST be marked permanently failed so it does not spin forever.
    func testSlice2PoisonChunkDoesNotHeadOfLineBlockOlderHealthyChunk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoSlice2-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)

        let older = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: Date().addingTimeInterval(-120))
        // Slight pause so newer chunk has strictly greater sealed_at and lands at the head of pending queue
        try await Task.sleep(for: .milliseconds(30))
        let poison = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: Date().addingTimeInterval(-60))

        let poisonID = poison.chunkID.uuidString.lowercased()
        let client = try makeStubClient { req, body in
            guard req.url?.path.hasSuffix("/v1/audio/chunks") == true else {
                return (200, ["Content-Type": "application/json"], Data("{\"settings\":{\"enabled\":true,\"paused\":false,\"vad_threshold\":0.45,\"speaker_lock_threshold\":0.56,\"speaker_lock_margin\":0.08,\"window_max_seconds\":180,\"window_flush_silence_seconds\":12,\"language_hint\":\"auto\",\"custom_hotwords\":[],\"audio_retention_days\":30,\"audio_max_gb\":10.0,\"auto_enroll_from_confirm\":true},\"queue\":{\"pending\":0,\"processing\":0,\"done\":0,\"silent\":0,\"failed\":0},\"storage\":{\"chunk_count\":0,\"total_bytes\":0,\"total_mb\":0},\"voiceprint_count\":0}".utf8))
            }
            let meta = Self.decodeMeta(from: req) ?? [:]
            let cid = (meta["chunk_id"] as? String ?? "").lowercased()
            if cid == poisonID {
                let err = Data("{\"error\":{\"code\":\"invalid_audio\",\"message\":\"Corrupt container\"}}".utf8)
                return (422, ["Content-Type": "application/json"], err)
            }
            let actualSha = Self.sha256Hex(body)
            let lib = meta["library_id"] as? String ?? ""
            let sess = meta["session_id"] as? String ?? ""
            let receipt: [String: Any] = [
                "accepted": true,
                "deduplicated": false,
                "chunk_id": cid,
                "source_id": "\(lib)/\(sess)",
                "sha256": actualSha,
                "transcription_status": "pending",
            ]
            return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: receipt))
        }

        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.drainUploadQueue()

        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 1, "Older healthy chunk must still upload even when newest chunk returns 422!")
        XCTAssertEqual(counts.permanentFailed, 1, "HTTP 422 chunk must be marked permanently failed")
        XCTAssertEqual(counts.pending, 0)
    }

    /// Slice 3 (iPhone side): A receipt with a mismatched SHA-256 MUST be rejected so local audio
    /// is never marked uploaded or eligible for retention pruning.
    func testSlice3TamperedReceiptSHA256IsRejectedAndProtectsLocalAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoSlice3-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        let chunk = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: Date().addingTimeInterval(-60))

        let client = try makeStubClient { req, _ in
            let meta = Self.decodeMeta(from: req) ?? [:]
            let cid = (meta["chunk_id"] as? String ?? "").lowercased()
            let receipt: [String: Any] = [
                "accepted": true,
                "deduplicated": false,
                "chunk_id": cid,
                "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                "sha256": String(repeating: "0", count: 64), // Tampered / mismatched SHA-256!
                "transcription_status": "pending",
            ]
            return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: receipt))
        }

        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.drainUploadQueue()

        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 0, "Tampered SHA-256 receipt must NEVER mark chunk uploaded!")
        let pruned = try await archive.applyRetention(now: Date().addingTimeInterval(40 * 86_400), replayFloors: [:], limit: 16)
        XCTAssertTrue(pruned.isEmpty, "Retention must continue protecting local audio after rejected receipt")
        XCTAssertFalse(chunk.sha256.isEmpty)
    }

    /// Slice 5: Synced source revisions MUST persist across coordinator restarts so reopening the app
    /// does not re-download unchanged historical transcripts from Mac.
    func testSlice5KnownSourceRevisionsPersistAcrossCoordinatorRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoSlice5-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        let sessionID = UUID()
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: sessionID, seconds: 1, wallClock: Date().addingTimeInterval(-60))

        let sourceID = "\(archive.libraryInstanceID.uuidString.lowercased())/\(sessionID.uuidString.lowercased())"
        let revision = "1:2:abcdef:0"
        let spanID = UUID().uuidString.lowercased()
        let recordedAt = Date().addingTimeInterval(-60).timeIntervalSince1970

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var sourceTextFetches = 0
            func inc() { lock.withLock { sourceTextFetches += 1 } }
            var value: Int { lock.withLock { sourceTextFetches } }
        }
        let counter = Counter()

        let client = try makeStubClient { req, _ in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/v1/transcription/status") {
                return (200, ["Content-Type": "application/json"], Data("{\"settings\":{\"enabled\":true,\"paused\":false,\"vad_threshold\":0.45,\"speaker_lock_threshold\":0.56,\"speaker_lock_margin\":0.08,\"window_max_seconds\":180,\"window_flush_silence_seconds\":12,\"language_hint\":\"auto\",\"custom_hotwords\":[],\"audio_retention_days\":30,\"audio_max_gb\":10.0,\"auto_enroll_from_confirm\":true},\"queue\":{\"pending\":0,\"processing\":0,\"done\":1,\"silent\":0,\"failed\":0},\"storage\":{\"chunk_count\":1,\"total_bytes\":1000,\"total_mb\":0.01},\"voiceprint_count\":0}".utf8))
            }
            if path.hasSuffix("/v1/sources") {
                let body: [String: Any] = [
                    "revision": 1,
                    "items": [[
                        "id": sourceID,
                        "revision": revision,
                        "text_sha256": "abcdef",
                        "total_characters": 10,
                        "preview": "测试持久化",
                        "recorded_at": recordedAt,
                    ]],
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            if path.hasSuffix("/v1/source/delta") {
                return (404, [:], Data())
            }
            if path.hasSuffix("/v1/source") {
                counter.inc()
                let body: [String: Any] = [
                    "source_id": sourceID,
                    "source_revision": revision,
                    "text_sha256": "abcdef",
                    "offset": 0,
                    "end": 10,
                    "total_characters": 10,
                    "truncated": false,
                    "text": "[我] 测试持久化",
                    "spans": [[
                        "id": spanID,
                        "recorded_at": recordedAt,
                        "end_at": recordedAt + 0.8,
                        "text": "[我] 测试持久化",
                        "speaker": "我",
                        "is_owner": true,
                        "timezone_offset": 28_800,
                        "citation_url": "momoagent://source/\(sessionID.uuidString.lowercased())/\(spanID)?version=2&generation=1",
                    ]],
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            return (200, ["Content-Type": "application/json"], Data("{}".utf8))
        }

        // First app session pulls the transcript once.
        let uploader1 = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader1.syncRemoteTranscriptsFromMac(force: false)
        XCTAssertEqual(counter.value, 1)

        // Simulate app restart with a brand-new AudioUploadCoordinator instance on the same ArchiveStore.
        let uploader2 = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader2.syncRemoteTranscriptsFromMac(force: false)
        XCTAssertEqual(counter.value, 1, "Restarted AudioUploadCoordinator must NOT re-download unchanged source revision!")
    }

    /// Slice 6: Oversized PCM16 WAV chunks (> 460 KB, exceeding Relay's 512 KB cap) MUST be automatically
    /// transcoded to compact 16 kHz mono AAC (< 250 KB) with matching SHA-256 before uploading.
    func testSlice6OversizedPCM16ChunkAutoTranscodesToRelaySafeAACBeforeUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoSlice6-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)

        // 30s of 16 kHz mono PCM16 WAV is ~960 KB (exceeds Relay's 512 KB hard cap!)
        let bigChunk = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 30, wallClock: Date().addingTimeInterval(-60))
        XCTAssertGreaterThan(bigChunk.byteCount, 512 * 1024, "Test precondition: raw PCM16 chunk must exceed 512 KB")

        final class Captured: @unchecked Sendable {
            private let lock = NSLock()
            var bodySize = 0
            var codec = ""
            var contentType = ""
            var shaMatchesBody = false
            func record(size: Int, codec: String, contentType: String, shaMatches: Bool) {
                lock.withLock {
                    self.bodySize = size
                    self.codec = codec
                    self.contentType = contentType
                    self.shaMatchesBody = shaMatches
                }
            }
        }
        let captured = Captured()

        let client = try makeStubClient { req, body in
            guard req.url?.path.hasSuffix("/v1/audio/chunks") == true else {
                return (200, ["Content-Type": "application/json"], Data("{\"settings\":{\"enabled\":true,\"paused\":false,\"vad_threshold\":0.45,\"speaker_lock_threshold\":0.56,\"speaker_lock_margin\":0.08,\"window_max_seconds\":180,\"window_flush_silence_seconds\":12,\"language_hint\":\"auto\",\"custom_hotwords\":[],\"audio_retention_days\":30,\"audio_max_gb\":10.0,\"auto_enroll_from_confirm\":true},\"queue\":{\"pending\":0,\"processing\":0,\"done\":0,\"silent\":0,\"failed\":0},\"storage\":{\"chunk_count\":0,\"total_bytes\":0,\"total_mb\":0},\"voiceprint_count\":0}".utf8))
            }
            let meta = Self.decodeMeta(from: req) ?? [:]
            let actualSha = Self.sha256Hex(body)
            let metaSha = (meta["sha256"] as? String ?? "").lowercased()
            captured.record(
                size: body.count,
                codec: meta["codec"] as? String ?? "",
                contentType: req.value(forHTTPHeaderField: "Content-Type") ?? "",
                shaMatches: actualSha == metaSha
            )
            // Enforce Relay's 512 KB body limit!
            if body.count > 512 * 1024 {
                return (413, ["Content-Type": "application/json"], Data("{\"error\":{\"code\":\"too_large\",\"message\":\"Request body exceeds relay limit\"}}".utf8))
            }
            let receipt: [String: Any] = [
                "accepted": true,
                "deduplicated": false,
                "chunk_id": (meta["chunk_id"] as? String ?? "").lowercased(),
                "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                "sha256": actualSha,
                "transcription_status": "pending",
            ]
            return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: receipt))
        }

        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.drainUploadQueue()

        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 1, "Oversized PCM16 chunk must transcode to AAC and succeed within Relay 512 KB cap!")
        XCTAssertLessThan(captured.bodySize, 250 * 1024, "30s AAC upload should be < 250 KB")
        XCTAssertEqual(captured.codec, "aac")
        XCTAssertEqual(captured.contentType, "audio/mp4")
        XCTAssertTrue(captured.shaMatchesBody, "Transcoded AAC header SHA-256 must match actual transmitted bytes")
    }

    /// Slice 2 (401 auth): HTTP 401 triggers `onAuthenticationRequired`, halts pass cleanly,
    /// and does NOT permanently poison the chunk so re-pairing can resume uploading it.
    func testSlice2Unauthorized401TriggersAuthCallbackWithoutPoisoningChunk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoSlice2Auth-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: Date().addingTimeInterval(-60))

        let client = try makeStubClient { _, _ in
            (401, ["Content-Type": "application/json"], Data("{\"error\":{\"code\":\"unauthorized\",\"message\":\"Device revoked\"}}".utf8))
        }

        var authCallbackCount = 0
        let uploader = AudioUploadCoordinator(
            archive: archive,
            deviceID: deviceID,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe },
            onAuthenticationRequired: { _ in authCallbackCount += 1 }
        )
        await uploader.drainUploadQueue()

        XCTAssertEqual(authCallbackCount, 1, "HTTP 401 must surface authentication failure immediately")
        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.permanentFailed, 0, "401 must NOT permanently fail the audio chunk")
        XCTAssertEqual(counts.failed, 1)
    }

    func testBackgroundDownloadResumesAfterRestartWhileUploadsFail() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let device = UUID(), session = UUID()
        let date = Date().addingTimeInterval(-60)
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: session, seconds: 1, wallClock: date)
        let source = "\(archive.libraryInstanceID.uuidString.lowercased())/\(session.uuidString.lowercased())"
        let revision = "1:2:abc:0"
        let spanIDs = [UUID().uuidString, UUID().uuidString]

        for pass in 1...2 {
            let store = try ArchiveStore(rootURL: root, receiverDeviceID: device)
            let client = try makeStubClient { request, _ in
                let url = request.url!
                var body: [String: Any]
                switch url.lastPathComponent {
                case "delta":
                    return (404, [:], Data())
                case "sources":
                    body = ["revision": 2, "items": [["id": source, "revision": revision, "text_sha256": "abc",
                            "total_characters": 6, "preview": "", "recorded_at": date.timeIntervalSince1970]]]
                case "source":
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                    let offset = Int(query?.first { $0.name == "offset" }?.value ?? "0")
                    if pass == 1 && offset == 3 { return (503, [:], Data()) }
                    if pass == 2 && offset == 0 {
                        XCTFail("The second launch requested the first page again")
                        return (409, [:], Data())
                    }
                    let index = offset == 0 ? 0 : 1
                    let text = index == 0 ? "one" : "two"
                    body = ["source_revision": revision, "offset": index * 3, "end": (index + 1) * 3,
                            "total_characters": 6, "text": "", "spans": [["id": spanIDs[index], "text": text,
                            "recorded_at": date.timeIntervalSince1970 + Double(index) * 0.5]]]
                    if index == 0 { body["next_offset"] = 3 }
                case "batch-status": body = ["statuses": [:]]
                default: return (503, [:], Data())
                }
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            let probe = MacSpeechStatusProbe(client: client)
            let uploader = AudioUploadCoordinator(archive: store, deviceID: device, speechStatusProvider: { probe })
            _ = try? await uploader.deliverInBackgroundPass()
            let pages = try await store.macTranscriptDownloadPages(sourceID: source, revision: revision)
            let revisions = try await store.macSyncedSourceRevisions()
            if pass == 1 {
                XCTAssertEqual(pages.map(\.nextOffset), [3])
                XCTAssertNil(revisions[source])
            } else {
                XCTAssertTrue(pages.isEmpty)
                XCTAssertEqual(revisions[source], revision)
                let snapshot = try await store.transcriptSnapshot(sessionID: session)
                XCTAssertEqual(snapshot.document.spans.map(\.text), ["one", "two"])
            }
        }
    }

    /// Slice 5 (Background delivery budget ownership & failure propagation): When Mac returns 503,
    /// `deliverInBackgroundPass()` throws so `PhoneContextDelivery` reports `success == false`
    /// and keeps `BGProcessingTask` scheduled for retry.
    func testSlice5BackgroundDeliveryPropagatesFailureToPhoneContextDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoSlice5BG-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: Date().addingTimeInterval(-60))

        let client = try makeStubClient { _, _ in
            (503, ["Content-Type": "application/json"], Data("{\"error\":{\"code\":\"unavailable\",\"message\":\"Mac asleep\"}}".utf8))
        }

        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        uploader.notePendingUploadArrived()

        var scheduledPendingStates: [Bool] = []
        let finished = expectation(description: "BG delivery completes")
        var bgSuccess: Bool?

        let delivery = PhoneContextDelivery(
            needsDelivery: { uploader.hasPendingWork },
            deliver: { try await uploader.deliverInBackgroundPass() },
            prepare: {},
            suspend: {},
            cancel: { uploader.cancelUpload() },
            schedule: { scheduledPendingStates.append($0) },
            budget: .seconds(10)
        )
        delivery.requestWithSystemGrant(id: UUID()) { success in
            bgSuccess = success
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 10)

        XCTAssertEqual(bgSuccess, false, "Transient 503 during background upload MUST report failure to PhoneContextDelivery")
        XCTAssertEqual(scheduledPendingStates.last, true, "BGProcessingTask must stay scheduled after transient upload failure")
    }

    /// Review P0 #3: Missing local audio file on disk MUST be isolated as permanent_failed instead of
    /// head-of-line blocking older healthy chunks or pinning `hasPendingWork = true` forever.
    func testReviewP0MissingLocalFileIsIsolatedWithoutBlockingOlderChunks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoP0Missing-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)

        let older = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: Date().addingTimeInterval(-120))
        try await Task.sleep(for: .milliseconds(30))
        let missing = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: Date().addingTimeInterval(-60))

        // Delete the newer chunk's local file on disk to simulate unexpected missing file
        let allPending = try await archive.pendingMacAudioUploads(limit: 8)
        let missingItem = try XCTUnwrap(allPending.first(where: { $0.chunkID == missing.chunkID }))
        try FileManager.default.removeItem(at: missingItem.audioURL)

        let client = try makeStubClient { req, body in
            guard req.url?.path.hasSuffix("/v1/audio/chunks") == true else {
                return (200, ["Content-Type": "application/json"], Data("{\"settings\":{\"enabled\":true,\"paused\":false,\"vad_threshold\":0.45,\"speaker_lock_threshold\":0.56,\"speaker_lock_margin\":0.08,\"window_max_seconds\":180,\"window_flush_silence_seconds\":12,\"language_hint\":\"auto\",\"custom_hotwords\":[],\"audio_retention_days\":30,\"audio_max_gb\":10.0,\"auto_enroll_from_confirm\":true},\"queue\":{\"pending\":0,\"processing\":0,\"done\":0,\"silent\":0,\"failed\":0},\"storage\":{\"chunk_count\":0,\"total_bytes\":0,\"total_mb\":0},\"voiceprint_count\":0}".utf8))
            }
            let meta = Self.decodeMeta(from: req) ?? [:]
            let cid = (meta["chunk_id"] as? String ?? "").lowercased()
            let receipt: [String: Any] = [
                "accepted": true, "deduplicated": false, "chunk_id": cid,
                "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                "sha256": Self.sha256Hex(body), "transcription_status": "pending",
            ]
            return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: receipt))
        }

        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.drainUploadQueue()

        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 1, "Older healthy chunk \(older.chunkID) must upload even when newer file vanished")
        XCTAssertEqual(counts.permanentFailed, 1, "Vanished local file must be isolated as permanent_failed")
        XCTAssertFalse(uploader.hasPendingWork, "hasPendingWork must clear once only permanentFailed remains")
    }

    /// Review P0 #6: Corrupted local audio file on disk (failing `manifest.audioSHA256`) MUST NEVER
    /// be uploaded to Mac or marked uploaded.
    func testReviewP0CorruptedLocalFileFailsManifestSHA256CheckBeforeUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoP0Corrupt-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        let chunk = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: Date().addingTimeInterval(-60))

        // Corrupt bytes on disk after archival
        let pendingList = try await archive.pendingMacAudioUploads(limit: 4)
        let item = try XCTUnwrap(pendingList.first(where: { $0.chunkID == chunk.chunkID }))
        try Data("CORRUPTED_LOCAL_AUDIO_BYTES".utf8).write(to: item.audioURL)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var uploads = 0
            func inc() { lock.withLock { uploads += 1 } }
            var value: Int { lock.withLock { uploads } }
        }
        let counter = Counter()
        let client = try makeStubClient { req, _ in
            if req.url?.path.hasSuffix("/v1/audio/chunks") == true { counter.inc() }
            return (200, ["Content-Type": "application/json"], Data("{}".utf8))
        }

        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.drainUploadQueue()

        XCTAssertEqual(counter.value, 0, "Corrupted local audio must never be transmitted to Mac!")
        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 0)
        XCTAssertEqual(counts.permanentFailed, 1)
    }

    /// Review P0 #7: Transcoded AAC payload is deterministically cached across retries so attempt 2
    /// sends bit-identical bytes and identical SHA-256 to Mac.
    func testReviewP0TranscodedAACCachedBitIdenticallyAcrossRetries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoP0CacheAAC-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 30, wallClock: Date().addingTimeInterval(-60))

        final class AttemptLog: @unchecked Sendable {
            private let lock = NSLock()
            var shas: [String] = []
            func append(_ sha: String) -> Int {
                lock.withLock {
                    shas.append(sha)
                    return shas.count
                }
            }
            var snapshot: [String] { lock.withLock { shas } }
        }
        let log = AttemptLog()

        let client = try makeStubClient { req, body in
            guard req.url?.path.hasSuffix("/v1/audio/chunks") == true else {
                return (200, ["Content-Type": "application/json"], Data("{\"settings\":{\"enabled\":true,\"paused\":false,\"vad_threshold\":0.45,\"speaker_lock_threshold\":0.56,\"speaker_lock_margin\":0.08,\"window_max_seconds\":180,\"window_flush_silence_seconds\":12,\"language_hint\":\"auto\",\"custom_hotwords\":[],\"audio_retention_days\":30,\"audio_max_gb\":10.0,\"auto_enroll_from_confirm\":true},\"queue\":{\"pending\":0,\"processing\":0,\"done\":0,\"silent\":0,\"failed\":0},\"storage\":{\"chunk_count\":0,\"total_bytes\":0,\"total_mb\":0},\"voiceprint_count\":0}".utf8))
            }
            let sha = Self.sha256Hex(body)
            let attempt = log.append(sha)
            if attempt == 1 {
                return (503, ["Content-Type": "application/json"], Data("{\"error\":{\"code\":\"unavailable\",\"message\":\"Retry\"}}".utf8))
            }
            let meta = Self.decodeMeta(from: req) ?? [:]
            let receipt: [String: Any] = [
                "accepted": true, "deduplicated": false,
                "chunk_id": (meta["chunk_id"] as? String ?? "").lowercased(),
                "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                "sha256": sha, "transcription_status": "pending",
            ]
            return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: receipt))
        }

        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.drainUploadQueue()
        try await archive.resetTransientMacAudioUploadBackoff()
        await uploader.drainUploadQueue()

        let shas = log.snapshot
        XCTAssertEqual(shas.count, 2)
        XCTAssertEqual(shas[0], shas[1], "Retry of transcoded AAC must transmit bit-identical bytes and identical SHA-256!")
        let uploadedAfterRetry = try await archive.macAudioUploadCounts().uploaded
        XCTAssertEqual(uploadedAfterRetry, 1)
    }

    /// Review P1 #12: Mid-pagination HTTP 409 on one active source MUST NOT abort remaining sources
    /// or suppress `onTranscriptsUpdated()` for sources already synced.
    func testReviewP1MidPagination409IsolatesSingleSourceAndNotifiesUI() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoP1409-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)

        let s1 = UUID()
        let s2 = UUID()
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: s1, seconds: 1, wallClock: Date().addingTimeInterval(-120))
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: s2, seconds: 1, wallClock: Date().addingTimeInterval(-60))

        let lib = archive.libraryInstanceID.uuidString.lowercased()
        let src1 = "\(lib)/\(s1.uuidString.lowercased())"
        let src2 = "\(lib)/\(s2.uuidString.lowercased())"
        let span2 = UUID().uuidString.lowercased()
        let rec2 = Date().addingTimeInterval(-60).timeIntervalSince1970

        let client = try makeStubClient { req, _ in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/v1/transcription/status") {
                return (200, ["Content-Type": "application/json"], Data("{\"settings\":{\"enabled\":true,\"paused\":false,\"vad_threshold\":0.45,\"speaker_lock_threshold\":0.56,\"speaker_lock_margin\":0.08,\"window_max_seconds\":180,\"window_flush_silence_seconds\":12,\"language_hint\":\"auto\",\"custom_hotwords\":[],\"audio_retention_days\":30,\"audio_max_gb\":10.0,\"auto_enroll_from_confirm\":true},\"queue\":{\"pending\":0,\"processing\":0,\"done\":2,\"silent\":0,\"failed\":0},\"storage\":{\"chunk_count\":2,\"total_bytes\":2000,\"total_mb\":0.01},\"voiceprint_count\":0}".utf8))
            }
            if path.hasSuffix("/v1/sources") {
                let body: [String: Any] = [
                    "revision": 2,
                    "items": [
                        ["id": src1, "revision": "1:2:aaa:0", "text_sha256": "aaa", "total_characters": 5, "preview": "A", "recorded_at": rec2 - 60],
                        ["id": src2, "revision": "1:2:bbb:0", "text_sha256": "bbb", "total_characters": 8, "preview": "B", "recorded_at": rec2],
                    ],
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            if path.hasSuffix("/v1/source/delta") {
                return (404, [:], Data())
            }
            if path.hasSuffix("/v1/source") {
                let query = req.url?.query ?? ""
                if query.contains(s1.uuidString.lowercased()) {
                    return (409, ["Content-Type": "application/json"], Data("{\"error\":{\"code\":\"revision_conflict\",\"message\":\"Updated mid-sync\"}}".utf8))
                }
                let body: [String: Any] = [
                    "source_id": src2, "source_revision": "1:2:bbb:0", "text_sha256": "bbb",
                    "offset": 0, "end": 8, "total_characters": 8, "truncated": false, "text": "[我] 第二段成功",
                    "spans": [[
                        "id": span2, "recorded_at": rec2, "end_at": rec2 + 0.8, "text": "[我] 第二段成功",
                        "speaker": "我", "is_owner": true, "timezone_offset": 28_800,
                        "citation_url": "momoagent://source/\(s2.uuidString.lowercased())/\(span2)?version=2&generation=1",
                    ]],
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            return (200, ["Content-Type": "application/json"], Data("{}".utf8))
        }

        var uiNotified = 0
        let uploader = AudioUploadCoordinator(
            archive: archive,
            deviceID: deviceID,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe },
            onTranscriptsUpdated: { uiNotified += 1 }
        )
        await uploader.syncRemoteTranscriptsFromMac(force: false)

        let snap2 = try await archive.transcriptSnapshot(sessionID: s2)
        XCTAssertEqual(snap2.document.spans.first?.text, "第二段成功", "Source 2 must still sync despite Source 1 returning HTTP 409!")
        XCTAssertEqual(uiNotified, 1, "onTranscriptsUpdated must still fire when earlier/later sources synced!")
    }

    /// Multi-chunk batch upload packs multiple chunks into one binary HTTP request with `Idempotency-Key`
    /// so Tailscale/LAN transfers avoid per-chunk RTT and allow transparent SOCKS5 `-1000` retry.
    func testBatchUploadPacksChunksWithIdempotencyKey() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoBatchUpload-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)

        for i in 0..<4 {
            _ = try await stagePCMChunk(
                in: archive,
                root: root,
                sessionID: UUID(),
                seconds: 1,
                wallClock: Date().addingTimeInterval(Double(-240 + i * 60))
            )
            try await Task.sleep(for: .milliseconds(10))
        }

        final class BatchCapture: @unchecked Sendable {
            private let lock = NSLock()
            var batchRequests = 0
            var singleRequests = 0
            var idempotencyKeys: [String] = []
            func recordBatch(key: String?) {
                lock.withLock {
                    batchRequests += 1
                    if let key { idempotencyKeys.append(key) }
                }
            }
            func recordSingle() { lock.withLock { singleRequests += 1 } }
        }
        let cap = BatchCapture()

        let client = try makeStubClient { req, body in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/v1/audio/chunks/batch") {
                cap.recordBatch(key: req.value(forHTTPHeaderField: "Idempotency-Key"))
                guard body.count >= 4 else { return (400, [:], Data()) }
                let headerLen = Int(body.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
                let manifestData = body.subdata(in: 4..<(4 + headerLen))
                let manifest = (try? JSONSerialization.jsonObject(with: manifestData)) as? [String: Any]
                let entries = manifest?["chunks"] as? [[String: Any]] ?? []
                var offset = 4 + headerLen
                var results: [[String: Any]] = []
                for entry in entries {
                    let sz = entry["byte_size"] as? Int ?? 0
                    let slice = body.subdata(in: offset..<(offset + sz))
                    offset += sz
                    results.append([
                        "accepted": true,
                        "deduplicated": false,
                        "chunk_id": (entry["chunk_id"] as? String ?? "").lowercased(),
                        "source_id": "\(entry["library_id"] ?? "")/\(entry["session_id"] ?? "")",
                        "sha256": Self.sha256Hex(slice),
                        "transcription_status": "pending",
                    ])
                }
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: ["results": results]))
            }
            if path.hasSuffix("/v1/audio/chunks") {
                cap.recordSingle()
                guard let meta = Self.decodeMeta(from: req) else { return (400, [:], Data()) }
                let receipt: [String: Any] = [
                    "accepted": true, "deduplicated": false, "chunk_id": meta["chunk_id"] ?? "",
                    "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                    "sha256": Self.sha256Hex(body), "transcription_status": "pending",
                ]
                return (200, [:], try! JSONSerialization.data(withJSONObject: receipt))
            }
            return (200, ["Content-Type": "application/json"], Data("{\"settings\":{\"enabled\":true,\"paused\":false,\"vad_threshold\":0.45,\"speaker_lock_threshold\":0.56,\"speaker_lock_margin\":0.08,\"window_max_seconds\":180,\"window_flush_silence_seconds\":12,\"language_hint\":\"auto\",\"custom_hotwords\":[],\"audio_retention_days\":30,\"audio_max_gb\":10.0,\"auto_enroll_from_confirm\":true},\"queue\":{\"pending\":0,\"processing\":0,\"done\":0,\"silent\":0,\"failed\":0},\"storage\":{\"chunk_count\":0,\"total_bytes\":0,\"total_mb\":0},\"voiceprint_count\":0}".utf8))
        }

        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.drainUploadQueue()

        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 4)
        XCTAssertEqual(counts.pending, 0)
        XCTAssertEqual(cap.batchRequests, 1, "The remaining three chunks should fit in one batch after the first receipt")
        XCTAssertEqual(cap.singleRequests, 1, "A cold link starts with one single chunk")
        XCTAssertFalse(cap.idempotencyKeys.isEmpty, "Batch upload must set Idempotency-Key for safe SOCKS5 retry")
    }

    /// CFNetwork SOCKS5 cold-proxy `URLError(.badURL)` (-1000) must never leak raw "错误的 URL" to the UI.
    func testBadURLTransportFailureUsesFriendlyErrorMessage() async throws {
        final class BadURLTransport: AgentTransport {
            var requiresExclusiveRouting: Bool { true }
            func open(_ request: URLRequest) async throws -> AgentByteStream? {
                throw URLError(.badURL)
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoBadURL-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: Date().addingTimeInterval(-60))

        let client = try AgentClient(
            baseURL: URL(string: "http://100.64.0.10:8767/context")!,
            credential: "test-token-1234",
            assistantID: UUID(),
            transport: BadURLTransport()
        )
        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.drainUploadQueue()

        let err = try XCTUnwrap(uploader.lastError)
        XCTAssertFalse(err.contains("URL"), "Must not expose raw CFNetwork '错误的 URL' / 'bad URL' string: \(err)")
        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.permanentFailed, 0, "Transient SOCKS5 -1000 must never permanently fail chunks")
        XCTAssertEqual(counts.failed, 1)
    }

    /// Slow DERP regression: when a multi-chunk batch times out (`URLError.timedOut`), the coordinator
    /// MUST immediately downshift `adaptiveMaxChunksPerBatch` to 1 and upload all chunks serially via
    /// `/v1/audio/chunks` without getting trapped retrying an oversized batch forever.
    func testBatchTimeoutImmediatelyDownshiftsToSerialSingleChunkUpload() async throws {
        final class TimeoutBatchTransport: AgentTransport, @unchecked Sendable {
            private let lock = NSLock()
            var batchAttempts = 0
            var singleAttempts = 0
            var inFlightSingles = 0
            var maxInFlightSingles = 0
            var requiresExclusiveRouting: Bool { true }

            func open(_ request: URLRequest) async throws -> AgentByteStream? {
                let path = request.url?.path ?? ""
                if path.hasSuffix("/v1/audio/chunks/batch") {
                    lock.withLock { batchAttempts += 1 }
                    throw URLError(.timedOut)
                }
                if path.hasSuffix("/v1/audio/chunks") {
                    lock.withLock {
                        singleAttempts += 1
                        inFlightSingles += 1
                        maxInFlightSingles = max(maxInFlightSingles, inFlightSingles)
                    }
                    defer { lock.withLock { inFlightSingles -= 1 } }
                    try? await Task.sleep(for: .milliseconds(15))
                    let body = request.httpBody ?? Data()
                    let b64 = request.value(forHTTPHeaderField: "X-MoMo-Chunk-Meta") ?? ""
                    let meta = (Data(base64Encoded: b64).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
                    let receipt: [String: Any] = [
                        "accepted": true,
                        "deduplicated": false,
                        "chunk_id": (meta["chunk_id"] as? String ?? "").lowercased(),
                        "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                        "sha256": MacAudioTransferRobustnessTests.sha256Hex(body),
                        "transcription_status": "pending",
                    ]
                    let data = try JSONSerialization.data(withJSONObject: receipt)
                    return AgentByteStream(
                        status: 200,
                        contentType: "application/json",
                        retryAfter: nil,
                        chunks: AsyncThrowingStream { c in c.yield(data); c.finish() }
                    )
                }
                let ok = Data("{\"settings\":{\"enabled\":true,\"paused\":false,\"vad_threshold\":0.45,\"speaker_lock_threshold\":0.56,\"speaker_lock_margin\":0.08,\"window_max_seconds\":180,\"window_flush_silence_seconds\":12,\"language_hint\":\"auto\",\"custom_hotwords\":[],\"audio_retention_days\":30,\"audio_max_gb\":10.0,\"auto_enroll_from_confirm\":true},\"queue\":{\"pending\":0,\"processing\":0,\"done\":0,\"silent\":0,\"failed\":0},\"storage\":{\"chunk_count\":0,\"total_bytes\":0,\"total_mb\":0},\"voiceprint_count\":0}".utf8)
                return AgentByteStream(
                    status: 200,
                    contentType: "application/json",
                    retryAfter: nil,
                    chunks: AsyncThrowingStream { c in c.yield(ok); c.finish() }
                )
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoDERPDownshift-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)

        for i in 0..<6 {
            _ = try await stagePCMChunk(
                in: archive,
                root: root,
                sessionID: UUID(),
                seconds: 1,
                wallClock: Date().addingTimeInterval(Double(-360 + i * 60))
            )
            try await Task.sleep(for: .milliseconds(5))
        }

        let transport = TimeoutBatchTransport()
        let client = try AgentClient(
            baseURL: URL(string: "http://100.64.0.10:8767/context")!,
            credential: "test-token-1234",
            assistantID: UUID(),
            transport: transport
        )
        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })
        await uploader.drainUploadQueue()

        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 6, "All 6 chunks must finish uploading after batch timeout falls back to single chunks!")
        XCTAssertEqual(counts.pending, 0)
        XCTAssertEqual(counts.failed, 0)
        XCTAssertGreaterThanOrEqual(transport.singleAttempts, 4, "Timed-out batch must immediately fall back to serial single-chunk uploads")
        XCTAssertEqual(transport.maxInFlightSingles, 1, "Fallback after batch timeout must stay strictly serial (concurrency == 1), not use stale pre-batch concurrency")
        XCTAssertNil(uploader.lastError, "Clearing the queue must clear transient lastError")
    }

    /// On-demand Mac audio streaming: once a verified uploaded chunk is reclaimed locally on iPhone,
    /// `AudioPlaybackController` fetches it from Mac `GET /v1/audio/stream?chunk_id=...`, caches it
    /// locally for subsequent replays, and surfaces a clear error when Mac is offline.
    func testReclaimedMacAudioPlaysOnDemandFromMacStreamAndCachesLocally() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoRemotePlay-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        let sessionID = UUID()
        let staged = try await stagePCMChunk(
            in: archive,
            root: root,
            sessionID: sessionID,
            seconds: 1,
            wallClock: Date().addingTimeInterval(-7200)
        )
        // Grab the original valid WAV bytes before local reclaim so stub Mac /v1/audio/stream can serve them.
        let beforeLease = try await archive.acquireAudioLease(chunkID: staged.chunkID)
        let originalBytes = try Data(contentsOf: beforeLease.audioURL)
        await archive.releaseAudioLease(id: beforeLease.id)

        // Mark verified uploaded + settled, then reclaim local file on iPhone!
        try await archive.markMacAudioChunkUploaded(
            chunkID: staged.chunkID,
            remoteSHA256: staged.sha256,
            remoteSourceID: "\(archive.libraryInstanceID.uuidString.lowercased())/\(sessionID.uuidString.lowercased())"
        )
        _ = try await archive.markMacAudioChunksStatus([staged.chunkID: "done"])
        let reclaimed = try await archive.pruneUploadedMacAudio(keepRecentSeconds: 0, maxUploadedLocalBytes: 0, limit: 8)
        XCTAssertEqual(reclaimed, [staged.chunkID], "Chunk should be reclaimed from local iPhone storage")
        XCTAssertFalse(FileManager.default.fileExists(atPath: beforeLease.audioURL.path))

        // 1. Offline: playback fails cleanly with macAudioUnavailable.
        let offlineSession = PlaybackAudioSession(activate: {}, deactivate: {}, prepare: { _ in true }, start: { _ in true })
        let playback = AudioPlaybackController(archive: archive, audioSession: offlineSession)
        do {
            try await playback.play(.recording(sessionID, 0), startPaused: true)
            XCTFail("Expected macAudioUnavailable when offline and uncached")
        } catch PlaybackError.macAudioUnavailable {}

        // 2. Connected to Mac: fetches from GET /v1/audio/stream?chunk_id=... and caches locally!
        final class StreamCounter: @unchecked Sendable {
            private let lock = NSLock()
            var hits = 0
            func inc() { lock.withLock { hits += 1 } }
            var value: Int { lock.withLock { hits } }
        }
        let counter = StreamCounter()
        let expectedID = staged.chunkID.uuidString.lowercased()
        let client = try makeStubClient { req, _ in
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            if path.hasSuffix("/v1/audio/stream") && query.contains(expectedID) {
                counter.inc()
                return (200, ["Content-Type": "audio/wav"], originalBytes)
            }
            return (404, ["Content-Type": "application/json"], Data("{}".utf8))
        }
        playback.remoteClientProvider = { client }

        try await playback.play(.recording(sessionID, 0), startPaused: true)
        XCTAssertEqual(counter.value, 1, "First playback of reclaimed chunk must stream from Mac")
        XCTAssertEqual(playback.playbackState, .paused)

        // 3. Second playback hits local LRU cache without calling Mac again!
        await playback.stop()
        try await playback.play(.recording(sessionID, 0), startPaused: true)
        XCTAssertEqual(counter.value, 1, "Cached remote chunk must replay locally without re-downloading from Mac")
        await playback.stop()
    }

    /// AIMD hysteresis & background safety:
    /// 1) 1 fast single chunk ramps 1 -> 4 (concurrency 1), 1 fast batch stays at 4x1, and only 2 consecutive
    ///    fast multi-chunk batches escalate to 12x2.
    /// 2) `deliverInBackgroundPass()` caps uploads strictly to serial single-chunk requests (never multi-chunk batches).
    /// 3) `relayDiagnosticsSummary(now:)` reports queue counters & relative `*_age_s` only (no absolute timestamps).
    func testAIMDHysteresisBackgroundSingleChunkCapAndDiagnosticsPrivacy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoAIMD-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        let now = Date()

        // Stage 10 chunks (~16 KB each): 1 single -> 4-chunk batch #1 -> 4-chunk batch #2 (escalates to 12x2) -> 1 remaining.
        for i in 0..<10 {
            _ = try await stagePCMChunk(
                in: archive,
                root: root,
                sessionID: UUID(),
                seconds: 1,
                wallClock: now.addingTimeInterval(Double(-7200 + i * 60))
            )
            try await Task.sleep(for: .milliseconds(3))
        }

        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            var batchSizes: [Int] = []
            var singleCount = 0
            func recordBatch(_ size: Int) { lock.withLock { batchSizes.append(size) } }
            func recordSingle() { lock.withLock { singleCount += 1 } }
            func reset() { lock.withLock { batchSizes.removeAll(); singleCount = 0 } }
        }
        let cap = Capture()
        let client = try makeStubClient { req, body in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/v1/audio/chunks/batch") {
                guard body.count >= 4 else { return (400, [:], Data()) }
                let headerLen = Int(body.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
                let manifest = (try? JSONSerialization.jsonObject(with: body.subdata(in: 4..<(4 + headerLen))) as? [String: Any])
                let entries = manifest?["chunks"] as? [[String: Any]] ?? []
                cap.recordBatch(entries.count)
                var offset = 4 + headerLen
                var results: [[String: Any]] = []
                for entry in entries {
                    let sz = (entry["byte_size"] as? Int) ?? 0
                    let slice = body.subdata(in: offset..<(offset + sz))
                    offset += sz
                    results.append([
                        "accepted": true,
                        "deduplicated": false,
                        "chunk_id": (entry["chunk_id"] as? String ?? "").lowercased(),
                        "source_id": "\(entry["library_id"] ?? "")/\(entry["session_id"] ?? "")",
                        "sha256": Self.sha256Hex(slice),
                        "transcription_status": "pending",
                    ])
                }
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: ["results": results]))
            }
            if path.hasSuffix("/v1/audio/chunks") {
                cap.recordSingle()
                guard let meta = Self.decodeMeta(from: req) else { return (400, [:], Data()) }
                let receipt: [String: Any] = [
                    "accepted": true, "deduplicated": false, "chunk_id": meta["chunk_id"] ?? "",
                    "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                    "sha256": Self.sha256Hex(body), "transcription_status": "pending",
                ]
                return (200, [:], try! JSONSerialization.data(withJSONObject: receipt))
            }
            return (200, ["Content-Type": "application/json"], Data("{\"items\":[],\"next_cursor\":null}".utf8))
        }

        let uploader = AudioUploadCoordinator(archive: archive, deviceID: deviceID, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })

        // Pre-upload diagnostics summary checks relative ages & absence of absolute Unix epoch values.
        let diagBefore = await uploader.relayDiagnosticsSummary(now: now)
        XCTAssertEqual(diagBefore["audio_pending_count"], "10")
        XCTAssertNotNil(diagBefore["audio_oldest_pending_age_s"])
        XCTAssertNotNil(diagBefore["audio_newest_pending_age_s"])
        for (k, v) in diagBefore {
            if let num = Double(v), k.hasSuffix("_age_s") {
                XCTAssertLessThan(num, 100_000, "Relative age key \(k) must never contain an absolute epoch timestamp: \(v)")
            }
        }

        await uploader.drainUploadQueue()
        XCTAssertEqual(cap.singleCount, 2, "Expected 1 cold single + 1 tail single after two 4-chunk batches (not premature 12x2)")
        XCTAssertEqual(cap.batchSizes, [4, 4], "First fast batch must stay at medium (4 chunks) before escalating on 2nd fast batch")
        XCTAssertEqual(uploader.adaptiveMaxChunksPerBatch, 12, "Two consecutive fast batches must escalate AIMD to 12")
        XCTAssertEqual(uploader.adaptiveMaxConcurrentBatches, 2)

        // Stage 3 fresh chunks while AIMD is already ramped to 12x2 and run a background delivery pass:
        // background grants MUST force serial single-chunk uploads (zero multi-chunk batch requests).
        cap.reset()
        for i in 0..<3 {
            _ = try await stagePCMChunk(
                in: archive,
                root: root,
                sessionID: UUID(),
                seconds: 1,
                wallClock: now.addingTimeInterval(Double(-180 + i * 30))
            )
            try await Task.sleep(for: .milliseconds(3))
        }
        try await uploader.deliverInBackgroundPass()
        XCTAssertTrue(cap.batchSizes.isEmpty, "Background delivery pass must never emit multi-chunk batches; got \(cap.batchSizes)")
        XCTAssertEqual(cap.singleCount, 3, "Background delivery pass must upload all 3 chunks serially via single-chunk endpoint")

        // Verify /v1/source compact pageLimit adapts between quickBackground (24_000) and fast foreground (96_000).
        let remoteSessionID = UUID()
        _ = try await stagePCMChunk(
            in: archive,
            root: root,
            sessionID: remoteSessionID,
            seconds: 1,
            wallClock: now.addingTimeInterval(-60)
        )
        let remoteSourceID = "\(archive.libraryInstanceID.uuidString.lowercased())/\(remoteSessionID.uuidString.lowercased())"
        let spanID = UUID().uuidString.lowercased()
        final class LimitCapture: @unchecked Sendable {
            private let lock = NSLock()
            var limits: [Int] = []
            func record(_ limit: Int) { lock.withLock { limits.append(limit) } }
            var snapshot: [Int] { lock.withLock { limits } }
        }
        let limitCap = LimitCapture()
        let rev1 = "1:1:abc1:0"
        let rev2 = "1:2:abc2:0"
        final class RevToggle: @unchecked Sendable {
            private let lock = NSLock()
            var current = "1:1:abc1:0"
            func set(_ v: String) { lock.withLock { current = v } }
            var get: String { lock.withLock { current } }
        }
        let revToggle = RevToggle()
        revToggle.set(rev1)
        let sourceClient = try makeStubClient { req, _ in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/v1/sources") {
                let rev = revToggle.get
                let body: [String: Any] = [
                    "revision": 2,
                    "items": [[
                        "id": remoteSourceID,
                        "revision": rev,
                        "text_sha256": "deadbeef",
                        "total_characters": 4,
                        "preview": "你好世界",
                        "recorded_at": now.timeIntervalSince1970 - 60,
                    ]],
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            if path.hasSuffix("/v1/source/delta") {
                return (404, [:], Data())
            }
            if path.hasSuffix("/v1/source") {
                let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
                if let limitStr = comps?.queryItems?.first(where: { $0.name == "limit" })?.value,
                   let limitVal = Int(limitStr) {
                    limitCap.record(limitVal)
                }
                let rev = revToggle.get
                let body: [String: Any] = [
                    "source_id": remoteSourceID,
                    "source_revision": rev,
                    "text_sha256": "deadbeef",
                    "offset": 0,
                    "end": 4,
                    "total_characters": 4,
                    "truncated": false,
                    "next_offset": NSNull(),
                    "text": "",
                    "spans": [[
                        "id": spanID,
                        "recorded_at": now.timeIntervalSince1970 - 60,
                        "end_at": now.timeIntervalSince1970 - 55,
                        "text": "你好世界",
                        "speaker": "我",
                        "is_owner": true,
                        "timezone_offset": 28800,
                    ]],
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            if path.hasSuffix("/v1/audio/chunks") && req.httpMethod == "GET" {
                return (200, ["Content-Type": "application/json"], Data("{\"chunks\":[]}".utf8))
            }
            return (200, ["Content-Type": "application/json"], Data("{\"statuses\":{},\"files_verified\":true}".utf8))
        }
        let sourceUploader = AudioUploadCoordinator(
            archive: archive,
            deviceID: deviceID,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: sourceClient)] in probe }
        )
        await sourceUploader.syncRemoteTranscriptsFromMac(force: true, quickBackground: true)
        revToggle.set(rev2)
        await sourceUploader.syncRemoteTranscriptsFromMac(force: true, quickBackground: false)
        XCTAssertEqual(limitCap.snapshot, [24_000, 96_000],
                       "quickBackground must use 24_000 compact page limit while fast foreground uses 96_000")
    }

    func testBackgroundUploadRespectsPassDeadlineAndAvoidsMidFlight408Cutoff() async throws {
        // 1. Unit check on throughput-aware budget helper (e.g. 39 KB/s slow DERP with 205 KB chunk needs ~5.7s first / ~8.1s subsequent).
        XCTAssertTrue(AudioUploadCoordinator.canFitNextBackgroundUpload(
            chunkBytes: 205_000, measuredBytesPerSec: 39_000, remainingSeconds: 9.0, uploadedAny: true
        ))
        XCTAssertFalse(AudioUploadCoordinator.canFitNextBackgroundUpload(
            chunkBytes: 205_000, measuredBytesPerSec: 39_000, remainingSeconds: 6.0, uploadedAny: true
        ))
        // Known slow throughput must block a doomed 1st chunk when remaining time cannot finish the body (prevents mid-body 408).
        XCTAssertFalse(AudioUploadCoordinator.canFitNextBackgroundUpload(
            chunkBytes: 205_000, measuredBytesPerSec: 39_000, remainingSeconds: 4.0, uploadedAny: false
        ))
        XCTAssertTrue(AudioUploadCoordinator.canFitNextBackgroundUpload(
            chunkBytes: 205_000, measuredBytesPerSec: 39_000, remainingSeconds: 6.5, uploadedAny: false
        ))
        // Cold start (unknown throughput) still probes when >= 3.0s remains.
        XCTAssertTrue(AudioUploadCoordinator.canFitNextBackgroundUpload(
            chunkBytes: 205_000, measuredBytesPerSec: nil, remainingSeconds: 4.0, uploadedAny: false
        ))
        XCTAssertFalse(AudioUploadCoordinator.canFitNextBackgroundUpload(
            chunkBytes: 205_000, measuredBytesPerSec: nil, remainingSeconds: 2.0, uploadedAny: false
        ))

        // 2. Integration check: when pass deadline only leaves room for 1 slow chunk, deliverInBackgroundPass(deadline:)
        // uploads 1 chunk and stops cleanly without failing or cancelling the remaining chunks.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoBgDeadline-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: deviceID)
        let now = Date()
        for i in 0..<3 {
            _ = try await stagePCMChunk(
                in: archive, root: root, sessionID: UUID(),
                seconds: 1, wallClock: now.addingTimeInterval(Double(-180 + i * 30))
            )
            try await Task.sleep(for: .milliseconds(3))
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var uploads = 0
            func inc() -> Int { lock.withLock { uploads += 1; return uploads } }
            var value: Int { lock.withLock { uploads } }
        }
        let counter = Counter()
        let client = try makeStubClient { req, body in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/v1/audio/chunks") {
                _ = counter.inc()
                Thread.sleep(forTimeInterval: 1.3) // simulate slow DERP upload (~24 KB/s on 32 KB chunk)
                guard let meta = Self.decodeMeta(from: req) else { return (400, [:], Data()) }
                let receipt: [String: Any] = [
                    "accepted": true, "deduplicated": false, "chunk_id": meta["chunk_id"] ?? "",
                    "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                    "sha256": Self.sha256Hex(body), "transcription_status": "pending",
                ]
                return (200, [:], try! JSONSerialization.data(withJSONObject: receipt))
            }
            return (200, ["Content-Type": "application/json"], Data("{\"items\":[],\"next_cursor\":null}".utf8))
        }

        let uploader = AudioUploadCoordinator(
            archive: archive, deviceID: deviceID,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe }
        )
        // Deadline 6.0s from now => uploadDeadline = +4.0s.
        // After 1st chunk (~1.3s), remaining (~2.7s) >= 2.5s so loop inspects chunk 2, where
        // remaining (~2.7s) < estimatedNeeded (~3.1s = 1.3*1.25 + 1.5), stopping cleanly via canFitNextBackgroundUpload.
        try await uploader.deliverInBackgroundPass(deadline: ContinuousClock.now.advanced(by: .seconds(6)))
        XCTAssertEqual(counter.value, 1, "Background pass must stop cleanly after 1st chunk once deadline leaves insufficient budget")
        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 1)
        XCTAssertEqual(counts.failed, 0, "Graceful deadline stop must never mark remaining chunks failed")
        XCTAssertEqual(counts.pending, 2)
    }

    /// First-principles incremental delta sync:
    /// 1) Resumes from persisted `(generation, sync_seq)` across interrupted multi-page pulls even when
    ///    Mac appends new spans & bumps `source_revision` between passes (eliminating 409/offset-0 livelock).
    /// 2) Applies subsequent speaker relabels and span deletions in O(delta) without re-fetching old spans.
    func testIncrementalDeltaSyncResumesAcrossInterruptionsAndRevisionBumps() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoDeltaSync-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let device = UUID(), session = UUID()
        let base = Date().addingTimeInterval(-120)
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: session, seconds: 5, wallClock: base)
        let sourceID = "\(archive.libraryInstanceID.uuidString.lowercased())/\(session.uuidString.lowercased())"
        let s1 = UUID(), s2 = UUID(), s3 = UUID(), s4 = UUID()

        final class DeltaState: @unchecked Sendable {
            private let lock = NSLock()
            var phase = 1
            var requestedAfterSeqs: [Int] = []
            func setPhase(_ p: Int) { lock.withLock { phase = p } }
            func getPhase() -> Int { lock.withLock { phase } }
            func recordAfterSeq(_ v: Int) { lock.withLock { requestedAfterSeqs.append(v) } }
            var snapshotSeqs: [Int] { lock.withLock { requestedAfterSeqs } }
        }
        let state = DeltaState()

        let client = try makeStubClient { request, _ in
            let url = request.url!
            let path = url.path
            let phase = state.getPhase()
            if path.hasSuffix("/v1/sources") {
                let rev = phase == 1 ? "1:2:r1:0" : (phase == 2 ? "1:3:r2:0" : "1:4:r3:0")
                let body: [String: Any] = [
                    "revision": phase,
                    "items": [[
                        "id": sourceID, "revision": rev, "text_sha256": "abc",
                        "total_characters": 40, "preview": "第一句", "recorded_at": base.timeIntervalSince1970,
                    ]],
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            if path.hasSuffix("/v1/source/delta") {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let afterSeq = Int(comps.first(where: { $0.name == "after_seq" })?.value ?? "0") ?? 0
                state.recordAfterSeq(afterSeq)
                if phase == 1 {
                    if afterSeq == 0 {
                        let body: [String: Any] = [
                            "source_id": sourceID, "source_revision": "1:2:r1:0",
                            "generation": 1, "version": 2, "after_seq": 0, "next_seq": 2,
                            "has_more": true, "reset_required": false,
                            "spans": [
                                ["id": s1.uuidString.lowercased(), "text": "[我] 第一句", "speaker": "我", "is_owner": true, "recorded_at": base.timeIntervalSince1970 + 0.5],
                                ["id": s2.uuidString.lowercased(), "text": "[我] 第二句", "speaker": "我", "is_owner": true, "recorded_at": base.timeIntervalSince1970 + 1.5],
                            ],
                            "deleted_span_ids": [],
                        ]
                        return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
                    }
                    // Interrupt page 2 (simulating 8s DERP background budget exhaustion).
                    return (503, [:], Data())
                }
                if phase == 2 {
                    XCTAssertEqual(afterSeq, 2, "Pass 2 must resume at after_seq=2 even though Mac revision bumped to 1:3:r2:0!")
                    let body: [String: Any] = [
                        "source_id": sourceID, "source_revision": "1:3:r2:0",
                        "generation": 1, "version": 3, "after_seq": 2, "next_seq": 4,
                        "has_more": false, "reset_required": false,
                        "spans": [
                            ["id": s3.uuidString.lowercased(), "text": "[张三] 第三句", "speaker": "张三", "is_owner": false, "recorded_at": base.timeIntervalSince1970 + 2.5],
                            ["id": s4.uuidString.lowercased(), "text": "[张三] 第四句", "speaker": "张三", "is_owner": false, "recorded_at": base.timeIntervalSince1970 + 3.5],
                        ],
                        "deleted_span_ids": [],
                    ]
                    return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
                }
                XCTAssertEqual(afterSeq, 4, "Pass 3 must request only changes after seq 4")
                let body: [String: Any] = [
                    "source_id": sourceID, "source_revision": "1:4:r3:0",
                    "generation": 1, "version": 4, "after_seq": 4, "next_seq": 6,
                    "has_more": false, "reset_required": false,
                    "spans": [
                        ["id": s2.uuidString.lowercased(), "text": "[李四] 第二句已改名", "speaker": "李四", "is_owner": false, "recorded_at": base.timeIntervalSince1970 + 1.5],
                    ],
                    "deleted_span_ids": [s1.uuidString.lowercased()],
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            if path.hasSuffix("/v1/source") {
                XCTFail("Must never fall back to full /v1/source when /v1/source/delta is supported")
                return (500, [:], Data())
            }
            return (200, ["Content-Type": "application/json"], Data("{\"statuses\":{}}".utf8))
        }

        // Pass 1: page 1 commits immediately and persists cursor (1, 2) even though page 2 fails 503.
        var uiUpdates = 0
        let coord1 = AudioUploadCoordinator(
            archive: archive, deviceID: device,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe },
            onTranscriptsUpdated: { uiUpdates += 1 }
        )
        await coord1.syncRemoteTranscriptsFromMac(quickBackground: true)
        XCTAssertEqual(uiUpdates, 1, "Partial delta progress must surface immediately")
        let snap1 = try await archive.transcriptSnapshot(sessionID: session)
        XCTAssertEqual(snap1.document.spans.map(\.id), [s1, s2])
        let cur1 = try await archive.macSyncedSourceCursor(sourceID: sourceID)
        XCTAssertEqual(cur1?.syncSeq, 2)
        let revs1 = try await archive.macSyncedSourceRevisions()
        XCTAssertNil(revs1[sourceID])

        // Pass 2 (fresh coordinator simulating next background/foreground wake after Mac revision bump).
        state.setPhase(2)
        let coord2 = AudioUploadCoordinator(
            archive: archive, deviceID: device,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe },
            onTranscriptsUpdated: { uiUpdates += 1 }
        )
        await coord2.syncRemoteTranscriptsFromMac(quickBackground: true)
        let snap2 = try await archive.transcriptSnapshot(sessionID: session)
        XCTAssertEqual(snap2.document.spans.map(\.id), [s1, s2, s3, s4])
        let revs2 = try await archive.macSyncedSourceRevisions()
        XCTAssertEqual(revs2[sourceID], "1:3:r2:0")

        // Pass 3: incremental speaker relabel + span deletion.
        state.setPhase(3)
        await coord2.syncRemoteTranscriptsFromMac(quickBackground: true)
        let snap3 = try await archive.transcriptSnapshot(sessionID: session)
        XCTAssertEqual(snap3.document.spans.map(\.id), [s2, s3, s4])
        XCTAssertEqual(snap3.document.spans.first?.speaker, "李四")
        XCTAssertEqual(snap3.document.spans.first?.text, "第二句已改名")
        XCTAssertEqual(state.snapshotSeqs, [0, 2, 2, 4])
    }

    /// Slow-link persistence & anti-starvation upload interleaving:
    /// 1) `foreground()` preserves `slowLinkBreatherRequired` on slow DERP links while `retryNow()` clears it.
    /// 2) Under serial slow-link uploads, every 2 newest chunks interleave 1 oldest backlog chunk so old holes never starve.
    func testForegroundPreservesSlowLinkStateAndInterleavesOldestBacklog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoFairQueue-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let device = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        let now = Date()

        var stagedIDs: [UUID] = []
        for i in 0..<6 {
            let chunk = try await stagePCMChunk(
                in: archive, root: root, sessionID: UUID(),
                seconds: 1, wallClock: now.addingTimeInterval(Double(-3600 + i * 60))
            )
            stagedIDs.append(chunk.chunkID)
            try await Task.sleep(for: .milliseconds(10))
        }

        final class OrderCapture: @unchecked Sendable {
            private let lock = NSLock()
            var uploadedOrder: [String] = []
            func record(_ cid: String) { lock.withLock { uploadedOrder.append(cid) } }
            var snapshot: [String] { lock.withLock { uploadedOrder } }
        }
        let cap = OrderCapture()
        let client = try makeStubClient { req, body in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/v1/audio/chunks") {
                // ~32 KB in 0.45s => ~71 KB/s (< 120 KB/s mediumThroughputBytesPerSec -> slow link!)
                Thread.sleep(forTimeInterval: 0.45)
                guard let meta = Self.decodeMeta(from: req),
                      let cid = (meta["chunk_id"] as? String)?.lowercased() else { return (400, [:], Data()) }
                cap.record(cid)
                let receipt: [String: Any] = [
                    "accepted": true, "deduplicated": false, "chunk_id": cid,
                    "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                    "sha256": Self.sha256Hex(body), "transcription_status": "pending",
                ]
                return (200, [:], try! JSONSerialization.data(withJSONObject: receipt))
            }
            return (200, ["Content-Type": "application/json"], Data("{\"items\":[],\"next_cursor\":null}".utf8))
        }

        let uploader = AudioUploadCoordinator(
            archive: archive, deviceID: device,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe }
        )
        await uploader.drainUploadQueue()

        // Expected 2:1 interleaving on 6 chunks [0,1,2,3,4,5]: newest 5, newest 4, oldest 0, newest 3, newest 2, oldest 1.
        let expected = [stagedIDs[5], stagedIDs[4], stagedIDs[0], stagedIDs[3], stagedIDs[2], stagedIDs[1]].map { $0.uuidString.lowercased() }
        XCTAssertEqual(cap.snapshot, expected, "Slow-link uploads must interleave 2 newest : 1 oldest so backlog never starves")

        // Verify slow-link state stays sticky across foreground(), and clears on explicit retryNow().
        let diagBeforeFG = await uploader.relayDiagnosticsSummary()
        XCTAssertEqual(diagBeforeFG["audio_slow_link"], "true")

        uploader.foreground()
        let diagAfterFG = await uploader.relayDiagnosticsSummary()
        XCTAssertEqual(diagAfterFG["audio_slow_link"], "true", "foreground() must preserve slowLinkBreatherRequired when throughput was slow")
        uploader.background()

        uploader.retryNow()
        let diagAfterRetry = await uploader.relayDiagnosticsSummary()
        XCTAssertEqual(diagAfterRetry["audio_slow_link"], "false", "Explicit retryNow() must clear slowLinkBreatherRequired")
    }

    /// P0-3 & P1-3 regression:
    /// 1) Legacy Python Relay / WebRTC peers reject `/v1/source/delta` with a `TransientTransportError`
    ///    (`RelayError.unavailable`). Coordinator must tentatively probe `/v1/source` and latch fallback
    ///    ONLY once `/v1/source` succeeds (without latching on genuine link outages where both fail).
    /// 2) Anti-starvation `preferOldest` considers `pendingCount + failedCount > 1` so failed DERP backlog
    ///    chunks still interleave when only 1 fresh pending chunk exists.
    func testLegacyRelayFallbackLatchingAndFailedBacklogAntiStarvation() async throws {
        final class LegacyRelayTransport: AgentTransport, @unchecked Sendable {
            private let lock = NSLock()
            var deltaCalls = 0
            var sourceCalls = 0
            var outage = true
            let sourceID: String
            let spanID: String
            let recordedAt: Double
            var requiresExclusiveRouting: Bool { true }

            init(sourceID: String, spanID: String, recordedAt: Double) {
                self.sourceID = sourceID; self.spanID = spanID; self.recordedAt = recordedAt
            }
            func setOutage(_ value: Bool) { lock.withLock { outage = value } }
            func counts() -> (delta: Int, source: Int) { lock.withLock { (deltaCalls, sourceCalls) } }

            func open(_ request: URLRequest) async throws -> AgentByteStream? {
                let path = request.url?.path ?? ""
                let isOutage = lock.withLock { outage }
                if path.hasSuffix("/v1/sources") {
                    let body: [String: Any] = [
                        "revision": 1,
                        "items": [["id": sourceID, "revision": "1:2:r1:0", "text_sha256": "r1", "total_characters": 4, "preview": "旧端", "recorded_at": recordedAt]],
                    ]
                    let data = try JSONSerialization.data(withJSONObject: body)
                    return AgentByteStream(status: 200, contentType: "application/json", retryAfter: nil, chunks: AsyncThrowingStream { c in c.yield(data); c.finish() })
                }
                if path.hasSuffix("/v1/source/delta") {
                    lock.withLock { deltaCalls += 1 }
                    throw RelayError.unavailable
                }
                if path.hasSuffix("/v1/source") {
                    lock.withLock { sourceCalls += 1 }
                    if isOutage { throw RelayError.unavailable }
                    let body: [String: Any] = [
                        "source_id": sourceID, "source_revision": "1:2:r1:0", "text_sha256": "r1",
                        "offset": 0, "end": 4, "total_characters": 4, "truncated": false, "text": "",
                        "spans": [["id": spanID, "recorded_at": recordedAt, "end_at": recordedAt + 0.5, "text": "旧端回退", "speaker": "我", "is_owner": true, "timezone_offset": 28800]],
                    ]
                    let data = try JSONSerialization.data(withJSONObject: body)
                    return AgentByteStream(status: 200, contentType: "application/json", retryAfter: nil, chunks: AsyncThrowingStream { c in c.yield(data); c.finish() })
                }
                let ok = Data("{\"statuses\":{}}".utf8)
                return AgentByteStream(status: 200, contentType: "application/json", retryAfter: nil, chunks: AsyncThrowingStream { c in c.yield(ok); c.finish() })
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoRelayFallback-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let device = UUID(), session = UUID()
        let base = Date().addingTimeInterval(-120)
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: session, seconds: 1, wallClock: base)
        let sourceID = "\(archive.libraryInstanceID.uuidString.lowercased())/\(session.uuidString.lowercased())"
        let spanID = UUID().uuidString.lowercased()
        let transport = LegacyRelayTransport(sourceID: sourceID, spanID: spanID, recordedAt: base.timeIntervalSince1970)
        let client = try AgentClient(baseURL: URL(string: "https://relay.example.com/context")!, credential: "tok", assistantID: UUID(), transport: transport)
        let uploader = AudioUploadCoordinator(archive: archive, deviceID: device, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe })

        // Pass 1: genuine outage -> BOTH delta and legacy /v1/source fail, so delta must NOT be latched off.
        await uploader.syncRemoteTranscriptsFromMac(quickBackground: true)
        XCTAssertEqual(transport.counts().delta, 1)
        XCTAssertEqual(transport.counts().source, 1)

        // Pass 2: link healthy on legacy Relay Mac -> delta throws RelayError.unavailable, legacy /v1/source succeeds and latches fallback!
        transport.setOutage(false)
        await uploader.syncRemoteTranscriptsFromMac(quickBackground: true)
        XCTAssertEqual(transport.counts().delta, 2)
        XCTAssertEqual(transport.counts().source, 2)
        let snap = try await archive.transcriptSnapshot(sessionID: session)
        XCTAssertEqual(snap.document.spans.first?.text, "旧端回退")

        // Pass 3 (force): delta is now latched off so it goes straight to /v1/source without hitting delta again.
        await uploader.syncRemoteTranscriptsFromMac(force: true, quickBackground: true)
        XCTAssertEqual(transport.counts().delta, 2, "Once legacy Relay fallback succeeds, coordinator must not re-probe delta and tear down room")
        XCTAssertEqual(transport.counts().source, 3)

        // P1-3: Verify failed backlog chunks (failedCount > 0, pendingCount == 1) still interleave oldest-first.
        let failRoot = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoFailedBacklog-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: failRoot) }
        let failArchive = try ArchiveStore(rootURL: failRoot, receiverDeviceID: device)
        let now = Date()
        var ids: [UUID] = []
        for i in 0..<4 {
            let c = try await stagePCMChunk(in: failArchive, root: failRoot, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(Double(-3600 + i * 60)))
            ids.append(c.chunkID)
            try await Task.sleep(for: .milliseconds(10))
        }
        // Mark oldest 3 chunks as `failed` (due immediately) leaving only 1 fresh `pending` chunk.
        for cid in ids.prefix(3) {
            try await failArchive.markMacAudioChunkFailed(chunkID: cid, error: "408", now: now.addingTimeInterval(-60), retryDelay: 0)
        }
        final class SeqCap: @unchecked Sendable {
            private let lock = NSLock()
            var order: [String] = []
            func add(_ s: String) { lock.withLock { order.append(s) } }
            var value: [String] { lock.withLock { order } }
        }
        let seqCap = SeqCap()
        let slowClient = try makeStubClient { req, body in
            if req.url?.path.hasSuffix("/v1/audio/chunks") == true {
                Thread.sleep(forTimeInterval: 0.45)
                let meta = Self.decodeMeta(from: req) ?? [:]
                let cid = (meta["chunk_id"] as? String ?? "").lowercased()
                seqCap.add(cid)
                let r: [String: Any] = ["accepted": true, "deduplicated": false, "chunk_id": cid, "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")", "sha256": Self.sha256Hex(body), "transcription_status": "pending"]
                return (200, [:], try! JSONSerialization.data(withJSONObject: r))
            }
            return (200, [:], Data("{\"items\":[]}".utf8))
        }
        let failUploader = AudioUploadCoordinator(archive: failArchive, deviceID: device, speechStatusProvider: { [probe = MacSpeechStatusProbe(client: slowClient)] in probe })
        await failUploader.drainUploadQueue()
        // Expected: newest pending (ids[3]), newest failed (ids[2]), then oldest failed (ids[0]) before ids[1]!
        XCTAssertEqual(seqCap.value, [ids[3], ids[2], ids[0], ids[1]].map { $0.uuidString.lowercased() })
    }

    private func stageAACChunk(
        in archive: ArchiveStore,
        root: URL,
        sessionID: UUID,
        seconds: Int,
        wallClock: Date,
        amplitude: Float
    ) async throws -> (chunkID: UUID, sha256: String, isLikelySilent: Bool) {
        let writer = try AACSegmentWriter(
            directory: root.appendingPathComponent("aac-\(UUID().uuidString)"),
            sessionID: sessionID,
            epochID: UUID(),
            sourceDeviceID: UUID(),
            sourceBuild: "robustness-aac",
            sourceKind: .watch,
            inputSampleRate: 16_000,
            targetSeconds: Double(seconds),
            wallClockAnchor: wallClock,
            timezoneOffset: 28_800
        )
        var samples = [Float](repeating: 0, count: 4_000)
        if amplitude > 0 {
            for i in 0..<4_000 {
                samples[i] = sin(Float(i) * 2 * .pi * 440 / 16_000) * amplitude
            }
        }
        var chunks: [EncodedChunk] = []
        let totalBatches = max(1, (seconds * 16_000) / 4_000)
        for _ in 0..<totalBatches {
            chunks.append(contentsOf: try writer.append(samples))
        }
        chunks.append(contentsOf: try writer.finish())
        let produced = try XCTUnwrap(chunks.first)
        let res = try await archive.commitReceivedChunk(
            archive.inbox.preserve(fileURL: produced.audioURL, envelope: produced.envelope)
        )
        switch res {
        case .accepted(let receipt), .restored(let receipt), .duplicate(let receipt):
            _ = try await archive.applyReceipts([ReceiptApplied(receipt: receipt)])
        default:
            XCTFail("Expected accepted AAC chunk, got \(res)")
        }
        return (
            produced.envelope.manifest.chunkID,
            produced.envelope.manifest.audioSHA256,
            produced.envelope.manifest.isLikelySilent
        )
    }

    /// Slow-link 408 bleed-stop: an isolated single HTTP 408 MUST NOT trigger `onLinkFailure` or abort
    /// the upload pass; two consecutive HTTP 408s MUST escalate to `onLinkFailure` and stop cleanly.
    func testIsolatedSingle408ContinuesWithoutLinkFailureAndTwoConsecutive408sEscalate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMo408Resilience-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let device = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        let now = Date()

        var ids: [UUID] = []
        for i in 0..<4 {
            let c = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(Double(-300 + i * 60)))
            ids.append(c.chunkID)
            try await Task.sleep(for: .milliseconds(10))
        }

        final class ModeState: @unchecked Sendable {
            private let lock = NSLock()
            var failFirstOnly = true
            var failAll408 = false
            var slowSecondChunkSec: TimeInterval = 3.2 // > 3.0s initial backoff so chunk #1 becomes due again mid-pass!
            var attempts = 0
            var succeededIDs: [String] = []
            func nextDecision(cid: String) -> (ok: Bool, sleepSec: TimeInterval) {
                lock.withLock {
                    attempts += 1
                    if failAll408 { return (false, 0) }
                    if failFirstOnly && attempts == 1 { return (false, 0) }
                    let sleep = (failFirstOnly && attempts == 2) ? slowSecondChunkSec : 0
                    succeededIDs.append(cid)
                    return (true, sleep)
                }
            }
            func setFailAll(_ value: Bool) { lock.withLock { failAll408 = value; failFirstOnly = false; attempts = 0 } }
            var snapshotSucceeded: [String] { lock.withLock { succeededIDs } }
        }
        let state = ModeState()
        let client = try makeStubClient { req, body in
            if req.url?.path.hasSuffix("/v1/audio/chunks") == true {
                let meta = Self.decodeMeta(from: req) ?? [:]
                let cid = (meta["chunk_id"] as? String ?? "").lowercased()
                let decision = state.nextDecision(cid: cid)
                if decision.sleepSec > 0 { Thread.sleep(forTimeInterval: decision.sleepSec) }
                if !decision.ok {
                    return (408, [:], Data("Request Timeout".utf8))
                }
                let r: [String: Any] = [
                    "accepted": true, "deduplicated": false, "chunk_id": cid,
                    "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                    "sha256": Self.sha256Hex(body), "transcription_status": "pending",
                ]
                return (200, [:], try! JSONSerialization.data(withJSONObject: r))
            }
            return (200, ["Content-Type": "application/json"], Data("{\"items\":[]}".utf8))
        }

        var linkFailures = 0
        let uploader = AudioUploadCoordinator(
            archive: archive, deviceID: device,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe },
            onLinkFailure: { _ in linkFailures += 1 }
        )

        // Pass 1: chunk #1 returns 408 (3s backoff); chunk #2 takes 3.2s over slow DERP so chunk #1's
        // backoff expires mid-pass. Chunks #3 and #4 MUST still upload in the same pass without premature abort!
        await uploader.drainUploadQueue()
        XCTAssertEqual(linkFailures, 0, "Isolated single 408 must NOT invoke onLinkFailure / reconnect churn")
        XCTAssertEqual(state.snapshotSucceeded.count, 3, "Remaining 3 healthy chunks must finish in the same pass even after chunk #1's 3s backoff expires")
        let countsAfter1 = try await archive.macAudioUploadCounts()
        XCTAssertEqual(countsAfter1.uploaded, 3)
        XCTAssertEqual(countsAfter1.failed, 1)
        // Idle backed-off failedCount alone (pendingCount == 0) must NOT starve opportunistic summary syncs!
        XCTAssertFalse(uploader.shouldDeferBulkBackgroundSync, "Idle backed-off failed chunk alone must not keep bulk sync deferred")

        // Pass 1b: Isolated 408 on the ONLY pending chunk in `deliverInBackgroundPass` must throw so
        // `PhoneContextDelivery` keeps BGProcessingTask scheduled, while still NOT invoking `onLinkFailure`.
        try await archive.resetTransientMacAudioUploadBackoff()
        state.setFailAll(true)
        do {
            try await uploader.deliverInBackgroundPass(deadline: ContinuousClock.now.advanced(by: .seconds(15)))
            XCTFail("Expected isolated 408 on the only chunk to throw transient failure to PhoneContextDelivery")
        } catch {}
        XCTAssertEqual(linkFailures, 0, "Single isolated 408 in background pass must not tear down tunnel via onLinkFailure")

        // Pass 2: 2 consecutive 408s escalate to onLinkFailure and stop cleanly.
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-10))
        try await archive.resetTransientMacAudioUploadBackoff()
        state.setFailAll(true)
        await uploader.drainUploadQueue()
        XCTAssertEqual(linkFailures, 1, "Two consecutive 408s must escalate to onLinkFailure once and abort")
    }

    /// 3-Lane speech priority:
    /// 1) Speech chunks upload strictly ahead of newer likely-silent chunks; silent chunks still backfill cleanly (never dropped).
    /// 2) On a slow background pass, once speech uploads succeed, the coordinator yields remaining OS budget instead of backfilling silence.
    func testSpeechChunksUploadBeforeLikelySilentAndSlowBackgroundYieldsAfterSpeech() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMo3Lane-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let device = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        let now = Date()

        let speechOld = try await stageAACChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-300), amplitude: 0.15)
        try await Task.sleep(for: .milliseconds(15))
        let silentMid = try await stageAACChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-240), amplitude: 0.0)
        try await Task.sleep(for: .milliseconds(15))
        let speechNew = try await stageAACChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-180), amplitude: 0.15)
        try await Task.sleep(for: .milliseconds(15))
        let silentNewest = try await stageAACChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-120), amplitude: 0.0)

        XCTAssertFalse(speechOld.isLikelySilent)
        XCTAssertFalse(speechNew.isLikelySilent)
        XCTAssertTrue(silentMid.isLikelySilent)
        XCTAssertTrue(silentNewest.isLikelySilent)

        final class OrderBox: @unchecked Sendable {
            private let lock = NSLock()
            var uploaded: [String] = []
            var delaySec: TimeInterval = 0.0
            func record(_ cid: String) { lock.withLock { uploaded.append(cid) } }
            func setDelay(_ d: TimeInterval) { lock.withLock { delaySec = d } }
            var currentDelay: TimeInterval { lock.withLock { delaySec } }
            var snapshot: [String] { lock.withLock { uploaded } }
        }
        let box = OrderBox()
        // Sleep 0.55s per chunk so even a ~30 KB 1s m4a container stays well below 120 KB/s (slow DERP).
        box.setDelay(0.55)
        let client = try makeStubClient { req, body in
            if req.url?.path.hasSuffix("/v1/audio/chunks") == true {
                let d = box.currentDelay
                if d > 0 { Thread.sleep(forTimeInterval: d) }
                let meta = Self.decodeMeta(from: req) ?? [:]
                let cid = (meta["chunk_id"] as? String ?? "").lowercased()
                box.record(cid)
                let r: [String: Any] = [
                    "accepted": true, "deduplicated": false, "chunk_id": cid,
                    "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                    "sha256": Self.sha256Hex(body), "transcription_status": "pending",
                ]
                return (200, [:], try! JSONSerialization.data(withJSONObject: r))
            }
            return (200, ["Content-Type": "application/json"], Data("{\"items\":[]}".utf8))
        }

        let uploader = AudioUploadCoordinator(
            archive: archive, deviceID: device,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe }
        )

        // 1. Slow background pass: uploads BOTH speech chunks (newest first) and then yields BEFORE silent chunks!
        try await uploader.deliverInBackgroundPass(deadline: ContinuousClock.now.advanced(by: .seconds(20)))
        XCTAssertEqual(
            box.snapshot,
            [speechNew.chunkID, speechOld.chunkID].map { $0.uuidString.lowercased() },
            "Slow background pass must upload speech chunks strictly ahead of silent chunks and stop to sync transcripts"
        )
        XCTAssertTrue(uploader.shouldDeferBulkBackgroundSync, "Active slow link with remaining silent queue must signal bulk deferral")

        // 2. Subsequent slow background pass with ONLY silent chunks left must backfill ALL silent chunks
        //    (not stop after 1 silent chunk, because `uploadedSpeechInPass == false`).
        try await uploader.deliverInBackgroundPass(deadline: ContinuousClock.now.advanced(by: .seconds(20)))
        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 4, "Silent-only slow background pass must backfill remaining silent chunks cleanly")
        XCTAssertEqual(counts.pending, 0)
    }

    /// Slow-link summary storm guard: while `shouldDeferBulkBackfill` is true, opportunistic
    /// `syncCompletedSummaries(minimumInterval: >0)` yields completely and watermark-triggered syncs
    /// cap to 1 compact page (`limit=40`) with a 60s mid-backfill cooldown.
    func testSummaryBackfillYieldsDuringActiveSlowLinkAudioUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoSumDefer-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())

        final class FeedTracker: @unchecked Sendable {
            private let lock = NSLock()
            var limits: [Int] = []
            var callCount = 0
            var failNextWith408 = false
            func setFail408(_ value: Bool) { lock.withLock { failNextWith408 = value } }
            func record(limit: Int) -> (call: Int, fail408: Bool) {
                lock.withLock {
                    callCount += 1
                    limits.append(limit)
                    let fail = failNextWith408
                    failNextWith408 = false
                    return (callCount, fail)
                }
            }
            var snapshot: (count: Int, limits: [Int]) { lock.withLock { (callCount, limits) } }
        }
        let tracker = FeedTracker()
        let client = try makeStubClient { req, _ in
            if req.url?.path.hasSuffix("/v1/summaries/completed") == true {
                let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
                let limit = Int(comps?.queryItems?.first(where: { $0.name == "limit" })?.value ?? "0") ?? 0
                let step = tracker.record(limit: limit)
                if step.fail408 {
                    return (408, [:], Data("Timeout".utf8))
                }
                let n = step.call
                let body: [String: Any] = [
                    "items": [[
                        "id": "sum-\(n)", "fingerprint": "fp-\(n)", "text": "摘要 \(n)", "finished": 1798000000.0 + Double(n)
                    ]],
                    "cursor": "cur-\(n)",
                    "has_more": n < 4,
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            return (200, ["Content-Type": "application/json"], Data("{}".utf8))
        }

        let conn = AgentConnection(
            workspaceID: UUID(), assistantID: UUID(), instanceID: UUID(),
            baseURL: URL(string: "http://127.0.0.1:19876/momo")!,
            dataURL: URL(string: "http://127.0.0.1:19876/context")!,
            network: "tailscale"
        )
        let summaries = try PhoneRecordingSummaries(directory: root, archive: archive, connection: conn, client: client)
        final class DeferFlag {
            var active = true
            var linkFailures = 0
        }
        let deferFlag = DeferFlag()
        summaries.shouldDeferBulkBackfill = { deferFlag.active }
        summaries.onLinkFailure = { _ in deferFlag.linkFailures += 1 }

        // 1. Opportunistic periodic syncs (minimumInterval > 0) skip completely while slow audio upload is active.
        await summaries.syncCompletedSummaries(minimumInterval: 15)
        await summaries.syncCompletedSummaries(minimumInterval: 30)
        XCTAssertEqual(tracker.snapshot.count, 0, "Periodic summary backfill must yield completely during active slow-link audio upload")

        // 2. Page-1 408 timeout while deferred must NOT invoke onLinkFailure and MUST arm the 60s cooldown!
        tracker.setFail408(true)
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "wm-1")
        XCTAssertEqual(tracker.snapshot.count, 1)
        XCTAssertEqual(tracker.snapshot.limits, [40])
        XCTAssertEqual(deferFlag.linkFailures, 0, "Deferred summary timeout must not trigger tunnel reconnect churn")

        // 3. Automated watermark follow-up after Page-1 timeout stays cooled down while slow link audio upload is active,
        //    whereas an explicit foreground pull-to-refresh (`minimumInterval: 0, remoteWatermark: nil`) still fetches 1 compact page!
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "wm-2")
        XCTAssertEqual(tracker.snapshot.count, 1, "Automated watermark follow-up must stay cooled down during active slow upload")
        await summaries.syncCompletedSummaries(minimumInterval: 0)
        XCTAssertEqual(tracker.snapshot.count, 2, "Explicit foreground pull-to-refresh must not be dropped by 60s mid-backfill cooldown")
        XCTAssertEqual(tracker.snapshot.limits, [40, 40])

        // 3b. Reconnect resets cooldown state cleanly.
        summaries.resetCompletedFeedAvailability()
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "wm-2")
        XCTAssertEqual(tracker.snapshot.count, 3)
        XCTAssertEqual(tracker.snapshot.limits, [40, 40, 40])

        // 4. Once slow audio upload completes, normal multi-page backfill finishes the remaining page.
        deferFlag.active = false
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "wm-2")
        XCTAssertEqual(tracker.snapshot.count, 4)
        XCTAssertEqual(tracker.snapshot.limits, [40, 40, 40, 120])
    }

    func testAudioUploadYieldsWhilePriorityChatOutboxTransferIsActive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoPriorityYield-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let device = UUID(), session = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: session, seconds: 1, wallClock: Date())

        var chatUploading = true
        let uploadStarted = expectation(description: "Audio upload started only after chat outbox finished")
        final class HitCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func inc() -> Int { lock.withLock { count += 1; return count } }
            var value: Int { lock.withLock { count } }
        }
        let hits = HitCounter()
        let client = try makeStubClient { req, body in
            if req.url?.path.hasSuffix("/v1/audio/chunks") == true {
                if hits.inc() == 1 { uploadStarted.fulfill() }
                let meta = Self.decodeMeta(from: req) ?? [:]
                let cid = (meta["chunk_id"] as? String ?? "").lowercased()
                let r: [String: Any] = ["accepted": true, "deduplicated": false, "chunk_id": cid, "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")", "sha256": Self.sha256Hex(body), "transcription_status": "pending"]
                return (200, [:], try! JSONSerialization.data(withJSONObject: r))
            }
            return (200, [:], Data("{\"items\":[]}".utf8))
        }
        let probe = MacSpeechStatusProbe(client: client)
        let uploader = AudioUploadCoordinator(
            archive: archive,
            deviceID: device,
            speechStatusProvider: { probe },
            shouldYieldForPriorityTransfer: { chatUploading }
        )

        let drainTask = Task { await uploader.drainUploadQueue() }
        // Give the upload loop multiple yield ticks (250ms each) while chatUploading == true.
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(hits.value, 0, "Background audio bulk upload must yield while a chat attachment upload is active")

        chatUploading = false
        await fulfillment(of: [uploadStarted], timeout: 3)
        await drainTask.value
        XCTAssertEqual(hits.value, 1, "Audio upload must resume promptly once chat outbox upload finishes")
    }

    private func stageAACChunk(
        in archive: ArchiveStore,
        root: URL,
        sessionID: UUID,
        seconds: Int,
        wallClock: Date,
        amplitude: Float
    ) async throws -> (chunkID: UUID, sha256: String, isLikelySilent: Bool) {
        let writer = try AACSegmentWriter(
            directory: root.appendingPathComponent("aac-\(UUID().uuidString)"),
            sessionID: sessionID,
            epochID: UUID(),
            sourceDeviceID: UUID(),
            sourceBuild: "robustness-aac",
            sourceKind: .watch,
            inputSampleRate: 16_000,
            targetSeconds: Double(seconds),
            wallClockAnchor: wallClock,
            timezoneOffset: 28_800
        )
        var samples = [Float](repeating: 0, count: 4_000)
        if amplitude > 0 {
            for i in 0..<4_000 {
                samples[i] = sin(Float(i) * 2 * .pi * 440 / 16_000) * amplitude
            }
        }
        var chunks: [EncodedChunk] = []
        let totalBatches = max(1, (seconds * 16_000) / 4_000)
        for _ in 0..<totalBatches {
            chunks.append(contentsOf: try writer.append(samples))
        }
        chunks.append(contentsOf: try writer.finish())
        let produced = try XCTUnwrap(chunks.first)
        let res = try await archive.commitReceivedChunk(
            archive.inbox.preserve(fileURL: produced.audioURL, envelope: produced.envelope)
        )
        switch res {
        case .accepted(let receipt), .restored(let receipt), .duplicate(let receipt):
            _ = try await archive.applyReceipts([ReceiptApplied(receipt: receipt)])
        default:
            XCTFail("Expected accepted AAC chunk, got \(res)")
        }
        return (
            produced.envelope.manifest.chunkID,
            produced.envelope.manifest.audioSHA256,
            produced.envelope.manifest.isLikelySilent
        )
    }

    /// Slow-link 408 bleed-stop: an isolated single HTTP 408 MUST NOT trigger `onLinkFailure` or abort
    /// the upload pass; two consecutive HTTP 408s MUST escalate to `onLinkFailure` and stop cleanly.
    func testIsolatedSingle408ContinuesWithoutLinkFailureAndTwoConsecutive408sEscalate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMo408Resilience-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let device = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        let now = Date()

        var ids: [UUID] = []
        for i in 0..<4 {
            let c = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(Double(-300 + i * 60)))
            ids.append(c.chunkID)
            try await Task.sleep(for: .milliseconds(10))
        }

        final class ModeState: @unchecked Sendable {
            private let lock = NSLock()
            var failFirstOnly = true
            var failAll408 = false
            var slowSecondChunkSec: TimeInterval = 3.2 // > 3.0s initial backoff so chunk #1 becomes due again mid-pass!
            var attempts = 0
            var succeededIDs: [String] = []
            func nextDecision(cid: String) -> (ok: Bool, sleepSec: TimeInterval) {
                lock.withLock {
                    attempts += 1
                    if failAll408 { return (false, 0) }
                    if failFirstOnly && attempts == 1 { return (false, 0) }
                    let sleep = (failFirstOnly && attempts == 2) ? slowSecondChunkSec : 0
                    succeededIDs.append(cid)
                    return (true, sleep)
                }
            }
            func setFailAll(_ value: Bool) { lock.withLock { failAll408 = value; failFirstOnly = false; attempts = 0 } }
            var snapshotSucceeded: [String] { lock.withLock { succeededIDs } }
        }
        let state = ModeState()
        let client = try makeStubClient { req, body in
            if req.url?.path.hasSuffix("/v1/audio/chunks") == true {
                let meta = Self.decodeMeta(from: req) ?? [:]
                let cid = (meta["chunk_id"] as? String ?? "").lowercased()
                let decision = state.nextDecision(cid: cid)
                if decision.sleepSec > 0 { Thread.sleep(forTimeInterval: decision.sleepSec) }
                if !decision.ok {
                    return (408, [:], Data("Request Timeout".utf8))
                }
                let r: [String: Any] = [
                    "accepted": true, "deduplicated": false, "chunk_id": cid,
                    "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                    "sha256": Self.sha256Hex(body), "transcription_status": "pending",
                ]
                return (200, [:], try! JSONSerialization.data(withJSONObject: r))
            }
            return (200, ["Content-Type": "application/json"], Data("{\"items\":[]}".utf8))
        }

        var linkFailures = 0
        let uploader = AudioUploadCoordinator(
            archive: archive, deviceID: device,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe },
            onLinkFailure: { _ in linkFailures += 1 }
        )

        // Pass 1: chunk #1 returns 408 (3s backoff); chunk #2 takes 3.2s over slow DERP so chunk #1's
        // backoff expires mid-pass. Chunks #3 and #4 MUST still upload in the same pass without premature abort!
        await uploader.drainUploadQueue()
        XCTAssertEqual(linkFailures, 0, "Isolated single 408 must NOT invoke onLinkFailure / reconnect churn")
        XCTAssertEqual(state.snapshotSucceeded.count, 3, "Remaining 3 healthy chunks must finish in the same pass even after chunk #1's 3s backoff expires")
        let countsAfter1 = try await archive.macAudioUploadCounts()
        XCTAssertEqual(countsAfter1.uploaded, 3)
        XCTAssertEqual(countsAfter1.failed, 1)
        // Idle backed-off failedCount alone (pendingCount == 0) must NOT starve opportunistic summary syncs!
        XCTAssertFalse(uploader.shouldDeferBulkBackgroundSync, "Idle backed-off failed chunk alone must not keep bulk sync deferred")

        // Pass 1b: Isolated 408 on the ONLY pending chunk in `deliverInBackgroundPass` must throw so
        // `PhoneContextDelivery` keeps BGProcessingTask scheduled, while still NOT invoking `onLinkFailure`.
        try await archive.resetTransientMacAudioUploadBackoff()
        state.setFailAll(true)
        do {
            try await uploader.deliverInBackgroundPass(deadline: ContinuousClock.now.advanced(by: .seconds(15)))
            XCTFail("Expected isolated 408 on the only chunk to throw transient failure to PhoneContextDelivery")
        } catch {}
        XCTAssertEqual(linkFailures, 0, "Single isolated 408 in background pass must not tear down tunnel via onLinkFailure")

        // Pass 2: 2 consecutive 408s escalate to onLinkFailure and stop cleanly.
        _ = try await stagePCMChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-10))
        try await archive.resetTransientMacAudioUploadBackoff()
        state.setFailAll(true)
        await uploader.drainUploadQueue()
        XCTAssertEqual(linkFailures, 1, "Two consecutive 408s must escalate to onLinkFailure once and abort")
    }

    /// 3-Lane speech priority:
    /// 1) Speech chunks upload strictly ahead of newer likely-silent chunks; silent chunks still backfill cleanly (never dropped).
    /// 2) On a slow background pass, once speech uploads succeed, the coordinator yields remaining OS budget instead of backfilling silence.
    func testSpeechChunksUploadBeforeLikelySilentAndSlowBackgroundYieldsAfterSpeech() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMo3Lane-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let device = UUID()
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: device)
        let now = Date()

        let speechOld = try await stageAACChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-300), amplitude: 0.15)
        try await Task.sleep(for: .milliseconds(15))
        let silentMid = try await stageAACChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-240), amplitude: 0.0)
        try await Task.sleep(for: .milliseconds(15))
        let speechNew = try await stageAACChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-180), amplitude: 0.15)
        try await Task.sleep(for: .milliseconds(15))
        let silentNewest = try await stageAACChunk(in: archive, root: root, sessionID: UUID(), seconds: 1, wallClock: now.addingTimeInterval(-120), amplitude: 0.0)

        XCTAssertFalse(speechOld.isLikelySilent)
        XCTAssertFalse(speechNew.isLikelySilent)
        XCTAssertTrue(silentMid.isLikelySilent)
        XCTAssertTrue(silentNewest.isLikelySilent)

        final class OrderBox: @unchecked Sendable {
            private let lock = NSLock()
            var uploaded: [String] = []
            var delaySec: TimeInterval = 0.0
            func record(_ cid: String) { lock.withLock { uploaded.append(cid) } }
            func setDelay(_ d: TimeInterval) { lock.withLock { delaySec = d } }
            var currentDelay: TimeInterval { lock.withLock { delaySec } }
            var snapshot: [String] { lock.withLock { uploaded } }
        }
        let box = OrderBox()
        // Sleep 0.55s per chunk so even a ~30 KB 1s m4a container stays well below 120 KB/s (slow DERP).
        box.setDelay(0.55)
        let client = try makeStubClient { req, body in
            if req.url?.path.hasSuffix("/v1/audio/chunks") == true {
                let d = box.currentDelay
                if d > 0 { Thread.sleep(forTimeInterval: d) }
                let meta = Self.decodeMeta(from: req) ?? [:]
                let cid = (meta["chunk_id"] as? String ?? "").lowercased()
                box.record(cid)
                let r: [String: Any] = [
                    "accepted": true, "deduplicated": false, "chunk_id": cid,
                    "source_id": "\(meta["library_id"] ?? "")/\(meta["session_id"] ?? "")",
                    "sha256": Self.sha256Hex(body), "transcription_status": "pending",
                ]
                return (200, [:], try! JSONSerialization.data(withJSONObject: r))
            }
            return (200, ["Content-Type": "application/json"], Data("{\"items\":[]}".utf8))
        }

        let uploader = AudioUploadCoordinator(
            archive: archive, deviceID: device,
            speechStatusProvider: { [probe = MacSpeechStatusProbe(client: client)] in probe }
        )

        // 1. Slow background pass: uploads BOTH speech chunks (newest first) and then yields BEFORE silent chunks!
        try await uploader.deliverInBackgroundPass(deadline: ContinuousClock.now.advanced(by: .seconds(20)))
        XCTAssertEqual(
            box.snapshot,
            [speechNew.chunkID, speechOld.chunkID].map { $0.uuidString.lowercased() },
            "Slow background pass must upload speech chunks strictly ahead of silent chunks and stop to sync transcripts"
        )
        XCTAssertTrue(uploader.shouldDeferBulkBackgroundSync, "Active slow link with remaining silent queue must signal bulk deferral")

        // 2. Subsequent slow background pass with ONLY silent chunks left must backfill ALL silent chunks
        //    (not stop after 1 silent chunk, because `uploadedSpeechInPass == false`).
        try await uploader.deliverInBackgroundPass(deadline: ContinuousClock.now.advanced(by: .seconds(20)))
        let counts = try await archive.macAudioUploadCounts()
        XCTAssertEqual(counts.uploaded, 4, "Silent-only slow background pass must backfill remaining silent chunks cleanly")
        XCTAssertEqual(counts.pending, 0)
    }

    /// Slow-link summary storm guard: while `shouldDeferBulkBackfill` is true, opportunistic
    /// `syncCompletedSummaries(minimumInterval: >0)` yields completely and watermark-triggered syncs
    /// cap to 1 compact page (`limit=40`) with a 60s mid-backfill cooldown.
    func testSummaryBackfillYieldsDuringActiveSlowLinkAudioUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoSumDefer-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())

        final class FeedTracker: @unchecked Sendable {
            private let lock = NSLock()
            var limits: [Int] = []
            var callCount = 0
            var failNextWith408 = false
            func setFail408(_ value: Bool) { lock.withLock { failNextWith408 = value } }
            func record(limit: Int) -> (call: Int, fail408: Bool) {
                lock.withLock {
                    callCount += 1
                    limits.append(limit)
                    let fail = failNextWith408
                    failNextWith408 = false
                    return (callCount, fail)
                }
            }
            var snapshot: (count: Int, limits: [Int]) { lock.withLock { (callCount, limits) } }
        }
        let tracker = FeedTracker()
        let client = try makeStubClient { req, _ in
            if req.url?.path.hasSuffix("/v1/summaries/completed") == true {
                let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
                let limit = Int(comps?.queryItems?.first(where: { $0.name == "limit" })?.value ?? "0") ?? 0
                let step = tracker.record(limit: limit)
                if step.fail408 {
                    return (408, [:], Data("Timeout".utf8))
                }
                let n = step.call
                let body: [String: Any] = [
                    "items": [[
                        "id": "sum-\(n)", "fingerprint": "fp-\(n)", "text": "摘要 \(n)", "finished": 1798000000.0 + Double(n)
                    ]],
                    "cursor": "cur-\(n)",
                    "has_more": n < 4,
                ]
                return (200, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: body))
            }
            return (200, ["Content-Type": "application/json"], Data("{}".utf8))
        }

        let conn = AgentConnection(
            workspaceID: UUID(), assistantID: UUID(), instanceID: UUID(),
            baseURL: URL(string: "http://127.0.0.1:19876/momo")!,
            dataURL: URL(string: "http://127.0.0.1:19876/context")!,
            network: "tailscale"
        )
        let summaries = try PhoneRecordingSummaries(directory: root, archive: archive, connection: conn, client: client)
        final class DeferFlag {
            var active = true
            var linkFailures = 0
        }
        let deferFlag = DeferFlag()
        summaries.shouldDeferBulkBackfill = { deferFlag.active }
        summaries.onLinkFailure = { _ in deferFlag.linkFailures += 1 }

        // 1. Opportunistic periodic syncs (minimumInterval > 0) skip completely while slow audio upload is active.
        await summaries.syncCompletedSummaries(minimumInterval: 15)
        await summaries.syncCompletedSummaries(minimumInterval: 30)
        XCTAssertEqual(tracker.snapshot.count, 0, "Periodic summary backfill must yield completely during active slow-link audio upload")

        // 2. Page-1 408 timeout while deferred must NOT invoke onLinkFailure and MUST arm the 60s cooldown!
        tracker.setFail408(true)
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "wm-1")
        XCTAssertEqual(tracker.snapshot.count, 1)
        XCTAssertEqual(tracker.snapshot.limits, [40])
        XCTAssertEqual(deferFlag.linkFailures, 0, "Deferred summary timeout must not trigger tunnel reconnect churn")

        // 3. Automated watermark follow-up after Page-1 timeout stays cooled down while slow link audio upload is active,
        //    whereas an explicit foreground pull-to-refresh (`minimumInterval: 0, remoteWatermark: nil`) still fetches 1 compact page!
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "wm-2")
        XCTAssertEqual(tracker.snapshot.count, 1, "Automated watermark follow-up must stay cooled down during active slow upload")
        await summaries.syncCompletedSummaries(minimumInterval: 0)
        XCTAssertEqual(tracker.snapshot.count, 2, "Explicit foreground pull-to-refresh must not be dropped by 60s mid-backfill cooldown")
        XCTAssertEqual(tracker.snapshot.limits, [40, 40])

        // 3b. Reconnect resets cooldown state cleanly.
        summaries.resetCompletedFeedAvailability()
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "wm-2")
        XCTAssertEqual(tracker.snapshot.count, 3)
        XCTAssertEqual(tracker.snapshot.limits, [40, 40, 40])

        // 4. Once slow audio upload completes, normal multi-page backfill finishes the remaining page.
        deferFlag.active = false
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "wm-2")
        XCTAssertEqual(tracker.snapshot.count, 4)
        XCTAssertEqual(tracker.snapshot.limits, [40, 40, 40, 120])
    }
}
