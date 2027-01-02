import Foundation
import XCTest
import MoMoAgentClient
@testable import MoMoArchive
import MoMoContracts
@testable import MoMoAgent

@MainActor
final class RemoteContextSyncTests: XCTestCase {
    func testUnverifiedLegacyCacheWaitsForRefreshAndForeignWorkspaceCacheIsRejected() async throws {
        let (sync, root, archive, connection) = try fixture()
        await sync.refreshMemories()
        sync.background()
        let file = root.appendingPathComponent("memories-cache.json")
        var cache = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        cache.removeValue(forKey: "workspaceID")
        try JSONSerialization.data(withJSONObject: cache).write(to: file)
        let restored = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                           key: "fixture", configuration: configuration())
        XCTAssertTrue(restored.memories.isEmpty)
        XCTAssertNil(restored.lastSynced)
        await restored.refreshMemories()
        XCTAssertEqual(restored.memories.count, 1)
        restored.background()
        cache["workspaceID"] = UUID().uuidString
        try JSONSerialization.data(withJSONObject: cache).write(to: file)
        XCTAssertThrowsError(try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                                key: "fixture", configuration: configuration()))
    }

    func testIdentityMismatchCannotAdvanceNotebookCache() async throws {
        let (sync, root, _, _) = try fixture()
        await sync.refresh()
        let last = try XCTUnwrap(sync.lastSynced)
        let file = root.appendingPathComponent("memories-cache.json")
        let saved = try Data(contentsOf: file)
        sync.background()
        MemoryResponse.state.reset(UUID())
        await sync.refresh()
        XCTAssertEqual(sync.lastSynced, last)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        XCTAssertNotNil(sync.failure)
    }

    func testLegacyNotebookRequiresMatchingIdentityBeforeCommit() async throws {
        let (sync, root, _, _) = try fixture()
        MemoryResponse.state.legacyMemory = true
        await sync.refreshMemories()
        let last = try XCTUnwrap(sync.lastSynced)
        let file = root.appendingPathComponent("memories-cache.json")
        let saved = try Data(contentsOf: file)
        sync.background()
        MemoryResponse.state.reset(UUID())
        MemoryResponse.state.legacyMemory = true
        await sync.refreshMemories()
        XCTAssertEqual(sync.lastSynced, last)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        XCTAssertNotNil(sync.failure)
    }

    func testLegacyNotebookKeepsCacheWhenIdentityCannotBeVerified() async throws {
        let (sync, _, _, _) = try fixture()
        MemoryResponse.state.legacyMemory = true
        await sync.refreshMemories()
        let last = try XCTUnwrap(sync.lastSynced)
        sync.background()
        MemoryResponse.state.rejectStatus = true
        await sync.refreshMemories()
        XCTAssertNil(sync.failure, "One transient failure keeps the cached notebook available without a banner")
        XCTAssertEqual(sync.lastSynced, last)
        await sync.refreshMemories()
        XCTAssertEqual(sync.lastSynced, last)
        XCTAssertNotNil(sync.failure)
    }

    func testCancelledUploadCleanupCannotClearReplacementTask() async throws {
        let (sync, root, archive, _) = try fixture()
        _ = try await summaryWindow(archive: archive, root: root)
        let first = expectation(description: "Old source request held")
        MemoryResponse.state.holdNextSource(first)
        let old = Task { try await sync.synchronize(includeMemories: false) }
        await fulfillment(of: [first], timeout: 5)
        sync.cancelSynchronization()
        MemoryResponse.state.releaseSource()
        let second = expectation(description: "Replacement source request held")
        MemoryResponse.state.holdNextSource(second)
        defer { MemoryResponse.state.releaseSource() }
        let replacement = Task { try await sync.synchronize(includeMemories: false) }
        await fulfillment(of: [second], timeout: 5)
        do { try await old.value; XCTFail("Old delivery must be cancelled") } catch { }
        XCTAssertTrue(sync.isUploadingSources)
        MemoryResponse.state.releaseSource()
        try await replacement.value
        XCTAssertFalse(sync.isUploadingSources)
        XCTAssertEqual(sync.pendingSources, 0)
    }

    func testCorruptNotebookCachePreservesSourceOutboxAndCanRecover() async throws {
        let (sync, root, archive, connection) = try fixture()
        _ = try await summaryWindow(archive: archive, root: root)
        MemoryResponse.state.rejectSources = true
        do { try await sync.synchronize(includeMemories: false) } catch { }
        let cache = root.appendingPathComponent("memories-cache.json")
        let invalid = Data("incomplete".utf8)
        try invalid.write(to: cache)
        let restored = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                            key: "fixture", configuration: configuration())
        XCTAssertEqual(restored.pendingSources, 1)
        XCTAssertNotNil(restored.failure)
        XCTAssertEqual(try Data(contentsOf: cache), invalid, "Opening a broken cache does not delete it")
        await restored.refreshMemories()
        XCTAssertNil(restored.failure)
        XCTAssertEqual(restored.memories.count, 1)
        XCTAssertEqual(restored.pendingSources, 1)
        restored.background()
    }

    func testSlowReviewMetadataDoesNotHoldNotebookRead() async throws {
        let (sync, _, _, _) = try fixture()
        let entered = expectation(description: "Review request held")
        MemoryResponse.state.holdNextStatus(entered)
        defer { MemoryResponse.state.releaseStatus(); sync.background() }
        let read = Task { await sync.refreshMemories() }
        await fulfillment(of: [entered], timeout: 5)
        await read.value
        XCTAssertNotNil(sync.lastSynced)
        XCTAssertFalse(sync.isSyncing)
        XCTAssertEqual(sync.memories.count, 1)
    }

    func testOversizedSourceRemainsStoredWithoutAutomaticReplayAndCanBeRetried() async throws {
        let (sync, root, archive, _) = try fixture()
        _ = try await summaryWindow(archive: archive, root: root)
        MemoryResponse.state.sourceFailureStatus = 413
        try await sync.synchronize(includeMemories: false)
        XCTAssertEqual(sync.pendingSources, 1)
        XCTAssertFalse(sync.needsDelivery)
        XCTAssertNotNil(sync.sourceDeliveryFailure)
        let count = MemoryResponse.state.sourceAttempts
        try await sync.synchronize(includeMemories: false)
        XCTAssertEqual(MemoryResponse.state.sourceAttempts, count)
        MemoryResponse.state.sourceFailureStatus = nil
        try sync.allowSourceDeliveryRetry()
        try await sync.synchronize(includeMemories: false)
        XCTAssertEqual(sync.pendingSources, 0)
        XCTAssertFalse(sync.sources.isEmpty, "Acknowledgement must retain complete source references")
    }

    func testSourceRetryAfterDoesNotBlockNotesAndSurvivesForegroundRetry() async throws {
        let (sync, root, archive, _) = try fixture()
        _ = try await summaryWindow(archive: archive, root: root)
        MemoryResponse.state.sourceFailureStatus = 429
        do { try await sync.synchronize(includeMemories: false); XCTFail() } catch { }
        let count = MemoryResponse.state.sourceAttempts
        sync.background()
        try sync.allowSourceDeliveryRetry()
        do { try await sync.synchronize(includeMemories: false); XCTFail() } catch { }
        XCTAssertEqual(MemoryResponse.state.sourceAttempts, count)
        await sync.refreshMemories()
        XCTAssertNotNil(sync.lastSynced)
        sync.background()
    }

    func testMemoryRefreshFinishesDuringHeldUploadAndBothCachesSurviveRestart() async throws {
        let (sync, root, archive, connection) = try fixture()
        _ = try await summaryWindow(archive: archive, root: root)
        let entered = expectation(description: "Source receipt held")
        MemoryResponse.state.holdNextSource(entered)
        defer { MemoryResponse.state.releaseSource() }
        let upload = Task { try await sync.synchronize(includeMemories: false) }
        await fulfillment(of: [entered], timeout: 5)
        await sync.refreshMemories()
        XCTAssertNotNil(sync.lastSynced)
        XCTAssertFalse(sync.isSyncing)
        XCTAssertTrue(sync.isUploadingSources)
        let memoryFile = root.appendingPathComponent("memories-cache.json")
        let saved = try Data(contentsOf: memoryFile)
        MemoryResponse.state.releaseSource()
        try await upload.value
        XCTAssertEqual(try Data(contentsOf: memoryFile), saved, "A source receipt must not rewrite notebook cache")
        let reopened = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                            key: "fixture", configuration: configuration())
        XCTAssertEqual(reopened.memories, sync.memories)
        XCTAssertFalse(reopened.needsDelivery)
        XCTAssertNotNil(reopened.lastSourcesSent)
    }

    func testCancelledMemoryTaskCannotCaptureForegroundRefreshOrReviveDeletedNote() async throws {
        let (sync, _, _, _) = try fixture()
        await sync.refreshMemories()
        let note = try XCTUnwrap(sync.memories.first)
        let entered = expectation(description: "Old notebook response held")
        MemoryResponse.state.holdNextMemory(entered)
        defer { MemoryResponse.state.releaseMemory() }
        let old = Task { await sync.refreshMemories() }
        await fulfillment(of: [entered], timeout: 5)
        sync.background()
        MemoryResponse.state.allowForget = true
        await sync.forget(note)
        XCTAssertTrue(sync.memories.isEmpty)
        XCTAssertFalse(sync.isSyncing)
        MemoryResponse.state.releaseMemory()
        await old.value
        XCTAssertTrue(sync.memories.isEmpty, "An older response cannot restore a confirmed deletion")
    }

    func testReviewStatusFailureDoesNotPreventNotebookRead() async throws {
        let (sync, _, _, _) = try fixture()
        MemoryResponse.state.rejectStatus = true
        await sync.refreshMemories()
        XCTAssertNotNil(sync.lastSynced)
        XCTAssertNil(sync.failure)
        XCTAssertEqual(sync.memories.count, 1)
    }

    func testFiveHundredQueuedSourcesStopAfterFirstTransientFailureAndLeaveNotesAvailable() async throws {
        let (sync, root, archive, connection) = try fixture()
        await sync.refresh()
        let path = root.appendingPathComponent("context.json")
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var queued: [String: Any] = [:]
        for _ in 0..<500 {
            let envelope = SourceEnvelope(library: archive.libraryInstanceID, session: UUID(), device: UUID(),
                generation: 0, version: 1, recordedAt: Date(), spans: [.init(id: UUID(), text: String(repeating: "完整录音正文", count: 100), recordedAt: Date())])
            queued[envelope.sessionId] = ["envelope": try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope))]
        }
        state["sources"] = queued
        try JSONSerialization.data(withJSONObject: state).write(to: path)
        let restored = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                            key: "fixture", configuration: configuration())
        MemoryResponse.state.rejectSources = true
        let entered = expectation(description: "First failing source is held")
        MemoryResponse.state.holdNextSource(entered)
        defer { MemoryResponse.state.releaseSource() }
        let upload = Task { try await restored.synchronize(includeMemories: false) }
        await fulfillment(of: [entered], timeout: 10)
        let started = ContinuousClock.now
        await restored.refreshMemories()
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
        XCTAssertNil(restored.failure)
        MemoryResponse.state.releaseSource()
        do { try await upload.value; XCTFail("The source outage must remain visible") } catch { }
        XCTAssertEqual(MemoryResponse.state.sourceAttempts, 1)
        XCTAssertEqual(restored.pendingSources, 500)
        XCTAssertTrue(restored.needsDelivery)
    }

    func testStickerObservationSurvivesSourceReceiptAndRestartUntilExplicitlyDisabled() async throws {
        let (sync, root, archive, connection) = try fixture()
        try sync.markSourcesChanged()
        let firstRevision = sync.sourceChangeRevision
        try await sync.synchronize(includeMemories: false)
        XCTAssertFalse(sync.needsDelivery)
        XCTAssertTrue(sync.needsIllustrationRefresh, "Source acceptance happens before the Mac finishes generating")
        let restored = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                           key: "fixture", configuration: configuration())
        XCTAssertTrue(restored.needsIllustrationRefresh)
        XCTAssertTrue(restored.hasUnfinishedIllustrationDownload)
        try restored.didRefreshIllustrations(enabled: true, sourceRevision: firstRevision)
        XCTAssertTrue(restored.needsIllustrationRefresh, "An empty queue can still be in its conversation quiet period")
        XCTAssertFalse(restored.hasUnfinishedIllustrationDownload)
        try restored.markSourcesChanged()
        try restored.didRefreshIllustrations(enabled: false, sourceRevision: firstRevision)
        XCTAssertTrue(restored.needsIllustrationRefresh, "An old refresh cannot retire a newer change")
        try restored.didRefreshIllustrations(enabled: false, sourceRevision: restored.sourceChangeRevision)
        XCTAssertFalse(restored.needsIllustrationRefresh)
        let reopened = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                           key: "fixture", configuration: configuration())
        XCTAssertFalse(reopened.needsIllustrationRefresh)
    }

    func testChangeDuringUploadRemainsPendingAfterTheEarlierReceipt() async throws {
        let (sync, root, archive, connection) = try fixture()
        _ = try await summaryWindow(archive: archive, root: root)
        try sync.markSourcesChanged()
        let received = expectation(description: "Mac received source, receipt still in flight")
        MemoryResponse.state.holdNextSource(received)
        defer { MemoryResponse.state.releaseSource() }
        let upload = Task { try await sync.synchronize(includeMemories: false) }
        await fulfillment(of: [received], timeout: 5)
        try sync.markSourcesChanged()
        MemoryResponse.state.releaseSource()
        try await upload.value
        XCTAssertTrue(sync.needsDelivery, "The earlier receipt cannot acknowledge a newer archive change")
        let restored = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                           key: "fixture", configuration: configuration())
        XCTAssertTrue(restored.needsDelivery)
        let acknowledged = MemoryResponse.state.syncedSourceIDs
        try await restored.synchronize(includeMemories: false)
        XCTAssertFalse(restored.needsDelivery)
        XCTAssertEqual(MemoryResponse.state.syncedSourceIDs, acknowledged)
    }

    func testOfflineBackgroundOutboxSurvivesRestartAndAcknowledgedSourceIsNotReplayed() async throws {
        let (sync, root, archive, connection) = try fixture()
        _ = try await summaryWindow(archive: archive, root: root)
        try sync.markSourcesChanged()
        MemoryResponse.state.rejectSources = true
        do {
            try await sync.synchronize(includeMemories: false)
            XCTFail("The offline source must remain pending")
        } catch { }
        XCTAssertTrue(sync.needsDelivery)
        let restored = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                           key: "fixture", configuration: configuration())
        XCTAssertTrue(restored.needsDelivery)
        MemoryResponse.state.rejectSources = false
        try await restored.synchronize(includeMemories: false)
        XCTAssertFalse(restored.needsDelivery)
        XCTAssertTrue(restored.memories.isEmpty, "Background delivery does not refresh the memory UI")
        let acknowledged = MemoryResponse.state.syncedSourceIDs
        try await restored.synchronize(includeMemories: false)
        XCTAssertEqual(MemoryResponse.state.syncedSourceIDs, acknowledged)
        let reopened = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                           key: "fixture", configuration: configuration())
        XCTAssertFalse(reopened.needsDelivery)
    }

    func testMemoryExcerptOnlyMovesRecognizedSourcePrefix() {
        let stamped = "10/29–30 录音 0fcdf941-b14c-4087-ad0e-a3eab9495fe2 v78 (归属/执行未核)：保留这段内容。"
        let preview = MemoryPreview(text: stamped)
        XCTAssertEqual(preview.date, "10/29–30")
        XCTAssertEqual(preview.text, "保留这段内容。")
        XCTAssertEqual(preview.sourceNote, "归属/执行未核")
        for text in ["11/3 提醒我复测 v2 模型。", "正文里引用 0fcdf941-b14c-4087-ad0e-a3eab9495fe2，不应删除。", "10/29 0fcdf941-b14c-4087-ad0e-a3eab9495fe2 v78", "10/29 录音 invalid-id v78 仍要显示。"] {
            XCTAssertEqual(MemoryPreview(text: text).text, text)
            XCTAssertNil(MemoryPreview(text: text).date)
        }
    }

    func testRecordingSummaryOutboxResumesAndCachesWithoutModelKey() async throws {
        let (sync, root, archive, connection) = try fixture()
        let window = try await summaryWindow(archive: archive, root: root)
        let first = try XCTUnwrap(sync.recordingSummaries)
        let pending = try await first.summaries(for: [window])
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(MemoryResponse.state.requests, 0, "Offline queueing must not wait for the Mac")
        let restored = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection, key: "fixture", configuration: configuration())
        let summaries = try XCTUnwrap(restored.recordingSummaries)
        let received = expectation(description: "Mac summary applied after reopening")
        summaries.onChanged = { received.fulfill() }
        summaries.foreground()
        await fulfillment(of: [received], timeout: 8)
        summaries.background()
        XCTAssertEqual(MemoryResponse.state.requests, 2, "POST admits once; GET retrieves the completed result")
        let cache = try await summaries.summaries(for: [window])
        XCTAssertEqual(cache[window.summaryRevision], "团队决定周五交付。")
        let again = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection, key: "fixture", configuration: configuration())
        let cached = try await again.recordingSummaries?.summaries(for: [window])
        XCTAssertEqual(cached, cache)
        let requests = MemoryResponse.state.requests
        _ = try await archive.deleteSession(id: window.paragraphs[0].source.sessionID)
        let removed = try await again.recordingSummaries?.summaries(for: [window])
        XCTAssertTrue(removed?.isEmpty == true, "Deleted source must never revive its old summary")
        XCTAssertEqual(requests, MemoryResponse.state.requests)
    }

    private func summaryWindow(archive: ArchiveStore, root: URL) async throws -> TimelineWindow {
        let audio = Self.makeWAVFixture(), now = Date()
        let envelope = try ManifestEnvelope(manifest: ChunkManifest(sessionID: UUID(), epochID: UUID(), chunkID: UUID(),
            sourceDeviceID: UUID(), sourceBuild: "tests", sequence: 0, frames: FrameRange(start: 0, count: 1600),
            timebaseHz: 16000, wallClockAnchor: now, timezoneOffset: 28800, codec: .pcmInt16, sampleRate: 16000,
            channels: 1, decodedFrameCount: 1600, byteCount: Int64(audio.count), audioSHA256: ContentHash.sha256(audio),
            sealedAt: now, sourceKind: .fixture))
        let file = root.appendingPathComponent(UUID().uuidString)
        try audio.write(to: file)
        _ = try await archive.commitReceivedChunk(archive.inbox.preserve(fileURL: file, envelope: envelope))
        let claimed = try await archive.claimAnalysisJob(configurationHash: "summary-test")
        let ticket = try XCTUnwrap(claimed)
        let span = TranscriptSpan(chunkID: ticket.chunkID, frames: ticket.manifest.frames,
                                  text: "团队今天讨论了发布安排，明确决定下周五交付第一版，并由小林准备演示材料。")
        _ = try await archive.commitTranscript(ticket: ticket, spans: [span])
        let snapshot = try await archive.transcriptSnapshot(sessionID: ticket.manifest.sessionID)
        let found = try await archive.timelineWindow(containing: snapshot.document.source(for: span))
        return try XCTUnwrap(found)
    }
    func testOrdinaryChatDoesNotWaitForArchiveOrMemoryDownload() async throws {
        let (sync, _, _, _) = try fixture()
        try await sync.prepareSubmission(input: "你好，接着聊")
        XCTAssertEqual(MemoryResponse.state.requests, 0)
    }
    func testNativeMemoryCacheSurvivesRestartAndFailedDeleteIsNotQueued() async throws {
        let (sync, root, archive, connection) = try fixture()
        await sync.refresh()
        XCTAssertNil(sync.failure); XCTAssertEqual(sync.memories.first?.basis, "momo")
        let memory = try XCTUnwrap(sync.memories.first)
        await sync.forget(memory)
        XCTAssertNotNil(sync.failure); XCTAssertEqual(sync.memories.count, 1)
        XCTAssertFalse(sync.hasLegacyChanges, "This version edits MoMo memory online, without a second offline mutation engine")
        let restored = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection, key: "fixture", configuration: configuration())
        XCTAssertEqual(restored.memories.first?.id, memory.id)
        XCTAssertNotNil(restored.lastSourcesSent)
    }

    func testMemoryRefreshAndUploadReportIndependentFailures() async throws {
        let (sync, root, archive, _) = try fixture()
        _ = try await summaryWindow(archive: archive, root: root)
        MemoryResponse.state.rejectSources = true
        await sync.refresh()
        let lastRead = try XCTUnwrap(sync.lastSynced)
        let noteID = try XCTUnwrap(sync.memories.first?.id)
        XCTAssertNil(sync.failure)
        XCTAssertNotNil(sync.sourceDeliveryFailure)
        XCTAssertGreaterThan(sync.pendingSources, 0)

        MemoryResponse.state.rejectMemories = true
        await sync.refresh()
        XCTAssertNil(sync.failure, "The first temporary error keeps the cached notebook quiet")
        XCTAssertNotNil(sync.sourceDeliveryFailure)
        await sync.refresh()
        XCTAssertNotNil(sync.failure)
        XCTAssertNotNil(sync.sourceDeliveryFailure)
        XCTAssertEqual(sync.memories.first?.id, noteID)
        XCTAssertEqual(sync.lastSynced, lastRead)

        MemoryResponse.state.rejectSources = false
        try await sync.synchronize(includeMemories: false)
        XCTAssertNil(sync.sourceDeliveryFailure)
        XCTAssertEqual(sync.pendingSources, 0)
        XCTAssertNotNil(sync.failure, "A recording receipt cannot confirm a memory refresh")
        MemoryResponse.state.rejectMemories = false
        await sync.refresh()
        XCTAssertNil(sync.failure)
    }
    func testPendingUntranscribedRecordingDoesNotBlockOlderTranscriptDelivery() async throws {
        let (sync, root, archive, _) = try fixture()
        let fingerprint = ContentHash.sha256(Data("pending-sync-test".utf8))
        sync.configurationFingerprint = fingerprint
        let audio = Self.makeWAVFixture()
        func deliver(sessionID: UUID, anchor: Date) async throws {
            let envelope = try ManifestEnvelope(manifest: ChunkManifest(
                sessionID: sessionID, epochID: UUID(), chunkID: UUID(), sourceDeviceID: UUID(), sourceBuild: "tests",
                sequence: 0, frames: FrameRange(start: 0, count: 1600), timebaseHz: 16000, wallClockAnchor: anchor,
                timezoneOffset: 28800, codec: .pcmInt16, sampleRate: 16000, channels: 1, decodedFrameCount: 1600,
                byteCount: Int64(audio.count), audioSHA256: ContentHash.sha256(audio), sealedAt: anchor, sourceKind: .fixture))
            let file = root.appendingPathComponent(UUID().uuidString)
            try audio.write(to: file)
            _ = try await archive.commitReceivedChunk(archive.inbox.preserve(fileURL: file, envelope: envelope))
        }
        let transcribedSession = UUID()
        try await deliver(sessionID: transcribedSession, anchor: Date(timeIntervalSince1970: 1_790_000_000))
        let claimed = try await archive.claimAnalysisJob(configurationHash: fingerprint)
        let ticket = try XCTUnwrap(claimed)
        _ = try await archive.commitTranscript(ticket: ticket, spans: [
            TranscriptSpan(chunkID: ticket.chunkID, frames: ticket.manifest.frames, text: "已经转写完成的录音")
        ])
        // Newer recording whose only recognition result was punctuation (version == 1, spans == []).
        let punctuationSession = UUID()
        try await deliver(sessionID: punctuationSession, anchor: Date(timeIntervalSince1970: 1_790_000_050))
        let claimedPunctuation = try await archive.claimAnalysisJob(configurationHash: fingerprint)
        let punctuationTicket = try XCTUnwrap(claimedPunctuation)
        _ = try await archive.commitTranscript(ticket: punctuationTicket, spans: [
            TranscriptSpan(chunkID: punctuationTicket.chunkID, frames: punctuationTicket.manifest.frames, text: "，。")
        ])
        // Newest recording without any transcript version yet (appears first on recordingsPage).
        // In Mac-as-Backend mode, PhoneContextSync must skip empty untranscribed stubs (version == 0)
        // so iPhone never races Mac's own audio pipeline, while still delivering older transcripts.
        let pendingSession = UUID()
        try await deliver(sessionID: pendingSession, anchor: Date(timeIntervalSince1970: 1_790_000_100))
        await sync.refresh()
        XCTAssertNil(sync.failure)
        XCTAssertEqual(sync.pendingSources, 0)
        let sourcePrefix = archive.libraryInstanceID.uuidString.lowercased() + "/"
        XCTAssertEqual(MemoryResponse.state.syncedSourceIDs, [sourcePrefix + transcribedSession.uuidString.lowercased()])
    }

    func testMetadataMutationsUseSidecarWithoutRewritingContextJSON() async throws {
        let (sync, root, archive, connection) = try fixture()
        _ = try await summaryWindow(archive: archive, root: root)
        try await sync.synchronize(includeMemories: false)
        let contextFile = root.appendingPathComponent("context.json")
        let metaFile = root.appendingPathComponent("context-meta.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: contextFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: metaFile.path))
        let originalContextData = try Data(contentsOf: contextFile)
        let originalAttrs = try FileManager.default.attributesOfItem(atPath: contextFile.path)
        let originalInode = originalAttrs[.systemFileNumber] as? NSNumber

        try sync.markSourcesChanged()
        try sync.requestIllustrationRefresh()
        try sync.didRefreshIllustrations(enabled: true, sourceRevision: sync.sourceChangeRevision)
        try sync.allowSourceDeliveryRetry()

        let afterAttrs = try FileManager.default.attributesOfItem(atPath: contextFile.path)
        XCTAssertEqual(afterAttrs[.systemFileNumber] as? NSNumber, originalInode,
                       "Metadata mutations must not atomically rewrite context.json")
        XCTAssertEqual(try Data(contentsOf: contextFile), originalContextData)

        let reopened = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection,
                                            key: "fixture", configuration: configuration())
        XCTAssertEqual(reopened.sourceChangeRevision, sync.sourceChangeRevision)
        XCTAssertTrue(reopened.needsIllustrationRefresh)
        XCTAssertTrue(reopened.needsDelivery)
    }

    func testRecordingSummariesSkipsCompactionWhenLargeCacheHasNoLegacyWindows() async throws {
        let (_, root, archive, connection) = try fixture()
        let summariesFile = root.appendingPathComponent("recording-summaries.json")
        let dayStart = Date(timeIntervalSince1970: 1_790_000_000)
        var items: [String: Any] = [:]
        let longText = String(repeating: "这是一段已经整理好的历史录音总结内容。", count: 40)
        for index in 0..<260 {
            let start = dayStart.addingTimeInterval(Double(index * 600))
            let rev = "rev-\(index)"
            let windowID = TimelineWindowID(start: start, timezoneOffset: 28800)
            let encodedWindowID = try JSONSerialization.jsonObject(with: JSONEncoder().encode(windowID))
            items[rev] = [
                "windowID": encodedWindowID,
                "receipt": ["id": "sum-\(index)", "revision": rev, "state": "done", "text": longText]
            ]
        }
        let encodedConnection = try JSONSerialization.jsonObject(with: JSONEncoder().encode(connection))
        let payload: [String: Any] = [
            "libraryID": archive.libraryInstanceID.uuidString,
            "connection": encodedConnection,
            "items": items
        ]
        let rawData = try JSONSerialization.data(withJSONObject: payload)
        XCTAssertGreaterThan(rawData.count, 256 * 1024, "Fixture must exceed 256 KB threshold")
        try rawData.write(to: summariesFile, options: .atomic)
        let beforeAttrs = try FileManager.default.attributesOfItem(atPath: summariesFile.path)
        let beforeInode = beforeAttrs[.systemFileNumber] as? NSNumber

        let client = try AgentClient(baseURL: try XCTUnwrap(connection.dataURL), credential: "fixture",
                                     assistantID: connection.assistantID, configuration: configuration())
        let summaries = try PhoneRecordingSummaries(directory: root, archive: archive, connection: connection, client: client)
        try await Task.sleep(for: .milliseconds(120))

        let afterAttrs = try FileManager.default.attributesOfItem(atPath: summariesFile.path)
        XCTAssertEqual(afterAttrs[.systemFileNumber] as? NSNumber, beforeInode,
                       "Already-compacted >256 KB recording-summaries.json must not be rewritten on cold start")
        XCTAssertEqual(summaries.cachedSummaries(for: ["rev-0"])["rev-0"], longText)
    }

    func testPrepareSubmissionShortCircuitsPlainTextWithoutNetworkOrErrors() async throws {
        let (sync, _, _, _) = try fixture()
        MemoryResponse.state.rejectSources = true
        MemoryResponse.state.rejectStatus = true
        let requestsBefore = MemoryResponse.state.requests
        try await sync.prepareSubmission(input: "帮我查一下今天的日程安排", attachments: [])
        XCTAssertEqual(MemoryResponse.state.requests, requestsBefore,
                       "Plain text submission without recording attachments or source links must make zero network calls")
    }

    func testDeferredHeavyDiskLoadSkipsMainThreadDecodeAndHydratesOnDemand() async throws {
        let (sync, root, archive, connection) = try fixture()
        let window = try await summaryWindow(archive: archive, root: root)
        try await sync.synchronize(includeMemories: true)
        let summaries = try XCTUnwrap(sync.recordingSummaries)
        _ = try await summaries.summaries(for: [window])
        let doneReceived = expectation(description: "Recording summary saved to disk")
        summaries.onChanged = { doneReceived.fulfill() }
        summaries.foreground()
        await fulfillment(of: [doneReceived], timeout: 8)
        summaries.background()
        sync.background()

        let deferred = try PhoneContextSync(
            directory: root,
            archive: archive,
            deviceID: UUID(),
            connection: connection,
            key: "fixture",
            configuration: configuration(),
            deferHeavyDiskLoad: true
        )
        defer { deferred.background() }
        XCTAssertNotNil(deferred.lastSourcesSent, "context-meta.json sidecar must populate metadata immediately")
        XCTAssertEqual(deferred.pendingSources, 0, "Deferred init must not synchronously decode context.json sources on MainActor")

        // Plain-text prepareSubmission must skip hydrating context.json entirely.
        try await deferred.prepareSubmission(input: "今天晚上吃什么", attachments: [])
        XCTAssertTrue(deferred.sources.isEmpty, "Plain-text chat send must never trigger heavy context.json hydration")

        // Background hydration restores memories and recording summaries off MainActor.
        await deferred.ensureMemoriesHydrated()
        XCTAssertEqual(deferred.memories.count, 1)
        try await deferred.recordingSummaries?.ensureHydrated()
        XCTAssertEqual(
            deferred.recordingSummaries?.cachedSummaries(for: [window.summaryRevision])[window.summaryRevision],
            "团队决定周五交付。"
        )

        // Source hydration loads historical sources on demand without losing metadata.
        try await deferred.ensureSourcesHydrated()
        XCTAssertFalse(deferred.sources.isEmpty)
        XCTAssertFalse(deferred.needsDelivery)
    }

    func testPrepareSubmissionAllowsInlineSourceLinksWithoutQueryParamsOrAfterTranscriptChange() async throws {
        let (sync, root, archive, _) = try fixture()
        let window = try await summaryWindow(archive: archive, root: root)
        let localSource = try XCTUnwrap(window.paragraphs.first?.source)
        let macOnlySession = UUID()
        let missingSpan = UUID()

        // 1. Exact Today Todo scenario: inline markdown citation without ?version=...&generation=...
        let todoPrompt = "帮我推进这项待办：「向晨曦确认招募并发问题」（[原音](momoagent://source/\(macOnlySession.uuidString.lowercased())/\(missingSpan.uuidString.lowercased()))）这个是问 qiangqi 你写错了"
        try await sync.prepareSubmission(input: todoPrompt, attachments: [])

        // 2. Inline citation with stale generation / replaced span on a local unsynced recording:
        //    must best-effort sync the latest local transcript and NEVER throw SyncError.sourceChanged.
        let staleLocalCitation = "参考 [原音](momoagent://source/\(localSource.sessionID.uuidString.lowercased())/\(missingSpan.uuidString.lowercased())?version=1&generation=99)"
        try await sync.prepareSubmission(input: staleLocalCitation, attachments: [])
        XCTAssertEqual(MemoryResponse.state.sourceAttempts, 1, "Unsynced phone-owned session referenced inline should be synced best-effort")

        // 3. Repeating submission with the same already-synced local session must not re-upload /v1/sources.
        try await sync.prepareSubmission(input: staleLocalCitation, attachments: [])
        XCTAssertEqual(MemoryResponse.state.sourceAttempts, 1, "Already-acknowledged session referenced inline must not redundantly re-POST")
    }

    func testMemoryGraphHydratesFromDiskOnLaunchAndSyncsViaStatusWatermark() async throws {
        let (sync, root, archive, connection) = try fixture()
        MemoryResponse.state.graphWatermark = "v2:2026-12-22:wm1"

        // 1. Initial fetch populates memoryGraph and persists memory-graph-cache.json on disk.
        await sync.refreshMemoryGraph(force: false)
        XCTAssertEqual(sync.memoryGraph?.watermark, "v2:2026-12-22:wm1")
        XCTAssertEqual(MemoryResponse.state.graphRequests, 1)

        // Wait briefly for detached cache writer to flush to disk.
        let cacheURL = root.appendingPathComponent("memory-graph-cache.json")
        for _ in 0..<40 where !FileManager.default.fileExists(atPath: cacheURL.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
        sync.background()

        // 2. Cold relaunch with deferHeavyDiskLoad: true hydrates cached graph from disk with zero network traffic.
        let beforeRelaunchRequests = MemoryResponse.state.graphRequests
        let relaunched = try PhoneContextSync(
            directory: root,
            archive: archive,
            deviceID: UUID(),
            connection: connection,
            key: "fixture",
            configuration: configuration(),
            deferHeavyDiskLoad: true
        )
        defer { relaunched.background() }
        await relaunched.ensureMemoryGraphHydrated()
        XCTAssertEqual(relaunched.memoryGraph?.watermark, "v2:2026-12-22:wm1")
        XCTAssertEqual(MemoryResponse.state.graphRequests, beforeRelaunchRequests,
                       "Startup disk hydration must not hit the network")

        // 3. Matching memory_graph_watermark in /v1/status must fire zero /v1/memories/graph calls.
        await relaunched.refreshMemories()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(MemoryResponse.state.graphRequests, beforeRelaunchRequests,
                       "Matching /v1/status memory_graph_watermark must skip /v1/memories/graph")

        // 4. Advancing memory_graph_watermark in /v1/status triggers silent background graph sync.
        MemoryResponse.state.graphWatermark = "v2:2026-12-22:wm2"
        await relaunched.refreshMemories()
        for _ in 0..<40 where relaunched.memoryGraph?.watermark != "v2:2026-12-22:wm2" {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(relaunched.memoryGraph?.watermark, "v2:2026-12-22:wm2")
        XCTAssertEqual(MemoryResponse.state.graphRequests, beforeRelaunchRequests + 1)
    }

    func testCanonicalContentFingerprintLookupAndPendingStateHonesty() async throws {
        let speakerPrefixed = "[说话人 2] 讨论了发布计划。\n\n[说话人 1] 。\n\n[我] 决定周五交付。"
        let bare = "讨论了发布计划。\n\n决定周五交付。"
        XCTAssertEqual(
            TranscriptText.canonicalContentFingerprint(for: speakerPrefixed),
            TranscriptText.canonicalContentFingerprint(for: bare),
            "Speaker brackets and punctuation-only paragraphs must normalize to the exact bare content digest"
        )
        XCTAssertEqual(
            TranscriptText.canonicalContentFingerprint(for: bare),
            ContentHash.sha256(Data(bare.utf8))
        )
        let datePrefixed = "[2026-12-22] 保留日期前缀。"
        XCTAssertEqual(
            TranscriptText.canonicalContentFingerprint(for: datePrefixed),
            ContentHash.sha256(Data(datePrefixed.utf8)),
            "Non-speaker date brackets must not be stripped"
        )

        let (sync, root, archive, _) = try fixture()
        let window = try await summaryWindow(archive: archive, root: root)
        let summaries = try XCTUnwrap(sync.recordingSummaries)
        let canonicalFP = TranscriptText.canonicalContentFingerprint(for: window.text)

        // 1. Lookup hydrates Mac-completed summary using canonical content fingerprint.
        MemoryResponse.state.completedLookupByFingerprint[canonicalFP] = "Mac 后台已完成的总结"
        try await summaries.loadCompletedSummaries(for: [window])
        XCTAssertEqual(
            summaries.cachedSummaries(for: [window.summaryRevision])[window.summaryRevision],
            "Mac 后台已完成的总结"
        )
        XCTAssertFalse(summaries.isPending(for: window.summaryRevision))

        // 2. When not yet completed, queueing marks the revision honestly pending until done.
        MemoryResponse.state.completedLookupByFingerprint.removeAll()
        let (sync2, root2, archive2, _) = try fixture()
        let window2 = try await summaryWindow(archive: archive2, root: root2)
        let summaries2 = try XCTUnwrap(sync2.recordingSummaries)
        _ = try await summaries2.summaries(for: [window2])
        XCTAssertTrue(summaries2.isPending(for: window2.summaryRevision))
        let doneReceived = expectation(description: "Pending summary transitions to done")
        summaries2.onChanged = { doneReceived.fulfill() }
        summaries2.foreground()
        await fulfillment(of: [doneReceived], timeout: 8)
        summaries2.background()
        XCTAssertFalse(summaries2.isPending(for: window2.summaryRevision))
        XCTAssertEqual(
            summaries2.cachedSummaries(for: [window2.summaryRevision])[window2.summaryRevision],
            "团队决定周五交付。"
        )
    }

    func testRecordingSummariesProactiveFeedSyncPopulatesFingerprintCacheOfflineAcrossRestarts() async throws {
        let (sync, root, archive, connection) = try fixture()
        let window = try await summaryWindow(archive: archive, root: root)
        let summaries = try XCTUnwrap(sync.recordingSummaries)
        let canonicalFP = TranscriptText.canonicalContentFingerprint(for: window.text)

        // 0. Empty store watermark ("0:0.0", cursor == nil) must still short-circuit subsequent polls.
        MemoryResponse.state.completedFeedItems = []
        MemoryResponse.state.summariesWatermark = "0:0.0"
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "0:0.0")
        XCTAssertEqual(summaries.lastSyncedWatermark, "0:0.0")
        XCTAssertFalse(summaries.hasCompletedCursor)
        let requestsAfterEmptySync = MemoryResponse.state.requests
        XCTAssertEqual(requestsAfterEmptySync, 1)
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "0:0.0")
        XCTAssertEqual(MemoryResponse.state.requests, requestsAfterEmptySync, "Unchanged empty watermark must not re-poll")

        MemoryResponse.state.completedFeedItems = [
            .init(id: "feed-sum-1", fingerprint: canonicalFP, text: "## 周五发布计划\n\n团队决定下周五交付第一版。", finished: 1_795_000_000.5)
        ]
        MemoryResponse.state.summariesWatermark = "1:1795000000.5"

        // 1. Proactive incremental feed sync populates fingerprint index off the lookup path.
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "1:1795000000.5")
        XCTAssertEqual(
            summaries.cachedSummaries(forFingerprints: [canonicalFP])[canonicalFP],
            "## 周五发布计划\n\n团队决定下周五交付第一版。"
        )
        XCTAssertEqual(summaries.lastSyncedWatermark, "1:1795000000.5")
        XCTAssertTrue(summaries.hasCompletedCursor)
        let requestsAfterSync = MemoryResponse.state.requests
        XCTAssertEqual(requestsAfterSync, requestsAfterEmptySync + 1)

        // 2. Unchanged watermark short-circuits with zero network calls.
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "1:1795000000.5")
        XCTAssertEqual(MemoryResponse.state.requests, requestsAfterSync)

        // 3. Opening detail (`summaries(for:)`) resolves from local fingerprint cache with zero POSTs and stays non-pending.
        let resolved = try await summaries.summaries(for: [window])
        XCTAssertEqual(resolved[window.summaryRevision], "## 周五发布计划\n\n团队决定下周五交付第一版。")
        XCTAssertFalse(summaries.isPending(for: window.summaryRevision))
        XCTAssertEqual(MemoryResponse.state.requests, requestsAfterSync, "Fingerprint cache hit must not POST /v1/summaries")

        // 4. Cold restart with network completely offline still serves both fingerprint and revision caches from disk.
        sync.background()
        MemoryResponse.state.completedFeedStatus = 503
        let reopened = try PhoneContextSync(
            directory: root,
            archive: archive,
            deviceID: UUID(),
            connection: connection,
            key: "fixture",
            configuration: configuration(),
            deferHeavyDiskLoad: true
        )
        defer { reopened.background() }
        let restoredSummaries = try XCTUnwrap(reopened.recordingSummaries)
        try await restoredSummaries.ensureHydrated()
        XCTAssertEqual(
            restoredSummaries.cachedSummaries(forFingerprints: [canonicalFP])[canonicalFP],
            "## 周五发布计划\n\n团队决定下周五交付第一版。"
        )
        XCTAssertEqual(
            restoredSummaries.cachedSummaries(for: [window.summaryRevision])[window.summaryRevision],
            "## 周五发布计划\n\n团队决定下周五交付第一版。"
        )

        // 5. Older Mac returning 404 pauses feed until reconnect resets availability.
        MemoryResponse.state.completedFeedStatus = 404
        let before404 = MemoryResponse.state.requests
        await restoredSummaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "2:1795000100.0")
        XCTAssertEqual(MemoryResponse.state.requests, before404 + 1)
        await restoredSummaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "2:1795000100.0")
        XCTAssertEqual(MemoryResponse.state.requests, before404 + 1, "404 must suppress repeated feed probes until reconnect")
        restoredSummaries.resetCompletedFeedAvailability()
        MemoryResponse.state.completedFeedStatus = nil
        await restoredSummaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "2:1795000100.0")
        XCTAssertEqual(MemoryResponse.state.requests, before404 + 2)
    }

    func testEventIDSummaryBindingSurvivesFingerprintMismatchGrowsRejectsSplitAndRecoversLegacy() async throws {
        let (sync, root, archive, connection) = try fixture()
        let summaries = try XCTUnwrap(sync.recordingSummaries)
        let sessionID = UUID()
        let firstSpanID = UUID()
        let start = Date(timeIntervalSince1970: 1_798_256_400) // 11:40 +08:00
        let end1151 = start.addingTimeInterval(11 * 60)
        let end1304 = start.addingTimeInterval(84 * 60)
        let end1709 = start.addingTimeInterval(329 * 60)

        func makeEventWindow(end: Date, text: String, macEventKey: TimelineEventKey?) -> TimelineWindow {
            let src = TimelineAudioSource(
                sessionID: sessionID,
                generation: 1,
                epochID: UUID(),
                frames: try! FrameRange(start: 0, count: Int64(max(1, end.timeIntervalSince(start)) * 16_000)),
                timebaseHz: 16_000,
                wallClockAnchor: start
            )
            let para = TimelineParagraph(
                source: SourceReference(sessionID: sessionID, spanID: firstSpanID, transcriptVersion: 1, generation: 1),
                text: text,
                recordedAt: start,
                audioAvailable: true,
                audioSource: src
            )
            return TimelineWindow(
                id: TimelineWindowID(start: start, timezoneOffset: 28_800),
                end: end,
                sources: [src],
                paragraphs: [para],
                state: .complete,
                isFinal: true,
                isMarked: false,
                unavailableAudio: false,
                revision: UUID().uuidString,
                configurationFingerprint: nil,
                speechIntervals: [DateInterval(start: start, end: end)],
                macEventKey: macEventKey
            )
        }

        // 1. Feed delivers v1 (11:51) then v2 (17:09) under stable (session_id, first_span_id),
        //    with fingerprints that intentionally DO NOT match iPhone's local text (simulating same-ms sort mismatch).
        let eventKey = TimelineEventKey(sessionID: sessionID, firstSpanID: firstSpanID)
        MemoryResponse.state.completedFeedItems = [
            .init(
                id: "sum-1151",
                fingerprint: String(repeating: "a", count: 64),
                text: "## 婚庆初版摘要\n\n上午十一点五十一的旧版总结。",
                finished: 1_798_257_420,
                sessionID: sessionID.uuidString.lowercased(),
                firstSpanID: firstSpanID.uuidString.lowercased(),
                windowID: "\(Int64(start.timeIntervalSince1970))-28800",
                windowEndAt: end1151.timeIntervalSince1970
            ),
        ]
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "1:1798257420.0")

        // Growing live window (now at 13:04 > 11:51): `displaySummary` shows v1, `summary` returns nil so detail can refresh.
        let growingWindow = makeEventWindow(end: end1304, text: "这是一段因同毫秒排序导致指纹和 Mac 不一致的长录音正文内容。", macEventKey: eventKey)
        let model = TimelineModel(
            archive: archive,
            configurationFingerprint: nil,
            cachedSummaryForWindow: { win, rev, fp in
                summaries.cachedSummary(for: win, revision: rev, fingerprint: fp)
            }
        )
        XCTAssertEqual(model.displaySummary(for: growingWindow), "## 婚庆初版摘要\n\n上午十一点五十一的旧版总结。")
        XCTAssertNil(model.summary(for: growingWindow))

        // Audio-less Mac-synced later paragraphs (`audioSource == nil`) must still detect growth (`isCurrent == false`).
        let mixedAudioWindow = TimelineWindow(
            id: TimelineWindowID(start: start, timezoneOffset: 28_800),
            end: end1304,
            sources: growingWindow.sources,
            paragraphs: [
                TimelineParagraph(
                    source: SourceReference(sessionID: sessionID, spanID: firstSpanID, transcriptVersion: 1, generation: 1),
                    text: "上午十一点四十开场第一段有本地音频。",
                    recordedAt: start,
                    audioAvailable: true,
                    audioSource: TimelineAudioSource(
                        sessionID: sessionID, generation: 1, epochID: UUID(),
                        frames: try FrameRange(start: 0, count: 60 * 16_000),
                        timebaseHz: 16_000, wallClockAnchor: start
                    )
                ),
                TimelineParagraph(
                    source: SourceReference(sessionID: sessionID, spanID: UUID(), transcriptVersion: 1, generation: 1),
                    text: "下午一点零四分远端同步的后续段落无本地音频。",
                    recordedAt: end1304,
                    audioAvailable: false,
                    audioSource: nil
                ),
            ],
            state: .complete,
            isFinal: true,
            isMarked: false,
            unavailableAudio: false,
            revision: UUID().uuidString,
            configurationFingerprint: nil,
            speechIntervals: [DateInterval(start: start, end: end1304)],
            macEventKey: eventKey
        )
        let mixedHit = summaries.cachedSummary(
            for: mixedAudioWindow,
            revision: mixedAudioWindow.summaryRevision,
            fingerprint: TranscriptText.canonicalContentFingerprint(for: mixedAudioWindow.text)
        )
        XCTAssertEqual(mixedHit?.isCurrent, false, "Later audio-less paragraphs must not be ignored by readableEndTimestamp")

        // Exact `byFingerprint` match must beat an older growing `byEvent` entry.
        let exactGrowingFP = TranscriptText.canonicalContentFingerprint(for: growingWindow.text)
        MemoryResponse.state.completedFeedItems.append(.init(
            id: "sum-exact-fp",
            fingerprint: exactGrowingFP,
            text: "## 精确指纹命中优先\n\n精确文本总结应优先于旧版事件摘要。",
            finished: 1_798_260_000
        ))
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "1b:1798260000.0")
        model.refreshCachedSummaries()
        XCTAssertEqual(model.summary(for: growingWindow), "## 精确指纹命中优先\n\n精确文本总结应优先于旧版事件摘要。")

        // 2. Newer 17:27 summary arrives covering 17:09 -> seamlessly upgrades to full summary (and icon) even with mismatched fingerprint!
        MemoryResponse.state.completedFeedItems.append(.init(
            id: "sum-1727",
            fingerprint: String(repeating: "b", count: 64),
            text: "## 小型草坪婚礼咨询与英雄联盟五排\n\n上午谈婚庆下午开黑五排。",
            icon: "gamecontroller",
            finished: 1_798_277_248,
            sessionID: sessionID.uuidString.lowercased(),
            firstSpanID: firstSpanID.uuidString.lowercased(),
            windowID: "\(Int64(start.timeIntervalSince1970))-28800",
            windowEndAt: end1709.timeIntervalSince1970
        ))
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "2:1798277248.0")
        model.refreshCachedSummaries()

        let fullWindow = makeEventWindow(end: end1709, text: "这是一段因同毫秒排序导致指纹和 Mac 不一致的完整五小时正文内容。", macEventKey: eventKey)
        XCTAssertEqual(model.summary(for: fullWindow), "## 小型草坪婚礼咨询与英雄联盟五排\n\n上午谈婚庆下午开黑五排。")
        XCTAssertEqual(model.displaySummary(for: fullWindow), "## 小型草坪婚礼咨询与英雄联盟五排\n\n上午谈婚庆下午开黑五排。")
        XCTAssertEqual(model.displaySummaryIcon(for: fullWindow), "gamecontroller")

        // 2b. Re-receiving the same finished timestamp without an icon must NOT clobber the cached icon.
        MemoryResponse.state.completedFeedItems.append(.init(
            id: "sum-1727",
            fingerprint: String(repeating: "b", count: 64),
            text: "## 小型草坪婚礼咨询与英雄联盟五排\n\n上午谈婚庆下午开黑五排。",
            icon: nil,
            finished: 1_798_277_248,
            sessionID: sessionID.uuidString.lowercased(),
            firstSpanID: firstSpanID.uuidString.lowercased(),
            windowID: "\(Int64(start.timeIntervalSince1970))-28800",
            windowEndAt: end1709.timeIntervalSince1970
        ))
        await summaries.syncCompletedSummaries(minimumInterval: 0)
        model.refreshCachedSummaries()
        XCTAssertEqual(model.displaySummaryIcon(for: fullWindow), "gamecontroller")

        // 3. Layer 2 splits window back down to 13:04 (with different post-split text) -> anti-shrink guard rejects stale 17:27 summary!
        let shrunkWindow = makeEventWindow(end: end1304, text: "拆分后的前半场婚庆独立文本内容，长度足够触发摘要。", macEventKey: eventKey)
        XCTAssertNil(model.summary(for: shrunkWindow), "Shrunk post-split window must never inherit a pre-split summary")
        XCTAssertNil(model.displaySummary(for: shrunkWindow), "Shrunk post-split window displaySummary must also stay nil")

        // 4. Legacy pre-upgrade summary (no `first_span_id`, only `session_id + window_id + window_end_at`) recovers immediately!
        let legacySessionID = UUID()
        let legacyStart = Date(timeIntervalSince1970: 1_798_248_180) // 09:23 +08:00
        let legacyEnd = legacyStart.addingTimeInterval(92 * 60)
        MemoryResponse.state.completedFeedItems.append(.init(
            id: "sum-guitar-legacy",
            fingerprint: String(repeating: "c", count: 64),
            text: "## 吉他课手型纠偏与滑音节拍训练\n\n老师纠正左手按弦与滑音节奏。",
            finished: 1_798_257_060,
            sessionID: legacySessionID.uuidString.lowercased(),
            firstSpanID: nil,
            windowID: "\(Int64(legacyStart.timeIntervalSince1970))-28800",
            windowEndAt: legacyEnd.timeIntervalSince1970
        ))
        await summaries.syncCompletedSummaries(minimumInterval: 0, remoteWatermark: "3:1798257060.0")

        let guitarSrc = TimelineAudioSource(
            sessionID: legacySessionID,
            generation: 1,
            epochID: UUID(),
            frames: try FrameRange(start: 0, count: 92 * 60 * 16_000),
            timebaseHz: 16_000,
            wallClockAnchor: legacyStart
        )
        let guitarWin = TimelineWindow(
            id: TimelineWindowID(start: legacyStart, timezoneOffset: 28_800),
            end: legacyEnd,
            sources: [guitarSrc],
            paragraphs: [
                TimelineParagraph(
                    source: SourceReference(sessionID: legacySessionID, spanID: UUID(), transcriptVersion: 1, generation: 1),
                    text: "吉他课录音正文，同毫秒三段重叠导致指纹不一致。",
                    recordedAt: legacyStart,
                    audioAvailable: true,
                    audioSource: guitarSrc
                )
            ],
            state: .complete,
            isFinal: true,
            isMarked: false,
            unavailableAudio: false,
            revision: UUID().uuidString,
            configurationFingerprint: nil,
            speechIntervals: [DateInterval(start: legacyStart, duration: 28 * 60)],
            macEventKey: TimelineEventKey(sessionID: legacySessionID, firstSpanID: UUID())
        )
        let legacyHit = summaries.cachedSummary(
            for: guitarWin,
            revision: guitarWin.summaryRevision,
            fingerprint: TranscriptText.canonicalContentFingerprint(for: guitarWin.text)
        )
        XCTAssertEqual(legacyHit?.text, "## 吉他课手型纠偏与滑音节拍训练\n\n老师纠正左手按弦与滑音节奏。")
        XCTAssertNil(legacyHit?.icon)
        XCTAssertEqual(legacyHit?.isCurrent, true)

        // 5. Legacy v1 disk cache without `completedFeedVersion` resets cursor & watermark once on upgrade.
        sync.background()
        let fileURL = root.appendingPathComponent("recording-summaries.json")
        var rawObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        rawObj.removeValue(forKey: "completedFeedVersion")
        rawObj["completedCursor"] = "1798257060.0:3"
        rawObj["completedWatermark"] = "3:1798257060.0"
        rawObj["byEvent"] = [:]
        rawObj["byWindow"] = [:]
        try JSONSerialization.data(withJSONObject: rawObj).write(to: fileURL)

        let upgraded = try PhoneContextSync(
            directory: root,
            archive: archive,
            deviceID: UUID(),
            connection: connection,
            key: "fixture",
            configuration: configuration()
        )
        defer { upgraded.background() }
        let upgradedSummaries = try XCTUnwrap(upgraded.recordingSummaries)
        XCTAssertFalse(upgradedSummaries.hasCompletedCursor, "Upgrading from v1 feed cache must reset cursor once to backfill event metadata")
        XCTAssertNil(upgradedSummaries.lastSyncedWatermark)
    }
    private func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MemoryResponse.self]; return config
    }
    private func fixture() throws -> (PhoneContextSync, URL, ArchiveStore, AgentConnection) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoNativeMemory-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let url = URL(string: "http://127.0.0.1:8765")!
        let connection = AgentConnection(workspaceID: UUID(), assistantID: UUID(), instanceID: UUID(), baseURL: url, dataURL: url)
        MemoryResponse.state.reset(connection.workspaceID)
        let sync = try PhoneContextSync(directory: root, archive: archive, deviceID: UUID(), connection: connection, key: "fixture", configuration: configuration())
        addTeardownBlock { [weak sync] in await sync?.background() }
        return (sync, root, archive, connection)
    }
    private static func makeWAVFixture() -> Data {
        var data = Data("RIFF".utf8)
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        u32(3236); data.append(Data("WAVEfmt ".utf8)); u32(16); u16(1); u16(1)
        u32(16000); u32(32000); u16(2); u16(16)
        data.append(Data("data".utf8)); u32(3200); data.append(Data(repeating: 0, count: 3200))
        return data
    }
}
private final class MemoryResponse: URLProtocol, @unchecked Sendable {
    static let state = MemoryResponses()
    private let cancellationLock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (code, body) = Self.state.receive(request)
        let respond: @Sendable () -> Void = { [self] in
            guard !cancellationLock.withLock({ stopped }) else { return }
            let headers = code == 429 ? ["Content-Type":"application/json", "Retry-After":"60"] : ["Content-Type":"application/json"]
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8)); client?.urlProtocolDidFinishLoading(self)
        }
        if !Self.state.holdResponse(request, respond: respond) { respond() }
    }
    override func stopLoading() { cancellationLock.withLock { stopped = true } }
}
private final class MemoryResponses: @unchecked Sendable {
    struct StubFeedItem: Sendable {
        let id: String
        let fingerprint: String
        let text: String
        var icon: String? = nil
        let finished: Double
        var sessionID: String? = nil
        var firstSpanID: String? = nil
        var windowID: String? = nil
        var windowEndAt: Double? = nil
    }
    private let lock = NSLock()
    private var workspace = UUID(), count = 0, synced: [String] = []
    private var summaryRevision: String?
    private var completedLookup: [String: String] = [:]
    private var completedFeed: [StubFeedItem] = []
    private var completedFeedStatusCode: Int?
    private var summariesWM: String?
    private var payloads: [SourceEnvelope] = []
    private var rejected = false
    private var memoriesRejected = false
    private var statusRejected = false
    private var forgetAllowed = false
    private var forgotten = false
    private var sourceCount = 0
    private var graphCount = 0
    private var graphWM: String?
    private var sourceStatus: Int?
    private var legacyNotebook = false
    private var waitingForStatus: XCTestExpectation?
    private var heldStatus: (@Sendable () -> Void)?
    private var waitingForSource: XCTestExpectation?
    private var heldResponse: (@Sendable () -> Void)?
    private var waitingForMemory: XCTestExpectation?
    private var heldMemory: (@Sendable () -> Void)?
    func holdNextMemory(_ waiting: XCTestExpectation) { lock.withLock { waitingForMemory = waiting } }
    func holdNextStatus(_ waiting: XCTestExpectation) { lock.withLock { waitingForStatus = waiting } }
    func holdNextSource(_ waiting: XCTestExpectation) { lock.withLock { waitingForSource = waiting } }
    func holdResponse(_ request: URLRequest, respond: @escaping @Sendable () -> Void) -> Bool {
        if request.url?.path == "/v1/status" {
            return lock.withLock {
                guard let waitingForStatus else { return false }
                self.waitingForStatus = nil; heldStatus = respond; waitingForStatus.fulfill(); return true
            }
        }
        if request.url?.path == "/v1/memories" {
            return lock.withLock {
                guard let waitingForMemory else { return false }
                self.waitingForMemory = nil; heldMemory = respond; waitingForMemory.fulfill(); return true
            }
        }
        guard request.url?.path == "/v1/sources", request.httpMethod == "POST" else { return false }
        return lock.withLock {
            guard let waitingForSource else { return false }
            self.waitingForSource = nil; heldResponse = respond
            waitingForSource.fulfill()
            return true
        }
    }
    func releaseSource() {
        let response = lock.withLock { let response = heldResponse; heldResponse = nil; return response }
        response?()
    }
    func releaseMemory() {
        let response = lock.withLock { let response = heldMemory; heldMemory = nil; return response }
        response?()
    }
    var sourceAttempts: Int { lock.withLock { sourceCount } }
    var graphRequests: Int { lock.withLock { graphCount } }
    var graphWatermark: String? {
        get { lock.withLock { graphWM } }
        set { lock.withLock { graphWM = newValue } }
    }
    var legacyMemory: Bool {
        get { lock.withLock { legacyNotebook } }
        set { lock.withLock { legacyNotebook = newValue } }
    }
    var sourceFailureStatus: Int? {
        get { lock.withLock { sourceStatus } }
        set { lock.withLock { sourceStatus = newValue } }
    }
    func releaseStatus() {
        let response = lock.withLock { let response = heldStatus; heldStatus = nil; return response }
        response?()
    }
    var rejectStatus: Bool {
        get { lock.withLock { statusRejected } }
        set { lock.withLock { statusRejected = newValue } }
    }
    var allowForget: Bool {
        get { lock.withLock { forgetAllowed } }
        set { lock.withLock { forgetAllowed = newValue } }
    }
    var rejectSources: Bool {
        get { lock.withLock { rejected } }
        set { lock.withLock { rejected = newValue } }
    }
    var rejectMemories: Bool {
        get { lock.withLock { memoriesRejected } }
        set { lock.withLock { memoriesRejected = newValue } }
    }
    var requests: Int { lock.withLock { count } }
    var syncedSourceIDs: [String] { lock.withLock { synced } }
    var sourcePayloads: [SourceEnvelope] { lock.withLock { payloads } }
    var completedLookupByFingerprint: [String: String] {
        get { lock.withLock { completedLookup } }
        set { lock.withLock { completedLookup = newValue } }
    }
    var completedFeedItems: [StubFeedItem] {
        get { lock.withLock { completedFeed } }
        set { lock.withLock { completedFeed = newValue } }
    }
    var completedFeedStatus: Int? {
        get { lock.withLock { completedFeedStatusCode } }
        set { lock.withLock { completedFeedStatusCode = newValue } }
    }
    var summariesWatermark: String? {
        get { lock.withLock { summariesWM } }
        set { lock.withLock { summariesWM = newValue } }
    }
    func reset(_ workspace: UUID) { lock.withLock {
        self.workspace = workspace; count = 0; synced = []; payloads = []; summaryRevision = nil; completedLookup = [:]
        completedFeed = []; completedFeedStatusCode = nil; summariesWM = nil
        rejected = false; memoriesRejected = false; statusRejected = false; forgetAllowed = false; forgotten = false; sourceCount = 0
        graphCount = 0; graphWM = nil
        waitingForSource = nil; heldResponse = nil; waitingForMemory = nil; heldMemory = nil
        waitingForStatus = nil; heldStatus = nil; sourceStatus = nil
        legacyNotebook = false
    } }
    func receive(_ request: URLRequest) -> (Int, String) {
        lock.withLock {
            count += 1
            if request.url?.path == "/v1/sources", request.httpMethod == "POST" {
                sourceCount += 1
                if let sourceStatus { return (sourceStatus, "{}") }
            }
            if request.url?.path == "/v1/summaries/completed", request.httpMethod == "GET" {
                if let code = completedFeedStatusCode { return (code, "{}") }
                let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let after = queryItems.first(where: { $0.name == "after" })?.value ?? ""
                let limit = Int(queryItems.first(where: { $0.name == "limit" })?.value ?? "") ?? 100
                let startIndex: Int
                if after.isEmpty {
                    startIndex = 0
                } else if let idx = Int(after.split(separator: ":").last ?? "") {
                    startIndex = min(completedFeed.count, max(0, idx))
                } else {
                    startIndex = completedFeed.count
                }
                let endIndex = min(completedFeed.count, startIndex + max(1, limit))
                let slice = startIndex < endIndex ? Array(completedFeed[startIndex..<endIndex]) : []
                let hasMore = endIndex < completedFeed.count
                let nextCursor: Any
                if slice.isEmpty {
                    nextCursor = after.isEmpty ? NSNull() : after
                } else {
                    nextCursor = "\(slice.last!.finished):\(endIndex)"
                }
                let encodedItems: [[String: Any]] = slice.map { item in
                    var dict: [String: Any] = ["id": item.id, "fingerprint": item.fingerprint, "text": item.text, "finished": item.finished]
                    if let ic = item.icon { dict["icon"] = ic }
                    if let s = item.sessionID { dict["session_id"] = s }
                    if let f = item.firstSpanID { dict["first_span_id"] = f }
                    if let w = item.windowID { dict["window_id"] = w }
                    if let e = item.windowEndAt { dict["window_end_at"] = e }
                    return dict
                }
                let payload: [String: Any] = ["items": encodedItems, "cursor": nextCursor, "has_more": hasMore]
                let encoded = (try? JSONSerialization.data(withJSONObject: payload)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                return (200, encoded)
            }
            if request.url?.path == "/v1/summaries/lookup", request.httpMethod == "POST",
               let body = request.BodyData,
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let revisions = json["revisions"] as? [String: String] {
                var matched: [String: [String: String]] = [:]
                for (_, fp) in revisions {
                    if let text = completedLookup[fp] {
                        matched[fp] = ["id": "lookup-\(fp.prefix(8))", "text": text]
                    }
                }
                let encoded = (try? JSONSerialization.data(withJSONObject: matched)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                return (200, encoded)
            }
            if request.url?.path == "/v1/summaries", request.httpMethod == "POST",
               let body = request.BodyData,
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let revision = json["revision"] as? String {
                summaryRevision = revision
                return (200, "{\"id\":\"summary-fixture\",\"revision\":\"\(revision)\",\"state\":\"pending\"}")
            }
            if request.url?.path == "/v1/summaries", request.httpMethod == "GET", let revision = summaryRevision {
                return (200, "{\"id\":\"summary-fixture\",\"revision\":\"\(revision)\",\"state\":\"done\",\"text\":\"团队决定周五交付。\"}")
            }
            if request.url?.path == "/v1/status" {
                if statusRejected { return (503, "{}") }
                var body: [String: Any] = [
                    "workspace_id": workspace.uuidString,
                    "source_sync": true,
                    "memory_writer": "SuperAgent",
                ]
                if let graphWM { body["memory_graph_watermark"] = graphWM }
                if let summariesWM { body["summaries_watermark"] = summariesWM }
                let encoded = (try? JSONSerialization.data(withJSONObject: body)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                return (200, encoded)
            }
            if request.url?.path == "/v1/memories/graph" {
                graphCount += 1
                let wm = graphWM ?? "v2:2026-12-22:default"
                let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let since = queryItems.first(where: { $0.name == "since_watermark" })?.value
                let force = queryItems.first(where: { $0.name == "refresh" })?.value == "1"
                if !force, let since, since == wm {
                    return (200, "{\"version\":2,\"unchanged\":true,\"watermark\":\"\(wm)\",\"workspace_id\":\"\(workspace)\"}")
                }
                let body = """
                {
                  "version": 2,
                  "unchanged": false,
                  "generated_at": "2026-12-22",
                  "watermark": "\(wm)",
                  "workspace_id": "\(workspace)",
                  "hubs": {
                    "threads": { "7d": ["projects/alpha.md"], "30d": ["projects/alpha.md"], "all": ["projects/alpha.md"] },
                    "people": { "7d": ["people/a.md"], "30d": ["people/a.md"], "all": ["people/a.md"] }
                  },
                  "nodes": {
                    "projects/alpha.md": { "id": "projects/alpha.md", "memory_id": "m1", "kind": "project", "label": "Alpha", "full_title": "Alpha 主线" },
                    "people/a.md": { "id": "people/a.md", "memory_id": "m2", "kind": "person", "label": "林青", "full_title": "林青" }
                  },
                  "edges": [
                    { "a": "people/a.md", "b": "projects/alpha.md", "rel": "推进", "w_7d": 5.0, "w_30d": 5.0, "w_all": 5.0 }
                  ],
                  "stats": { "entity_nodes": 2, "total_edges": 1, "active_edges_7d": 1 }
                }
                """
                return (200, body)
            }
            if request.url?.path == "/v1/sources", rejected { return (503, "{}") }
            if request.url?.path == "/v1/sources", request.httpMethod == "POST",
               let body = request.BodyData,
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let lib = json["library_id"] as? String, let sess = json["session_id"] as? String,
               let gen = json["generation"] as? Int, let ver = json["version"] as? Int,
               let sha = json["text_sha256"] as? String, let del = json["deleted"] as? Bool {
                let sourceID = "\(lib)/\(sess)"
                synced.append(sourceID)
                let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
                if let envelope = try? decoder.decode(SourceEnvelope.self, from: body) { payloads.append(envelope) }
                let rev = "\(gen):\(ver):\(sha):\(del ? 1 : 0)"
                return (200, "{\"source_id\":\"\(sourceID)\",\"source_revision\":\"\(rev)\",\"revision\":1}")
            }
            if request.url?.path == "/v1/memories" {
                if memoriesRejected { return (503, "{}") }
                let body = forgotten ? #"{"revision":2,"next_cursor":null,"items":[]}"#
                    : #"{"revision":1,"next_cursor":null,"items":[{"id":"momo-memory-fixture","text":"下周五发方案","kind":"memory","basis":"momo","status":"current","revision":1,"evidence":[]}]}"#
                var page = try! JSONSerialization.jsonObject(with: Data(body.utf8)) as! [String: Any]
                if !legacyNotebook { page["workspace_id"] = workspace.uuidString }
                return (200, String(decoding: try! JSONSerialization.data(withJSONObject: page), as: UTF8.self))
            }
            if request.url?.path == "/v1/memories/forget", forgetAllowed { forgotten = true; return (200, "{}") }
            return (503, "{}")
        }
    }
}
private extension URLRequest {
    var BodyData: Data? {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 { data.append(buffer, count: read) } else { break }
        }
        return data
    }
}
