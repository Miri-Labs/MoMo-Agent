import Foundation
import Testing
import MoMoContracts
@testable import MoMoArchive

struct MacAudioUploadStoreTests {
    /// Slice 1 (iPhone side): Out-of-order Watch chunk arrival MUST preserve immutable `manifest.sequence`
    /// rather than dynamically renumbering via ROW_NUMBER() when earlier chunks arrive later.
    @Test func outOfOrderArrivalKeepsImmutableManifestSequence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let baseTime = Date()

        // Minute 2 (sequence = 1) arrives BEFORE minute 1 (sequence = 0)
        let chunk2ID = UUID()
        let env2 = try fixture.envelope(
            chunkID: chunk2ID,
            startFrame: 16_000,
            frameCount: 16_000,
            sequence: 1,
            sealedAt: baseTime.addingTimeInterval(60)
        )
        _ = try await store.commitReceivedChunk(try fixture.deliver(env2, to: store))

        let pendingFirst = try await store.pendingMacAudioUploads(limit: 8)
        #expect(pendingFirst.count == 1)
        #expect(pendingFirst[0].chunkID == chunk2ID)
        #expect(pendingFirst[0].chunkSeq == 1, "Out-of-order chunk must keep its immutable manifest.sequence (1), not 0")

        // Minute 1 (sequence = 0) arrives later
        let chunk1ID = UUID()
        let env1 = try fixture.envelope(
            chunkID: chunk1ID,
            startFrame: 0,
            frameCount: 16_000,
            sequence: 0,
            sealedAt: baseTime
        )
        _ = try await store.commitReceivedChunk(try fixture.deliver(env1, to: store))

        let pendingBoth = try await store.pendingMacAudioUploads(limit: 8)
        let seqByID = Dictionary(uniqueKeysWithValues: pendingBoth.map { ($0.chunkID, $0.chunkSeq) })
        #expect(seqByID[chunk1ID] == 0)
        #expect(seqByID[chunk2ID] == 1)
    }

    /// Slice 4: Caching a partial Mac transcript covering only chunk 1 of a 3-chunk recording
    /// MUST NOT prematurely mark uploaded chunks 2 and 3 as complete in `transcription_jobs`.
    @Test func partialTranscriptDoesNotPrematurelyCompleteUntranscribedChunks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let baseAnchor = Date(timeIntervalSince1970: 1_790_000_000)

        var chunkIDs: [UUID] = []
        for idx in 0..<3 {
            let cid = UUID()
            chunkIDs.append(cid)
            let env = try fixture.envelope(
                chunkID: cid,
                startFrame: Int64(idx * 16_000),
                frameCount: 16_000,
                sequence: Int64(idx),
                sealedAt: baseAnchor.addingTimeInterval(Double(idx + 1))
            )
            _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
            try await store.markMacAudioChunkUploaded(
                chunkID: cid,
                remoteSHA256: env.manifest.audioSHA256,
                remoteSourceID: "\(store.libraryInstanceID.uuidString.lowercased())/\(fixture.sessionID.uuidString.lowercased())"
            )
        }

        // Mac has only transcribed chunk 0 so far (0..0.9s); chunks 1 and 2 are still queued on Mac!
        try await store.cacheMacRemoteTranscript(
            sessionID: fixture.sessionID,
            spans: [
                MacRemoteTranscriptSpanInput(
                    id: UUID(),
                    text: "第一段话刚转完。",
                    recordedAt: baseAnchor.addingTimeInterval(0.1),
                    endAt: baseAnchor.addingTimeInterval(0.9),
                    speaker: "我",
                    isOwner: true,
                    timezoneOffset: 28_800
                )
            ],
            macGeneration: 1,
            macVersion: 2
        )

        // Chunks 1 and 2 MUST remain unsettled so AudioUploadCoordinator keeps polling batch-status for them!
        let unsettled = Set(try await store.uploadedUnsettledMacAudioChunkIDs(limit: 16))
        #expect(!unsettled.contains(chunkIDs[0]), "Chunk 0 covered by transcript should be settled")
        #expect(unsettled.contains(chunkIDs[1]), "Chunk 1 not yet transcribed must stay unsettled")
        #expect(unsettled.contains(chunkIDs[2]), "Chunk 2 not yet transcribed must stay unsettled")

        _ = try await store.markMacAudioChunksStatus([chunkIDs[1]: "failed"])
        let waiting = try await store.uploadedUnsettledMacAudioChunkIDs(limit: 16)
        #expect(!waiting.contains(chunkIDs[1]))
        let retry = try await store.uploadedUnsettledMacAudioChunks(limit: 16, now: Date().addingTimeInterval(310))
        #expect(retry.contains { $0.chunkID == chunkIDs[1] && $0.wasFailed })
        let resumed = try await store.markMacAudioChunksStatus([chunkIDs[1]: "processing"])
        #expect(resumed == 1)
        #expect(try await store.uploadedUnsettledMacAudioChunkIDs().contains(chunkIDs[1]))

        // Once Mac batch-status explicitly reports silent/done for chunks 1 and 2, they settle cleanly.
        let changed = try await store.markMacAudioChunksStatus([chunkIDs[1]: "silent", chunkIDs[2]: "done"])
        #expect(changed == 2)
        let unsettledAfter = try await store.uploadedUnsettledMacAudioChunkIDs(limit: 16)
        #expect(unsettledAfter.isEmpty)
    }

    /// Slice 2 (Archive side): Transient failures enter exponential backoff and permanent failures
    /// never head-of-line block older healthy chunks.
    @Test func backoffAndPermanentFailuresDoNotBlockHealthyChunks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)

        let olderID = UUID()
        let newestTransientID = UUID()
        let newestPermanentID = UUID()

        let envOlder = try fixture.envelope(chunkID: olderID, startFrame: 0, frameCount: 16_000, sequence: 0, sealedAt: t0)
        let envTrans = try fixture.envelope(chunkID: newestTransientID, startFrame: 16_000, frameCount: 16_000, sequence: 1, sealedAt: t0.addingTimeInterval(60))
        let envPerm = try fixture.envelope(chunkID: newestPermanentID, startFrame: 32_000, frameCount: 16_000, sequence: 2, sealedAt: t0.addingTimeInterval(120))

        for env in [envOlder, envTrans, envPerm] {
            _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
        }

        // Permanent failure on newest chunk + transient failure on second-newest
        try await store.markMacAudioChunkFailed(chunkID: newestPermanentID, error: "HTTP 422 corrupt", permanent: true, now: t0)
        try await store.markMacAudioChunkFailed(chunkID: newestTransientID, error: "HTTP 503", permanent: false, now: t0, retryDelay: 30)

        // Immediately after failure (t0 + 1s): ONLY older healthy chunk is eligible!
        let eligibleNow = try await store.pendingMacAudioUploads(limit: 8, now: t0.addingTimeInterval(1))
        #expect(eligibleNow.map(\.chunkID) == [olderID])

        // After 31s backoff expires: transient chunk becomes eligible again; permanent chunk stays skipped!
        let eligibleLater = try await store.pendingMacAudioUploads(limit: 8, now: t0.addingTimeInterval(31))
        #expect(eligibleLater.map(\.chunkID) == [newestTransientID, olderID])

        // Resetting transient backoff immediately revives transient chunk without reviving permanent chunk.
        try await store.markMacAudioChunkFailed(chunkID: newestTransientID, error: "HTTP 503", permanent: false, now: t0.addingTimeInterval(31), retryDelay: 600)
        #expect(try await store.pendingMacAudioUploads(limit: 8, now: t0.addingTimeInterval(32)).map(\.chunkID) == [olderID])
        try await store.resetTransientMacAudioUploadBackoff()
        #expect(try await store.pendingMacAudioUploads(limit: 8, now: t0.addingTimeInterval(32)).map(\.chunkID) == [newestTransientID, olderID])

        let counts = try await store.macAudioUploadCounts()
        #expect(counts.pending == 1)
        #expect(counts.failed == 1)
        #expect(counts.permanentFailed == 1)
    }

    /// Slice 5 (Archive side): Synced Mac source revisions persist across ArchiveStore restarts.
    @Test func syncedSourceRevisionsPersistAcrossRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        try await store.setMacSyncedSourceRevision(sourceID: "lib/sess1", revision: "1:4:abc:0")
        let reopened = try fixture.store()
        #expect(try await reopened.macSyncedSourceRevisions() == ["lib/sess1": "1:4:abc:0"])
        try await reopened.clearMacSyncedSourceRevisions()
        #expect(try await reopened.macSyncedSourceRevisions().isEmpty)
    }

    /// Legacy already-transcribed historical chunks (complete with no upload row) MUST NOT be
    /// automatically backfilled on upgrade, while untranscribed chunks and explicitly re-queued chunks upload.
    @Test func legacyAlreadyTranscribedChunksAreNotAutoBackfilled() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)

        let untranscribed = UUID()
        let legacyComplete = UUID()
        let legacySilent = UUID()
        let envNew = try fixture.envelope(chunkID: untranscribed, startFrame: 0, frameCount: 16_000, sequence: 0, sealedAt: t0)
        let envDone = try fixture.envelope(chunkID: legacyComplete, startFrame: 16_000, frameCount: 16_000, sequence: 1, sealedAt: t0.addingTimeInterval(60))
        let envSilent = try fixture.envelope(chunkID: legacySilent, startFrame: 32_000, frameCount: 16_000, sequence: 2, sealedAt: t0.addingTimeInterval(120))
        for env in [envNew, envDone, envSilent] {
            _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
        }

        // Simulate legacy on-device ASR having already settled envDone & envSilent before upgrading.
        _ = try await store.markMacAudioChunksStatus([legacyComplete: "done", legacySilent: "silent"])

        let ordered = try await store.pendingMacAudioUploads(limit: 8)
        #expect(ordered.map(\.chunkID) == [untranscribed])
        let counts = try await store.macAudioUploadCounts()
        #expect(counts.pending == 1)

        // Explicitly re-queuing a previously uploaded chunk (e.g. after Mac DB reset) still uploads even if complete.
        try await store.markMacAudioChunkUploaded(chunkID: legacyComplete, remoteSHA256: envDone.manifest.audioSHA256, remoteSourceID: "lib/sess")
        let requeued = try await store.requeueMissingRemoteMacAudioChunks([legacyComplete])
        #expect(requeued == 1)
        let afterRequeue = try await store.pendingMacAudioUploads(limit: 8)
        #expect(afterRequeue.map(\.chunkID) == [untranscribed, legacyComplete])
    }

    /// Reclaiming locally uploaded Mac audio frees older settled chunks while protecting recent,
    /// unuploaded, or unsettled chunks, and keeps playback timelines playable via Mac streaming.
    @Test func pruneUploadedMacAudioReclaimsOldSettledChunksAndPreservesRemotePlaybackAvailability() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let now = Date(timeIntervalSince1970: 1_795_000_000)

        let oldUploadedSettled = UUID()
        let recentUploadedSettled = UUID()
        let oldUploadedUnsettled = UUID()
        let oldUnuploadedSettled = UUID()

        let envs = [
            try fixture.envelope(chunkID: oldUploadedSettled, startFrame: 0, frameCount: 16_000, sequence: 0, sealedAt: now.addingTimeInterval(-7200)),
            try fixture.envelope(chunkID: recentUploadedSettled, startFrame: 16_000, frameCount: 16_000, sequence: 1, sealedAt: now.addingTimeInterval(-600)),
            try fixture.envelope(chunkID: oldUploadedUnsettled, startFrame: 32_000, frameCount: 16_000, sequence: 2, sealedAt: now.addingTimeInterval(-7200)),
            try fixture.envelope(chunkID: oldUnuploadedSettled, startFrame: 48_000, frameCount: 16_000, sequence: 3, sealedAt: now.addingTimeInterval(-7200)),
        ]
        for env in envs {
            guard case .accepted(let receipt) = try await store.commitReceivedChunk(try fixture.deliver(env, to: store)) else {
                Issue.record("Expected accepted chunk")
                return
            }
            try await store.applyReceipt(ReceiptApplied(receipt: receipt))
        }
        try await store.markMacAudioChunkUploaded(chunkID: oldUploadedSettled, remoteSHA256: envs[0].manifest.audioSHA256, remoteSourceID: "lib/s")
        try await store.markMacAudioChunkUploaded(chunkID: recentUploadedSettled, remoteSHA256: envs[1].manifest.audioSHA256, remoteSourceID: "lib/s")
        try await store.markMacAudioChunkUploaded(chunkID: oldUploadedUnsettled, remoteSHA256: envs[2].manifest.audioSHA256, remoteSourceID: "lib/s")
        _ = try await store.markMacAudioChunksStatus([
            oldUploadedSettled: "done",
            recentUploadedSettled: "done",
            oldUnuploadedSettled: "done",
        ])

        let reclaimed = try await store.pruneUploadedMacAudio(keepRecentSeconds: 3600, maxUploadedLocalBytes: 128 * 1024 * 1024, limit: 16, now: now)
        #expect(reclaimed == [oldUploadedSettled], "Only old + uploaded + settled chunk should be reclaimed locally")

        // Recording remains playable via Mac streaming even though oldUploadedSettled was removed from local disk!
        let summary = try await store.recordingSummary(sessionID: fixture.sessionID)
        #expect(summary.audioState == .available)
        let timeline = try await store.playbackTimeline(sessionID: fixture.sessionID, expectedGeneration: 0)
        let reclaimedPart = try #require(timeline.parts.first { $0.manifest.chunkID == oldUploadedSettled })
        #expect(reclaimedPart.audioAvailable == true)
        #expect(reclaimedPart.remoteMacAvailable == true)
        let localPart = try #require(timeline.parts.first { $0.manifest.chunkID == recentUploadedSettled })
        #expect(localPart.audioAvailable == true)
        #expect(localPart.remoteMacAvailable == false)

        let versions = try await store.localSessionVersions()
        let v = try #require(versions[fixture.sessionID])
        #expect(v.generation == 0)
        #expect(v.transcriptVersion == 0)
    }

    @Test func legacyFailedChunksAreRecheckedAndResettableForRetry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let t0 = Date(timeIntervalSince1970: 1_796_000_000)

        let chunkID = UUID()
        let env = try fixture.envelope(chunkID: chunkID, startFrame: 0, frameCount: 16_000, sequence: 0, sealedAt: t0)
        _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
        // Simulate a legacy failed chunk (error_code != 'mac_transcription_failed')
        let ticket = try #require(try await store.claimAnalysisJob(configurationHash: "legacy-asr"))
        try await store.failAnalysis(ticket: ticket, errorCode: "speech_processing", retryable: false)
        try await store.markMacAudioChunkUploaded(chunkID: chunkID, remoteSHA256: env.manifest.audioSHA256, remoteSourceID: "lib/s")

        // Must be returned by uploadedUnsettledMacAudioChunks even when error_code != 'mac_transcription_failed'
        let unsettled = try await store.uploadedUnsettledMacAudioChunks(limit: 16, now: t0)
        #expect(unsettled.map(\.chunkID) == [chunkID])
        #expect(unsettled.first?.wasFailed == true)

        // Marking "pending" when Mac resumes/requeues must clear the legacy failed state
        let reopened = try await store.markMacAudioChunksStatus([chunkID: "pending"])
        #expect(reopened == 1)

        // Marking "failed" sets 5-min recheck backoff; manual resetFailedMacAudioChunksForRetry clears it immediately
        _ = try await store.markMacAudioChunksStatus([chunkID: "failed"])
        let deferred = try await store.uploadedUnsettledMacAudioChunks(limit: 16, now: Date())
        #expect(deferred.isEmpty)

        let resetCount = try await store.resetFailedMacAudioChunksForRetry(sessionID: fixture.sessionID)
        #expect(resetCount == 1)
        let afterReset = try await store.uploadedUnsettledMacAudioChunks(limit: 16, now: Date())
        #expect(afterReset.map(\.chunkID) == [chunkID])
        #expect(afterReset.first?.wasFailed == false)
    }

    @Test func uploadCountsCacheHitsOnSteadyStateAndInvalidatesOnMutation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)

        let chunkID = UUID()
        let env = try fixture.envelope(chunkID: chunkID, startFrame: 0, frameCount: 16_000, sequence: 0, sealedAt: t0)
        _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))

        let first = try await store.macAudioUploadCounts()
        let second = try await store.macAudioUploadCounts()
        #expect(first == second)
        #expect(first.pending == 1 && first.uploaded == 0)
        #expect(await store.macAudioUploadCountsQueryCount == 1, "Repeated steady-state polls must hit revision cache")

        try await store.markMacAudioChunkFailed(chunkID: chunkID, error: "HTTP 503", permanent: false, now: t0)
        let afterFail = try await store.macAudioUploadCounts()
        #expect(afterFail.pending == 0 && afterFail.failed == 1)
        #expect(await store.macAudioUploadCountsQueryCount == 2)

        try await store.markMacAudioChunkUploaded(chunkID: chunkID, remoteSHA256: env.manifest.audioSHA256, remoteSourceID: "lib/s")
        let afterUpload = try await store.macAudioUploadCounts()
        #expect(afterUpload.uploaded == 1 && afterUpload.failed == 0)
        #expect(await store.macAudioUploadCountsQueryCount == 3)
        #expect(try await store.macAuthoritativeSessionIDs() == [fixture.sessionID])
    }

    @Test func binarySearchRemoteTranscriptSpanMappingMatchesExactChunkBoundaries() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let baseAnchor = Date(timeIntervalSince1970: 1_790_000_000)

        var chunkIDs: [UUID] = []
        for idx in 0..<4 {
            let cid = UUID()
            chunkIDs.append(cid)
            let env = try fixture.envelope(
                chunkID: cid,
                startFrame: Int64(idx * 16_000),
                frameCount: 16_000,
                sequence: Int64(idx),
                sealedAt: baseAnchor.addingTimeInterval(Double(idx + 1))
            )
            _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
            try await store.markMacAudioChunkUploaded(chunkID: cid, remoteSHA256: env.manifest.audioSHA256, remoteSourceID: "lib/s")
        }

        let sBefore = UUID(), sExact1 = UUID(), sMid2 = UUID(), sAfter = UUID()
        try await store.cacheMacRemoteTranscript(
            sessionID: fixture.sessionID,
            spans: [
                MacRemoteTranscriptSpanInput(id: sBefore, text: "早于首块", recordedAt: baseAnchor.addingTimeInterval(-0.5), endAt: baseAnchor.addingTimeInterval(0.2)),
                MacRemoteTranscriptSpanInput(id: sExact1, text: "恰好第二块边界", recordedAt: baseAnchor.addingTimeInterval(1.0), endAt: baseAnchor.addingTimeInterval(1.5)),
                MacRemoteTranscriptSpanInput(id: sMid2, text: "第三块中间", recordedAt: baseAnchor.addingTimeInterval(2.4), endAt: baseAnchor.addingTimeInterval(2.8)),
                MacRemoteTranscriptSpanInput(id: sAfter, text: "末尾之后", recordedAt: baseAnchor.addingTimeInterval(9.0), endAt: baseAnchor.addingTimeInterval(9.5)),
            ],
            macGeneration: 0,
            macVersion: 1
        )
        let doc = try await store.readTranscript(sessionID: fixture.sessionID)
        let byID = Dictionary(uniqueKeysWithValues: doc.spans.map { ($0.id, $0.chunkID) })
        #expect(byID[sBefore] == chunkIDs[0])
        #expect(byID[sExact1] == chunkIDs[1])
        #expect(byID[sMid2] == chunkIDs[2])
        #expect(byID[sAfter] == chunkIDs[3])
    }

    @Test func partialIndexUploadQueriesScaleAndMatchExactCountsAndUnsettledStatus() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let base = Date(timeIntervalSince1970: 1_798_000_000)

        // Seed 60 settled/uploaded chunks + 2 pending + 1 failed-due + 1 failed-in-backoff + 1 uploaded-unsettled.
        var settledIDs: [UUID] = []
        for idx in 0..<60 {
            let cid = UUID()
            settledIDs.append(cid)
            let env = try fixture.envelope(
                chunkID: cid,
                startFrame: Int64(idx * 16_000),
                frameCount: 16_000,
                sequence: Int64(idx),
                sealedAt: base.addingTimeInterval(Double(idx))
            )
            _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
            try await store.markMacAudioChunkUploaded(chunkID: cid, remoteSHA256: env.manifest.audioSHA256, remoteSourceID: "lib/s")
        }
        _ = try await store.markMacAudioChunksStatus(Dictionary(uniqueKeysWithValues: settledIDs.map { ($0, "done") }))

        let pendingA = UUID(), pendingB = UUID(), failedDue = UUID(), failedLater = UUID(), unsettled = UUID()
        let extras: [(UUID, Int64, TimeInterval)] = [
            (pendingA, 60, 100), (pendingB, 61, 101), (failedDue, 62, 102), (failedLater, 63, 103), (unsettled, 64, 104)
        ]
        var extraSHAs: [UUID: String] = [:]
        for (cid, seq, offset) in extras {
            let env = try fixture.envelope(
                chunkID: cid,
                startFrame: seq * 16_000,
                frameCount: 16_000,
                sequence: seq,
                sealedAt: base.addingTimeInterval(offset)
            )
            extraSHAs[cid] = env.manifest.audioSHA256
            _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
        }
        try await store.markMacAudioChunkFailed(chunkID: failedDue, error: "timeout", permanent: false, now: base.addingTimeInterval(100), retryDelay: 5)
        try await store.markMacAudioChunkFailed(chunkID: failedLater, error: "timeout", permanent: false, now: base.addingTimeInterval(100), retryDelay: 600)
        try await store.markMacAudioChunkUploaded(chunkID: unsettled, remoteSHA256: extraSHAs[unsettled]!, remoteSourceID: "lib/s")

        let queryNow = base.addingTimeInterval(120)
        let pending = try await store.pendingMacAudioUploads(limit: 16, now: queryNow)
        #expect(Set(pending.map(\.chunkID)) == [pendingA, pendingB, failedDue])
        #expect(!pending.map(\.chunkID).contains(failedLater))

        let counts = try await store.macAudioUploadCounts()
        #expect(counts.pending == 2)
        #expect(counts.failed == 2)
        #expect(counts.uploaded == 61)
        #expect(counts.permanentFailed == 0)

        let unsettledRows = try await store.uploadedUnsettledMacAudioChunks(limit: 16, now: queryNow)
        #expect(unsettledRows.map(\.chunkID) == [unsettled])

        // Verify partial indexes exist and SQLite drives from them without full-scanning `chunks`.
        let db = try ArchiveDatabase(url: store.rootURL.appendingPathComponent("Library/Application Support/MoMoAgent/archive.sqlite"))
        let indexNames = Set(try db.rows("SELECT name FROM sqlite_master WHERE type='index'").compactMap { $0.string(0) })
        #expect(indexNames.contains("transcription_jobs_incomplete"))
        #expect(indexNames.contains("mac_audio_uploads_actionable"))
        let pendingPlan = try db.rows("""
            EXPLAIN QUERY PLAN
            WITH candidates(chunk_id) AS MATERIALIZED (
                SELECT chunk_id FROM mac_audio_uploads
                WHERE upload_state IN ('pending', 'failed')
                  AND (next_retry_at IS NULL OR next_retry_at <= ?)
                UNION
                SELECT chunk_id FROM transcription_jobs
                WHERE state != 'complete'
            )
            SELECT c.id FROM candidates cand
            CROSS JOIN chunks c ON c.id = cand.chunk_id
            CROSS JOIN sessions s ON s.id = c.session_id
            LEFT JOIN mac_audio_uploads u ON u.chunk_id = c.id
            LEFT JOIN transcription_jobs j ON j.chunk_id = c.id
            WHERE s.deleted = 0 AND c.retention = 'present'
            """, [.double(queryNow.timeIntervalSince1970)]).compactMap { $0.string(3) }
        #expect(!pendingPlan.contains(where: { $0 == "SCAN c" || $0.hasPrefix("SCAN chunks") }),
                "pendingMacAudioUploads must drive from partial indexes, got plan: \(pendingPlan)")
        #expect(pendingPlan.contains(where: { $0.contains("mac_audio_uploads_actionable") }),
                "pendingMacAudioUploads must use mac_audio_uploads_actionable, got plan: \(pendingPlan)")
        #expect(pendingPlan.contains(where: { $0.contains("transcription_jobs_incomplete") }),
                "pendingMacAudioUploads must use transcription_jobs_incomplete, got plan: \(pendingPlan)")
    }

    @Test func restoreMacRemoteSessionRestoresTranscriptAndPlaybackMetadataWithoutReupload() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let oldLibraryID = UUID()
        let playableSessionID = UUID()
        let textOnlySessionID = UUID()
        let remoteChunkID1 = UUID()
        let remoteChunkID2 = UUID()
        let span1 = UUID(), span2 = UUID(), span3 = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_796_860_800) // 2026-12-10 08:00:00 +0800
        let tz = 28_800

        // 1. Restore historical session WITH remote audio chunks stored on Mac.
        let playableRemoteID = "\(oldLibraryID.uuidString.lowercased())/\(playableSessionID.uuidString.lowercased())"
        try await store.restoreMacRemoteSession(
            sessionID: playableSessionID,
            remoteSourceID: playableRemoteID,
            spans: [
                MacRemoteTranscriptSpanInput(id: span1, text: "早会确认周报功能", recordedAt: baseDate, endAt: baseDate.addingTimeInterval(3.0), speaker: "我", isOwner: true, timezoneOffset: tz),
                MacRemoteTranscriptSpanInput(id: span2, text: "下午发 TestFlight", recordedAt: baseDate.addingTimeInterval(12.0), endAt: baseDate.addingTimeInterval(15.0), speaker: "小王", isOwner: false, timezoneOffset: tz),
            ],
            remoteAudioChunks: [
                MacRemoteAudioChunkInput(chunkID: remoteChunkID1, sequence: 0, recordedAt: baseDate, durationSeconds: 10.0, codec: "aac", byteCount: 24_000, existsOnMac: true),
                MacRemoteAudioChunkInput(chunkID: remoteChunkID2, sequence: 1, recordedAt: baseDate.addingTimeInterval(10.0), durationSeconds: 10.0, codec: "aac", byteCount: 22_000, existsOnMac: true),
            ],
            macGeneration: 2,
            macVersion: 5
        )

        // 2. Restore older transcript-only session (no audio chunks on Mac).
        let textOnlyRemoteID = "\(oldLibraryID.uuidString.lowercased())/\(textOnlySessionID.uuidString.lowercased())"
        let earlierDate = baseDate.addingTimeInterval(-3600)
        try await store.restoreMacRemoteSession(
            sessionID: textOnlySessionID,
            remoteSourceID: textOnlyRemoteID,
            spans: [
                MacRemoteTranscriptSpanInput(id: span3, text: "早期仅文字归档记录", recordedAt: earlierDate, endAt: earlierDate.addingTimeInterval(4.0), speaker: "我", isOwner: true, timezoneOffset: tz),
            ],
            remoteAudioChunks: [],
            macGeneration: 1,
            macVersion: 3
        )

        // Both sessions must be recognized as Mac-authoritative (never re-uploaded by PhoneContextSync)
        // and must queue zero pending uploads or unsettled transcription polls.
        let macOwned = try await store.macAuthoritativeSessionIDs()
        #expect(macOwned.contains(playableSessionID))
        #expect(macOwned.contains(textOnlySessionID))
        #expect(try await store.pendingMacAudioUploads(limit: 16).isEmpty)
        #expect(try await store.uploadedUnsettledMacAudioChunks(limit: 16).isEmpty)
        #expect(try await store.remoteSourceID(forSession: playableSessionID) == playableRemoteID)
        #expect(try await store.remoteSourceLibraryID(forSession: playableSessionID) == oldLibraryID)
        #expect(try await store.remoteSourceID(forSession: textOnlySessionID) == textOnlyRemoteID)

        // Timeline must render both restored sessions on their exact date with exact spans & audio availability.
        var tzCalendar = Calendar(identifier: .gregorian)
        tzCalendar.timeZone = TimeZone(secondsFromGMT: tz) ?? .current
        let day = TimelineDay(calendarDate: baseDate, calendar: tzCalendar)
        let windows = try await store.timelineDay(day)
        let texts = windows.flatMap(\.paragraphs).map(\.text)
        #expect(texts.contains("早会确认周报功能"))
        #expect(texts.contains("下午发 TestFlight"))
        #expect(texts.contains("早期仅文字归档记录"))

        // Playable session streams from Mac; transcript-only session cleanly marks audio unavailable.
        let playableTimeline = try await store.playbackTimeline(sessionID: playableSessionID, expectedGeneration: 2)
        #expect(playableTimeline.parts.count == 2)
        #expect(playableTimeline.parts.allSatisfy { $0.audioAvailable && $0.remoteMacAvailable })
        #expect(Set(playableTimeline.parts.map(\.manifest.chunkID)) == [remoteChunkID1, remoteChunkID2])

        let textOnlyTimeline = try await store.playbackTimeline(sessionID: textOnlySessionID, expectedGeneration: 1)
        #expect(textOnlyTimeline.parts.count == 1)
        #expect(textOnlyTimeline.parts.allSatisfy { !$0.audioAvailable && !$0.remoteMacAvailable })

        // Updating a restored session with a newer Mac version (e.g. speaker relabel) updates spans in place.
        try await store.restoreMacRemoteSession(
            sessionID: playableSessionID,
            remoteSourceID: playableRemoteID,
            spans: [
                MacRemoteTranscriptSpanInput(id: span1, text: "早会确认周报功能", recordedAt: baseDate, endAt: baseDate.addingTimeInterval(3.0), speaker: "我", isOwner: true, timezoneOffset: tz),
                MacRemoteTranscriptSpanInput(id: span2, text: "下午发 TestFlight", recordedAt: baseDate.addingTimeInterval(12.0), endAt: baseDate.addingTimeInterval(15.0), speaker: "小明", isOwner: false, timezoneOffset: tz),
            ],
            macGeneration: 2,
            macVersion: 6
        )
        let updatedDoc = try await store.readTranscript(sessionID: playableSessionID)
        #expect(updatedDoc.version == 6)
        #expect(updatedDoc.spans.first(where: { $0.id == span2 })?.speaker == "小明")

        // Deleting a restored session locally must prevent future Mac syncs from resurrecting it.
        _ = try await store.deleteSession(id: textOnlySessionID)
        #expect(try await store.localDeletedSessionIDs().contains(textOnlySessionID))
        try await store.restoreMacRemoteSession(
            sessionID: textOnlySessionID,
            remoteSourceID: textOnlyRemoteID,
            spans: [
                MacRemoteTranscriptSpanInput(id: span3, text: "不应复活", recordedAt: earlierDate, endAt: earlierDate.addingTimeInterval(4.0), speaker: "我", isOwner: true, timezoneOffset: tz),
            ],
            macGeneration: 1,
            macVersion: 9
        )
        #expect(try await store.localSessionVersions()[textOnlySessionID] == nil)
    }

    @Test func upgradeRestoredPlaceholderSessionHealsRemotePlaybackAndPreservesCitations() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let oldLibraryID = UUID()
        let unverifiedSessionID = UUID()
        let confirmedTextOnlySessionID = UUID()
        let span1 = UUID(), span2 = UUID(), span3 = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_796_860_800) // 2026-12-10 08:00:00 +0800
        let tz = 28_800

        // Simulate a legacy unverified placeholder restore (audio lookup interrupted) and a confirmed text-only restore.
        let unverifiedRemoteID = "\(oldLibraryID.uuidString.lowercased())/\(unverifiedSessionID.uuidString.lowercased())"
        try await store.restoreMacRemoteSession(
            sessionID: unverifiedSessionID,
            remoteSourceID: unverifiedRemoteID,
            spans: [
                MacRemoteTranscriptSpanInput(id: span1, text: "第一段跨夜录音", recordedAt: baseDate, endAt: baseDate.addingTimeInterval(3.0), speaker: "我", isOwner: true, timezoneOffset: tz),
                MacRemoteTranscriptSpanInput(id: span2, text: "第二段上午会议", recordedAt: baseDate.addingTimeInterval(15.0), endAt: baseDate.addingTimeInterval(18.0), speaker: "小王", isOwner: false, timezoneOffset: tz),
            ],
            remoteAudioChunks: [],
            macGeneration: 1,
            macVersion: 335,
            audioLookupConfirmed: false
        )

        let confirmedRemoteID = "\(oldLibraryID.uuidString.lowercased())/\(confirmedTextOnlySessionID.uuidString.lowercased())"
        try await store.restoreMacRemoteSession(
            sessionID: confirmedTextOnlySessionID,
            remoteSourceID: confirmedRemoteID,
            spans: [
                MacRemoteTranscriptSpanInput(id: span3, text: "确认无原音历史归档", recordedAt: baseDate.addingTimeInterval(-3600), endAt: baseDate.addingTimeInterval(-3596), speaker: "我", isOwner: true, timezoneOffset: tz),
            ],
            remoteAudioChunks: [],
            macGeneration: 1,
            macVersion: 4,
            audioLookupConfirmed: true
        )

        // Only the unverified placeholder should be queued for self-healing.
        let pendingPlaceholders = try await store.macRestoredPlaceholderSessions(limit: 16)
        #expect(pendingPlaceholders == [MacRestoredPlaceholderSession(sessionID: unverifiedSessionID, remoteSourceID: unverifiedRemoteID)])

        // Upgrade with real Mac chunks and verify playback, timeline windows, and preserved (generation, version).
        let chunk1 = UUID(), chunk2 = UUID()
        let upgraded = try await store.upgradeRestoredSessionAudioChunks(
            sessionID: unverifiedSessionID,
            remoteSourceID: unverifiedRemoteID,
            remoteAudioChunks: [
                MacRemoteAudioChunkInput(chunkID: chunk1, sequence: 0, recordedAt: baseDate.addingTimeInterval(-5.0), durationSeconds: 15.0, codec: "aac", byteCount: 30_000, existsOnMac: true),
                MacRemoteAudioChunkInput(chunkID: chunk2, sequence: 1, recordedAt: baseDate.addingTimeInterval(10.0), durationSeconds: 15.0, codec: "aac", byteCount: 31_000, existsOnMac: true),
            ]
        )
        #expect(upgraded)
        #expect(try await store.macRestoredPlaceholderSessions(limit: 16).isEmpty)

        let doc = try await store.readTranscript(sessionID: unverifiedSessionID)
        #expect(doc.generation == 1)
        #expect(doc.version == 335)
        #expect(doc.spans.first(where: { $0.id == span1 })?.chunkID == chunk1)
        #expect(doc.spans.first(where: { $0.id == span2 })?.chunkID == chunk2)

        let playback = try await store.playbackTimeline(sessionID: unverifiedSessionID, expectedGeneration: 1)
        #expect(playback.parts.count == 2)
        #expect(playback.parts.allSatisfy { $0.audioAvailable && $0.remoteMacAvailable })
        #expect(Set(playback.parts.map(\.manifest.chunkID)) == [chunk1, chunk2])

        var tzCalendar = Calendar(identifier: .gregorian)
        tzCalendar.timeZone = TimeZone(secondsFromGMT: tz) ?? .current
        let day = TimelineDay(calendarDate: baseDate, calendar: tzCalendar)
        let windows = try await store.timelineDay(day)
        let texts = windows.flatMap(\.paragraphs).map(\.text)
        #expect(texts.contains("第一段跨夜录音"))
        #expect(texts.contains("第二段上午会议"))

        // Marking another unverified placeholder as audio-unavailable prevents repeated re-probing.
        let unavailableSessionID = UUID()
        let unavailableRemoteID = "\(oldLibraryID.uuidString.lowercased())/\(unavailableSessionID.uuidString.lowercased())"
        try await store.restoreMacRemoteSession(
            sessionID: unavailableSessionID,
            remoteSourceID: unavailableRemoteID,
            spans: [
                MacRemoteTranscriptSpanInput(id: UUID(), text: "已过期的录音", recordedAt: baseDate.addingTimeInterval(-7200), endAt: baseDate.addingTimeInterval(-7196), speaker: "我", isOwner: true, timezoneOffset: tz),
            ],
            remoteAudioChunks: [],
            macGeneration: 1,
            macVersion: 2,
            audioLookupConfirmed: false
        )
        #expect(try await store.macRestoredPlaceholderSessions(limit: 16).map(\.sessionID) == [unavailableSessionID])
        try await store.markMacRestoredAudioUnavailable(sessionID: unavailableSessionID)
        #expect(try await store.macRestoredPlaceholderSessions(limit: 16).isEmpty)
    }

    @Test func macAudioUploadAgeSummaryReportsRelativeAgesAndUnsettledCount() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let now = Date(timeIntervalSince1970: 1_796_100_000)

        let olderPendingID = UUID()
        let olderEnv = try fixture.envelope(chunkID: olderPendingID, startFrame: 0, frameCount: 16_000, sequence: 0, sealedAt: now.addingTimeInterval(-3600))
        _ = try await store.commitReceivedChunk(try fixture.deliver(olderEnv, to: store))

        let newerPendingID = UUID()
        let newerEnv = try fixture.envelope(chunkID: newerPendingID, startFrame: 16_000, frameCount: 16_000, sequence: 1, sealedAt: now.addingTimeInterval(-120))
        _ = try await store.commitReceivedChunk(try fixture.deliver(newerEnv, to: store))

        let unsettledID = UUID()
        let unsettledEnv = try fixture.envelope(chunkID: unsettledID, startFrame: 32_000, frameCount: 16_000, sequence: 2, sealedAt: now.addingTimeInterval(-60))
        _ = try await store.commitReceivedChunk(try fixture.deliver(unsettledEnv, to: store))

        let settledID = UUID()
        let settledEnv = try fixture.envelope(chunkID: settledID, startFrame: 48_000, frameCount: 16_000, sequence: 3, sealedAt: now.addingTimeInterval(-30))
        _ = try await store.commitReceivedChunk(try fixture.deliver(settledEnv, to: store))

        let sourceID = "\(store.libraryInstanceID.uuidString.lowercased())/\(fixture.sessionID.uuidString.lowercased())"
        try await store.markMacAudioChunkUploaded(chunkID: unsettledID, remoteSHA256: unsettledEnv.manifest.audioSHA256, remoteSourceID: sourceID)
        try await store.markMacAudioChunkUploaded(chunkID: settledID, remoteSHA256: settledEnv.manifest.audioSHA256, remoteSourceID: sourceID)
        _ = try await store.markMacAudioChunksStatus([settledID: "done"])

        let summary = try await store.macAudioUploadAgeSummary(now: now)
        #expect(summary.oldestPendingAgeSec == 3600)
        #expect(summary.newestPendingAgeSec == 120)
        #expect(summary.unsettledCount == 1)

        // Verify EXPLAIN QUERY PLAN for the age summary avoids full-table scans on chunks/mac_audio_uploads.
        let plan = try await store.database.rows("""
            EXPLAIN QUERY PLAN
            WITH candidates(chunk_id) AS MATERIALIZED (
                SELECT chunk_id FROM mac_audio_uploads
                WHERE upload_state IN ('pending', 'failed')
                UNION
                SELECT chunk_id FROM transcription_jobs
                WHERE state != 'complete'
            )
            SELECT MIN(c.sealed_at), MAX(c.sealed_at)
            FROM candidates cand
            CROSS JOIN chunks c ON c.id = cand.chunk_id
            CROSS JOIN sessions s ON s.id = c.session_id
            LEFT JOIN mac_audio_uploads u ON u.chunk_id = c.id
            LEFT JOIN transcription_jobs j ON j.chunk_id = c.id
            WHERE s.deleted = 0 AND c.retention = 'present'
            """).compactMap { $0.string(3) }.joined(separator: "\n")
        #expect(!plan.contains("SCAN chunks"), "Age summary query must never full-scan chunks: \(plan)")
        #expect(!plan.contains("SCAN mac_audio_uploads\n"), "Age summary query must use partial index on mac_audio_uploads: \(plan)")

        // Draining the remaining pending chunks clears oldest/newest ages while preserving unsettled count.
        try await store.markMacAudioChunkUploaded(chunkID: olderPendingID, remoteSHA256: olderEnv.manifest.audioSHA256, remoteSourceID: sourceID)
        try await store.markMacAudioChunkUploaded(chunkID: newerPendingID, remoteSHA256: newerEnv.manifest.audioSHA256, remoteSourceID: sourceID)
        let drained = try await store.macAudioUploadAgeSummary(now: now)
        #expect(drained.oldestPendingAgeSec == nil)
        #expect(drained.newestPendingAgeSec == nil)
        #expect(drained.unsettledCount == 3)
    }

    @Test func applyMacRemoteTranscriptDeltaIncrementalSearchCursorAndOldestFirstQueue() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let base = Date(timeIntervalSince1970: 1_790_000_000)

        // Stage 3 chunks at distinct sealedAt timestamps so oldestFirst vs newestFirst ordering is unambiguous.
        let c0 = UUID(), c1 = UUID(), c2 = UUID()
        let e0 = try fixture.envelope(chunkID: c0, startFrame: 0, frameCount: 32_000, sequence: 0, sealedAt: base.addingTimeInterval(2))
        let e1 = try fixture.envelope(chunkID: c1, startFrame: 32_000, frameCount: 32_000, sequence: 1, sealedAt: base.addingTimeInterval(4))
        let e2 = try fixture.envelope(chunkID: c2, startFrame: 64_000, frameCount: 32_000, sequence: 2, sealedAt: base.addingTimeInterval(6))
        let anchor = e0.manifest.wallClockAnchor
        for env in [e0, e1, e2] {
            _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
        }

        // Verify newest-first (default) vs oldest-first queue selection.
        let newestOrder = try await store.pendingMacAudioUploads(limit: 3, oldestFirst: false).map(\.chunkID)
        let oldestOrder = try await store.pendingMacAudioUploads(limit: 3, oldestFirst: true).map(\.chunkID)
        #expect(newestOrder == [c2, c1, c0])
        #expect(oldestOrder == [c0, c1, c2])

        let sourceID = "\(store.libraryInstanceID.uuidString.lowercased())/\(fixture.sessionID.uuidString.lowercased())"
        try await store.markMacAudioChunkUploaded(chunkID: c0, remoteSHA256: e0.manifest.audioSHA256, remoteSourceID: sourceID)
        try await store.markMacAudioChunkUploaded(chunkID: c1, remoteSHA256: e1.manifest.audioSHA256, remoteSourceID: sourceID)

        // 1. Page 1 of version 2 (multi-page catch-up): applies span1, saves in-progress cursor (completedRevision: nil).
        let sp1 = UUID(), sp2 = UUID(), sp3 = UUID(), sp0 = UUID()
        try await store.applyMacRemoteTranscriptDelta(
            sessionID: fixture.sessionID,
            upsertedSpans: [
                MacRemoteTranscriptSpanInput(id: sp1, text: "增量第一句苹果", recordedAt: anchor.addingTimeInterval(0.5), endAt: anchor.addingTimeInterval(1.2), speaker: "我", isOwner: true, timezoneOffset: 28_800),
            ],
            deletedSpanIDs: [],
            resetExisting: false,
            macGeneration: 0,
            macVersion: 2
        )
        try await store.setMacSyncedSourceCursor(sourceID: sourceID, generation: 0, syncSeq: 1, completedRevision: nil)
        let cursor1 = try await store.macSyncedSourceCursor(sourceID: sourceID)
        #expect(cursor1?.generation == 0)
        #expect(cursor1?.syncSeq == 1)
        #expect(try await store.macSyncedSourceRevisions()[sourceID] == nil, "In-progress delta must not mark source revision complete")

        // 2. Page 2 of same version 2: appends span2 without inflating version past 2.
        try await store.applyMacRemoteTranscriptDelta(
            sessionID: fixture.sessionID,
            upsertedSpans: [
                MacRemoteTranscriptSpanInput(id: sp2, text: "增量第二句香蕉", recordedAt: anchor.addingTimeInterval(2.5), endAt: anchor.addingTimeInterval(3.2), speaker: "张三", isOwner: false, timezoneOffset: 28_800),
            ],
            deletedSpanIDs: [],
            resetExisting: false,
            retainOnlySpanIDs: [sp1, sp2],
            macGeneration: 0,
            macVersion: 2
        )
        try await store.setMacSyncedSourceCursor(sourceID: sourceID, generation: 0, syncSeq: 2, completedRevision: "0:2:h2:0")
        #expect(try await store.macSyncedSourceRevisions()[sourceID] == "0:2:h2:0")
        let snapAfterPage2 = try await store.transcriptSnapshot(sessionID: fixture.sessionID)
        #expect(snapAfterPage2.document.version == 2)
        #expect(snapAfterPage2.document.spans.map(\.id) == [sp1, sp2])
        #expect(try await store.searchTranscripts(query: "香蕉").map(\.source.spanID) == [sp2])

        // 3. Incremental delta v3: out-of-order backfill sp0 + speaker/text update on sp2 + delete sp1.
        try await store.applyMacRemoteTranscriptDelta(
            sessionID: fixture.sessionID,
            upsertedSpans: [
                MacRemoteTranscriptSpanInput(id: sp0, text: "更早补传樱桃", recordedAt: anchor.addingTimeInterval(0.1), endAt: anchor.addingTimeInterval(0.4), speaker: "我", isOwner: true, timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: sp2, text: "增量第二句橘子", recordedAt: anchor.addingTimeInterval(2.5), endAt: anchor.addingTimeInterval(3.2), speaker: "李四", isOwner: false, timezoneOffset: 28_800),
            ],
            deletedSpanIDs: [sp1],
            resetExisting: false,
            macGeneration: 0,
            macVersion: 3
        )
        let snapV3 = try await store.transcriptSnapshot(sessionID: fixture.sessionID)
        #expect(snapV3.document.version == 3)
        #expect(snapV3.document.spans.map(\.id) == [sp0, sp2])
        #expect(snapV3.document.spans.last?.speaker == "李四")
        #expect(try await store.searchTranscripts(query: "苹果").isEmpty, "Deleted span must be removed from transcript_search")
        #expect(try await store.searchTranscripts(query: "香蕉").isEmpty, "Updated span text must replace old transcript_search text")
        #expect(try await store.searchTranscripts(query: "橘子").map(\.source.spanID) == [sp2])
        #expect(try await store.searchTranscripts(query: "樱桃").map(\.source.spanID) == [sp0])

        // 4. Generation reset replaces all prior spans atomically.
        try await store.applyMacRemoteTranscriptDelta(
            sessionID: fixture.sessionID,
            upsertedSpans: [
                MacRemoteTranscriptSpanInput(id: sp3, text: "新世代西瓜", recordedAt: anchor.addingTimeInterval(1.0), endAt: anchor.addingTimeInterval(1.5), speaker: "我", isOwner: true, timezoneOffset: 28_800),
            ],
            deletedSpanIDs: [],
            resetExisting: true,
            macGeneration: 2,
            macVersion: 1
        )
        let snapGen2 = try await store.transcriptSnapshot(sessionID: fixture.sessionID)
        #expect(snapGen2.document.generation == 2)
        #expect(snapGen2.document.spans.map(\.id) == [sp3])
        #expect(try await store.searchTranscripts(query: "西瓜").map(\.source.spanID) == [sp3])
        #expect(try await store.searchTranscripts(query: "橘子").isEmpty)
    }

    /// Regression tests for adversarial review P0/P1 findings:
    /// - P0-1: Interrupted multi-page `afterSeq == 0` bootstrap prunes pre-existing zombie spans across restarts.
    /// - P0-2: Same-version multi-page replacement & generation-reset version drop mark projection pending
    ///         instead of stalling or setting `projection_blocked = 1`, and leave zero orphaned `transcript_blocks`.
    /// - P1-1 / P1-4 / P1-6: Empty-delta version advance, cursor-preserving `clearMacSyncedSourceRevisions()`,
    ///         in-place order preservation on clamped/tied timestamps, and index-backed chunk anchor query plan.
    @Test func deltaBootstrapZombiePruningProjectionSafetyTiedOrderAndCursorPreservation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let base = Date(timeIntervalSince1970: 1_790_000_000)

        let c0 = UUID(), c1 = UUID()
        let e0 = try fixture.envelope(chunkID: c0, startFrame: 0, frameCount: 32_000, sequence: 0, sealedAt: base.addingTimeInterval(2))
        let e1 = try fixture.envelope(chunkID: c1, startFrame: 32_000, frameCount: 32_000, sequence: 1, sealedAt: base.addingTimeInterval(4))
        for env in [e0, e1] {
            _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
        }
        let anchor = e0.manifest.wallClockAnchor
        let sourceID = "\(store.libraryInstanceID.uuidString.lowercased())/\(fixture.sessionID.uuidString.lowercased())"

        // Seed pre-upgrade local transcript containing a zombie span + 2 tied-timestamp spans, then project to disk.
        let zombieID = UUID(), s1 = UUID(), s2 = UUID(), s3 = UUID()
        try await store.cacheMacRemoteTranscript(
            sessionID: fixture.sessionID,
            spans: [
                MacRemoteTranscriptSpanInput(id: zombieID, text: "已删除僵尸句", recordedAt: anchor.addingTimeInterval(0.3), endAt: anchor.addingTimeInterval(0.8), speaker: "我", isOwner: true, timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: s1, text: "同帧第一句", recordedAt: anchor.addingTimeInterval(10.0), endAt: anchor.addingTimeInterval(10.5), speaker: "我", isOwner: true, timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: s2, text: "同帧第二句", recordedAt: anchor.addingTimeInterval(10.0), endAt: anchor.addingTimeInterval(10.5), speaker: "张三", isOwner: false, timezoneOffset: 28_800),
            ],
            macGeneration: 0,
            macVersion: 2
        )
        try await store.projectPendingDocuments(sessionID: fixture.sessionID)
        _ = try await store.transcriptFileURL(sessionID: fixture.sessionID, markdown: true)

        // P0-1 + P0-2: Interrupted multi-page afterSeq=0 bootstrap at SAME version (v2) onto existing projected transcript.
        let applied1 = try await store.applyMacRemoteTranscriptDelta(
            sessionID: fixture.sessionID,
            upsertedSpans: [
                MacRemoteTranscriptSpanInput(id: s1, text: "同帧第一句", recordedAt: anchor.addingTimeInterval(10.0), endAt: anchor.addingTimeInterval(10.5), speaker: "我", isOwner: true, timezoneOffset: 28_800),
            ],
            deletedSpanIDs: [],
            resetExisting: false,
            macGeneration: 0,
            macVersion: 2,
            deltaSource: (sourceID: sourceID, afterSeq: 0, nextSeq: 1, hasMore: true, completedRevision: nil)
        )
        #expect(applied1)
        // Projecting between page 1 and page 2 must re-project cleanly without blocking!
        try await store.projectPendingDocuments(sessionID: fixture.sessionID, includeUnchanged: false)
        _ = try await store.transcriptFileURL(sessionID: fixture.sessionID, markdown: true)

        // Simulate app restart before page 2 arrives: reopen ArchiveStore and complete bootstrap at afterSeq=1.
        let reopened = try fixture.store()
        let applied2 = try await reopened.applyMacRemoteTranscriptDelta(
            sessionID: fixture.sessionID,
            upsertedSpans: [
                MacRemoteTranscriptSpanInput(id: s2, text: "同帧第二句", recordedAt: anchor.addingTimeInterval(10.0), endAt: anchor.addingTimeInterval(10.5), speaker: "张三", isOwner: false, timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: s3, text: "新增第三句", recordedAt: anchor.addingTimeInterval(2.5), endAt: anchor.addingTimeInterval(3.0), speaker: "我", isOwner: true, timezoneOffset: 28_800),
            ],
            deletedSpanIDs: [],
            resetExisting: false,
            macGeneration: 0,
            macVersion: 2,
            deltaSource: (sourceID: sourceID, afterSeq: 1, nextSeq: 3, hasMore: false, completedRevision: "0:2:done:0")
        )
        #expect(applied2)
        let afterBootstrap = try await reopened.transcriptSnapshot(sessionID: fixture.sessionID)
        #expect(!afterBootstrap.document.spans.map(\.id).contains(zombieID), "Pre-bootstrap zombie span must be pruned even across restart")
        #expect(Set(afterBootstrap.document.spans.map(\.id)) == [s1, s2, s3])
        #expect(try await reopened.searchTranscripts(query: "已删除僵尸句").isEmpty)
        // Same-version page 2 marked projection pending -> transcriptFileURL throws projectionPending (NOT projectionConflict!),
        // and projectPendingDocuments(includeUnchanged: false) cleanly refreshes disk files.
        do {
            _ = try await reopened.transcriptFileURL(sessionID: fixture.sessionID, markdown: true)
            Issue.record("Expected projectionPending before re-projection")
        } catch ArchiveError.projectionPending {}
        try await reopened.projectPendingDocuments(sessionID: fixture.sessionID, includeUnchanged: false)
        let mdURL = try await reopened.transcriptFileURL(sessionID: fixture.sessionID, markdown: true)
        #expect(try String(contentsOf: mdURL, encoding: .utf8).contains("新增第三句"))

        // P1-6: Speaker relabel on s1 (which shares clamped end frame with s2) must keep s1 BEFORE s2.
        let beforeOrder = try await reopened.transcriptSnapshot(sessionID: fixture.sessionID).document.spans.map(\.id)
        let s1Idx = try #require(beforeOrder.firstIndex(of: s1))
        let s2Idx = try #require(beforeOrder.firstIndex(of: s2))
        #expect(s1Idx < s2Idx)
        try await reopened.applyMacRemoteTranscriptDelta(
            sessionID: fixture.sessionID,
            upsertedSpans: [
                MacRemoteTranscriptSpanInput(id: s1, text: "同帧第一句", recordedAt: anchor.addingTimeInterval(10.0), endAt: anchor.addingTimeInterval(10.5), speaker: "李四", isOwner: false, timezoneOffset: 28_800),
            ],
            deletedSpanIDs: [],
            resetExisting: false,
            macGeneration: 0,
            macVersion: 3,
            deltaSource: (sourceID: sourceID, afterSeq: 3, nextSeq: 4, hasMore: false, completedRevision: "0:3:relabel:0")
        )
        let afterRelabel = try await reopened.transcriptSnapshot(sessionID: fixture.sessionID).document.spans
        #expect(afterRelabel.map(\.id) == beforeOrder, "In-place speaker relabel on clamped timestamp must not scramble span order")

        // P1-1: Empty delta version advance updates transcript_version to match Mac citations.
        try await reopened.applyMacRemoteTranscriptDelta(
            sessionID: fixture.sessionID,
            upsertedSpans: [],
            deletedSpanIDs: [],
            resetExisting: false,
            macGeneration: 0,
            macVersion: 4,
            deltaSource: (sourceID: sourceID, afterSeq: 4, nextSeq: 4, hasMore: false, completedRevision: "0:4:bump:0")
        )
        #expect(try await reopened.transcriptSnapshot(sessionID: fixture.sessionID).document.version == 4)

        // P1-4: clearMacSyncedSourceRevisions() clears completed revisions while preserving delta cursor.
        try await reopened.clearMacSyncedSourceRevisions()
        #expect(try await reopened.macSyncedSourceRevisions().isEmpty)
        let preservedCursor = try await reopened.macSyncedSourceCursor(sourceID: sourceID)
        #expect(preservedCursor?.generation == 0)
        #expect(preservedCursor?.syncSeq == 4)

        // P0-2 (generation bump lowering version 4 -> 1) + zero orphaned transcript_blocks.
        try await reopened.projectPendingDocuments(sessionID: fixture.sessionID, includeUnchanged: false)
        let blocksBeforeGenBump = try await reopened.database.rows("SELECT COUNT(*) FROM transcript_blocks").first?.integer(0) ?? 0
        let gen2Span = UUID()
        try await reopened.applyMacRemoteTranscriptDelta(
            sessionID: fixture.sessionID,
            upsertedSpans: [
                MacRemoteTranscriptSpanInput(id: gen2Span, text: "二代重转内容", recordedAt: anchor.addingTimeInterval(0.5), endAt: anchor.addingTimeInterval(1.0), speaker: "我", isOwner: true, timezoneOffset: 28_800),
            ],
            deletedSpanIDs: [],
            resetExisting: true,
            macGeneration: 1,
            macVersion: 1,
            deltaSource: (sourceID: sourceID, afterSeq: 4, nextSeq: 1, hasMore: false, completedRevision: "1:1:gen2:0")
        )
        let blocksAfterGenBump = try await reopened.database.rows("SELECT COUNT(*) FROM transcript_blocks").first?.integer(0) ?? 0
        #expect(blocksAfterGenBump == blocksBeforeGenBump, "Generation bump must not leave orphaned transcript_blocks from deleted old generation")
        try await reopened.projectPendingDocuments(sessionID: fixture.sessionID, includeUnchanged: false)
        let gen2MD = try await reopened.transcriptFileURL(sessionID: fixture.sessionID, markdown: true)
        #expect(try String(contentsOf: gen2MD, encoding: .utf8).contains("二代重转内容"))

        // EXPLAIN QUERY PLAN for loadSessionChunkAnchors uses chunks_session with zero TEMP B-TREE.
        let anchorPlan = try await reopened.database.rows(
            "EXPLAIN QUERY PLAN SELECT id, epoch_id, wall_clock_anchor, start_frame, end_frame, timebase_hz FROM chunks WHERE session_id = ?",
            [.text(fixture.sessionID.uuidString)]
        ).compactMap { $0.string(3) }.joined(separator: "\n")
        #expect(anchorPlan.contains("USING INDEX chunks_session"), "loadSessionChunkAnchors must use chunks_session index: \(anchorPlan)")
        #expect(!anchorPlan.contains("TEMP B-TREE"), "loadSessionChunkAnchors must avoid SQL TEMP B-TREE: \(anchorPlan)")
    }

    @Test func speechPriorityStrictlyPrecedesLikelySilentAndSupportsSpeechOnlyFilter() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let t0 = Date(timeIntervalSince1970: 1_798_000_000)

        let speechOld = UUID()
        let silentMid = UUID()
        let speechNew = UUID()
        let silentNewest = UUID()
        let legacyUnknown = UUID()

        let silentActivity = ChunkAudioActivity(peakFrameDbfs: -62.0, activeMs: 0, likelySilent: true)
        let speechActivity = ChunkAudioActivity(peakFrameDbfs: -20.0, activeMs: 8_000, likelySilent: false)

        let envelopes = [
            try fixture.envelope(chunkID: speechOld, startFrame: 0, frameCount: 1600, sequence: 0, sealedAt: t0, audioActivity: speechActivity),
            try fixture.envelope(chunkID: silentMid, startFrame: 1600, frameCount: 1600, sequence: 1, sealedAt: t0.addingTimeInterval(60), audioActivity: silentActivity),
            try fixture.envelope(chunkID: legacyUnknown, startFrame: 3200, frameCount: 1600, sequence: 2, sealedAt: t0.addingTimeInterval(120), audioActivity: nil),
            try fixture.envelope(chunkID: speechNew, startFrame: 4800, frameCount: 1600, sequence: 3, sealedAt: t0.addingTimeInterval(180), audioActivity: speechActivity),
            try fixture.envelope(chunkID: silentNewest, startFrame: 6400, frameCount: 1600, sequence: 4, sealedAt: t0.addingTimeInterval(240), audioActivity: silentActivity),
        ]
        for env in envelopes {
            _ = try await store.commitReceivedChunk(try fixture.deliver(env, to: store))
        }

        // Default (includeSilent: true): ALL speech + legacy-unknown chunks come strictly before likely-silent chunks.
        let allNewest = try await store.pendingMacAudioUploads(limit: 16, now: t0.addingTimeInterval(300), oldestFirst: false, includeSilent: true)
        #expect(allNewest.map(\.chunkID) == [speechNew, legacyUnknown, speechOld, silentNewest, silentMid])
        #expect(allNewest.prefix(3).allSatisfy { !$0.isLikelySilent })
        #expect(allNewest.suffix(2).allSatisfy { $0.isLikelySilent })

        let allOldest = try await store.pendingMacAudioUploads(limit: 16, now: t0.addingTimeInterval(300), oldestFirst: true, includeSilent: true)
        #expect(allOldest.map(\.chunkID) == [speechOld, legacyUnknown, speechNew, silentMid, silentNewest])

        // Speech-only filter excludes likely-silent chunks cleanly while keeping legacy nil-activity chunks.
        let speechOnly = try await store.pendingMacAudioUploads(limit: 16, now: t0.addingTimeInterval(300), oldestFirst: false, includeSilent: false)
        #expect(speechOnly.map(\.chunkID) == [speechNew, legacyUnknown, speechOld])

        // EXPLAIN QUERY PLAN matching exact production `pendingMacAudioUploads(includeSilent: false)` SQL.
        let queryNow = t0.addingTimeInterval(300).timeIntervalSince1970
        let plan = try await store.database.rows("""
            EXPLAIN QUERY PLAN
            WITH candidates(chunk_id) AS MATERIALIZED (
                SELECT chunk_id FROM mac_audio_uploads
                WHERE upload_state IN ('pending', 'failed')
                  AND (next_retry_at IS NULL OR next_retry_at <= ?)
                UNION
                SELECT chunk_id FROM transcription_jobs
                WHERE state != 'complete'
            )
            SELECT c.id, c.session_id, c.manifest, c.relative_path, COALESCE(u.retry_count, 0), c.speech_priority
            FROM candidates cand
            CROSS JOIN chunks c ON c.id = cand.chunk_id
            CROSS JOIN sessions s ON s.id = c.session_id
            LEFT JOIN mac_audio_uploads u ON u.chunk_id = c.id
            LEFT JOIN transcription_jobs j ON j.chunk_id = c.id
            WHERE s.deleted = 0
              AND c.retention = 'present'
              AND c.speech_priority = 0
              AND (
                u.upload_state IN ('pending', 'failed')
                OR (u.upload_state IS NULL AND (j.state IS NULL OR j.state != 'complete'))
              )
              AND (u.next_retry_at IS NULL OR u.next_retry_at <= ?)
            ORDER BY c.speech_priority ASC,
                     CASE WHEN j.state IS NULL OR j.state != 'complete' THEN 0 ELSE 1 END ASC,
                     c.sealed_at DESC,
                     c.storage_sequence DESC
            LIMIT 16
            """, [.double(queryNow), .double(queryNow)]).compactMap { $0.string(3) }
        #expect(!plan.contains(where: { $0 == "SCAN c" || $0.hasPrefix("SCAN chunks") }), "Speech-only upload query must stay index-driven: \(plan)")
        #expect(plan.contains(where: { $0.contains("mac_audio_uploads_actionable") }), "Must use mac_audio_uploads_actionable: \(plan)")
        #expect(plan.contains(where: { $0.contains("transcription_jobs_incomplete") }), "Must use transcription_jobs_incomplete: \(plan)")
    }

    @Test func restoredMacSessionMigratesUpgradesPlaceholdersSafelyAndRejectsForeignWatch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let initialStore = try fixture.store()
        let watchID = UUID(), foreignWatchID = UUID(), oldLibraryID = UUID(), sessionID = UUID(), realEpochID = UUID()
        let chunk0ID = UUID(), chunk1ID = UUID(), chunk2ID = UUID(), span0ID = UUID(), span1ID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_798_370_000), tz = 28_800
        let remoteSourceID = "\(oldLibraryID.uuidString.lowercased())/\(sessionID.uuidString.lowercased())"

        try await initialStore.restoreMacRemoteSession(
            sessionID: sessionID,
            remoteSourceID: remoteSourceID,
            spans: [
                MacRemoteTranscriptSpanInput(id: span0ID, text: "第一段坐标偏移转写。", recordedAt: baseDate.addingTimeInterval(0.02),
                                             endAt: baseDate.addingTimeInterval(0.08), speaker: "我", isOwner: true, timezoneOffset: tz),
                MacRemoteTranscriptSpanInput(id: span1ID, text: "第二段合成纪元转写。", recordedAt: baseDate.addingTimeInterval(10.02),
                                             endAt: baseDate.addingTimeInterval(10.08), speaker: "我", isOwner: true, timezoneOffset: tz),
            ],
            remoteAudioChunks: [
                MacRemoteAudioChunkInput(chunkID: chunk0ID, sequence: 0, recordedAt: baseDate, durationSeconds: 1.0,
                                         codec: "pcm_s16le", byteCount: Int64(fixture.audio.count), existsOnMac: true),
                MacRemoteAudioChunkInput(chunkID: chunk1ID, sequence: 1, recordedAt: baseDate.addingTimeInterval(10.0), durationSeconds: 1.0,
                                         codec: "pcm_s16le", byteCount: Int64(fixture.audio.count), existsOnMac: true),
            ],
            macGeneration: 1,
            macVersion: 2
        )

        // Simulate a pre-migration restored DB (columns default 0, migration marker absent) + FK speaker_feedback_anchors + unplayable chunk1.
        let oldSyntheticEpochID = try #require(
            try await initialStore.database.rows("SELECT epoch_id FROM chunks WHERE id=?", [.text(chunk0ID.uuidString)]).first?.string(0)
        )
        try await initialStore.database.execute("UPDATE chunks SET is_remote_placeholder=0 WHERE session_id=?", [.text(sessionID.uuidString)])
        try await initialStore.database.execute("UPDATE sessions SET source_device_unbound=0 WHERE id=?", [.text(sessionID.uuidString)])
        try await initialStore.database.execute("DELETE FROM metadata WHERE key='remote_restore_origin_v1'")
        try await initialStore.database.execute("UPDATE mac_audio_uploads SET remote_sha256=NULL WHERE chunk_id=?", [.text(chunk1ID.uuidString)])
        let anchorID = UUID().uuidString
        try await initialStore.database.execute("""
            INSERT INTO speaker_feedback_anchors(id,session_id,epoch_id,start_frame,end_frame,confirmed_person,rejected_people_json,batch_key,batch_size,seeded_revision,reconciled)
            VALUES(?,?,?,?,?,?,?,?,?,?,0)
            """, [.text(anchorID), .text(sessionID.uuidString), .text(oldSyntheticEpochID), .integer(0), .integer(1600),
                  .text("p1"), .text("[]"), .text("b1"), .integer(1), .null])

        // Reopen ArchiveStore -> one-time migration must backfill explicit placeholder & unbound flags.
        let store = try fixture.store()
        let shiftedAnchor = baseDate.addingTimeInterval(-0.01)
        func makeEnv(chunkID: UUID, source: UUID = watchID, epoch: UUID = realEpochID, start: Int64, seq: Int64, offset: TimeInterval) throws -> ManifestEnvelope {
            try ManifestEnvelope(manifest: ChunkManifest(
                sessionID: sessionID, epochID: epoch, chunkID: chunkID, sourceDeviceID: source, sourceBuild: "194",
                sequence: seq, frames: FrameRange(start: start, count: 1600), timebaseHz: 16_000,
                wallClockAnchor: shiftedAnchor, timezoneOffset: tz, codec: .pcmInt16, sampleRate: 16_000,
                channels: 1, decodedFrameCount: 1600, byteCount: Int64(fixture.audio.count),
                audioSHA256: ContentHash.sha256(fixture.audio), sealedAt: baseDate.addingTimeInterval(offset), sourceKind: .watch
            ))
        }
        let env0 = try makeEnv(chunkID: chunk0ID, start: 160, seq: 0, offset: 0.1)
        let env1 = try makeEnv(chunkID: chunk1ID, start: 160_160, seq: 1, offset: 10.1)
        let env2 = try makeEnv(chunkID: chunk2ID, start: 161_760, seq: 2, offset: 11.1)

        // 1. Reconcile + Watch status bind the unbound restored session cleanly without .conflict / sourceMismatch.
        let recResp = try await store.receiveReconcileRequest(try ReconcileRequest(
            sourceDeviceID: watchID, receiverDeviceID: fixture.deviceID, libraryInstanceID: store.libraryInstanceID,
            items: [ReconcileChunkIdentity(envelope: env0), ReconcileChunkIdentity(envelope: env2)]
        ))
        #expect(recResp.results.allSatisfy { $0.state == .unknown })
        let watchStatus = try StatusSnapshot(
            sourceDeviceID: watchID, sourceBuild: "194", sourceStoreInstanceID: UUID(), revision: 1, sampledAt: baseDate.addingTimeInterval(5),
            payload: .watch(WatchCaptureStatus(receiverLibraryInstanceID: store.libraryInstanceID, sessionID: sessionID, epochID: realEpochID,
                                               activity: .recording, capturedDuration: 5, sealedDuration: 0.2, pendingChunkCount: 2, pendingBytes: 6400,
                                               lastSampleFrame: 163_360, timebaseHz: 16_000, lastSampleAge: 0.1))
        )
        #expect(try await store.receiveWatchStatusReport(watchStatus, restored: false).observation?.snapshot == watchStatus)

        // Warm chunkOrderCache before upgrading chunk0.
        _ = try await store.applyMacRemoteTranscriptDelta(sessionID: sessionID, upsertedSpans: [], deletedSpanIDs: [], resetExisting: false, macGeneration: 1, macVersion: 3)

        // 2. Upgrade chunk0 via direct chunk -> shifted wall-clock span remapped (320 -> 480), old epoch min_chunk_rowid updated to chunk1, zero double-count.
        let r0 = try await store.receiveDirectChunk(envelope: env0, audioData: fixture.audio, receiverDeviceID: fixture.deviceID, libraryInstanceID: store.libraryInstanceID)
        #expect(r0.matches(env0))
        let chunk1RowID = try #require(try await store.database.rows("SELECT rowid FROM chunks WHERE id=?", [.text(chunk1ID.uuidString)]).first?.integer(0))
        #expect(try await store.database.rows("SELECT min_chunk_rowid FROM epochs WHERE id=?", [.text(oldSyntheticEpochID)]).first?.integer(0) == chunk1RowID)
        let docAfter0 = try await store.readTranscript(sessionID: sessionID)
        let remapped0 = try #require(docAfter0.spans.first(where: { $0.id == span0ID }))
        #expect(remapped0.frames.start == 480 && remapped0.frames.count == 1280)
        #expect(!(try await store.searchTranscripts(query: "坐标偏移").isEmpty))
        let day = TimelineDay(baseDate.addingTimeInterval(Double(tz)), calendar: TimelineDay.calendar)
        let midTimeline = try await store.timelineDay(day)
        #expect(Set(midTimeline.flatMap(\.sources).map(\.epochID)) == Set([realEpochID, try #require(UUID(uuidString: oldSyntheticEpochID))]))
        let midText = midTimeline.flatMap(\.paragraphs).map(\.text).joined(separator: "\n")
        #expect(midText.components(separatedBy: "第一段坐标偏移转写").count == 2 && midText.contains("第二段合成纪元转写"))

        // 2b. Partial-upgrade file projection & recovery must NOT throw ArchiveError.invalidQuery on remaining placeholder chunk1,
        //     and already-upgraded real chunk0 must reject conflicting re-uploads cleanly.
        try await store.projectPendingDocuments(sessionID: sessionID)
        let mdURL = try await store.transcriptFileURL(sessionID: sessionID, markdown: true)
        try FileManager.default.removeItem(at: mdURL)
        let midIssue = try #require(try await store.inspectRecordingFiles(sessionID: sessionID).issue)
        _ = try await store.resolveRecordingFiles(midIssue, choosing: .restoreDatabase)
        #expect(FileManager.default.fileExists(atPath: mdURL.path))
        let conflictingEnv0 = try makeEnv(chunkID: chunk0ID, start: 320, seq: 0, offset: 0.2)
        await #expect(throws: ArchiveError.conflictingChunk(chunk0ID)) {
            _ = try await store.commitReceivedChunk(try fixture.deliver(conflictingEnv0, to: store))
        }

        // 3. Upgrade last placeholder chunk1 via commitReceivedChunk + new chunk2 via AudioBlock + epoch end:
        //    zero FK error on speaker_feedback_anchors, empty old epoch inert, chunk1+chunk2 queued for Mac (chunk0 stays uploaded).
        guard case .accepted(let r1) = try await store.commitReceivedChunk(try fixture.deliver(env1, to: store)) else {
            Issue.record("Expected placeholder chunk1 upgrade to succeed"); return
        }
        #expect(r1.matches(env1))
        let blockReply = try await store.receiveAudioBlock(try AudioBlock(receiverDeviceID: fixture.deviceID, libraryInstanceID: store.libraryInstanceID, envelope: env2, offset: 0, payload: fixture.audio))
        #expect(blockReply.receipt?.matches(env2) == true)
        try await store.receiveEpochEnd(CaptureEpochEnded(sessionID: sessionID, epochID: realEpochID, sourceDeviceID: watchID, endFrame: 163_360, reason: .stopped))

        #expect(try await store.database.rows("SELECT COUNT(*) FROM speaker_feedback_anchors WHERE id=?", [.text(anchorID)]).first?.integer(0) == 1)
        let inertEpoch = try await store.database.rows("SELECT min_chunk_rowid, wall_clock_anchor FROM epochs WHERE id=?", [.text(oldSyntheticEpochID)]).first
        #expect(inertEpoch?.integer(0) == nil && inertEpoch?.double(1) == nil)
        #expect(Set(try await store.pendingMacAudioUploads(limit: 16).map(\.chunkID)) == [chunk1ID, chunk2ID])
        #expect(Set(try await store.timelineDay(day).flatMap(\.sources).map(\.epochID)) == [realEpochID])

        // 4. Negative security control: foreign Watch B is strictly rejected on chunk, status, and reconcile.
        let foreignEnv = try makeEnv(chunkID: UUID(), source: foreignWatchID, epoch: UUID(), start: 0, seq: 3, offset: 12.0)
        await #expect(throws: ArchiveError.self) { _ = try await store.commitReceivedChunk(try fixture.deliver(foreignEnv, to: store)) }
        let foreignStatus = try StatusSnapshot(
            sourceDeviceID: foreignWatchID, sourceBuild: "194", sourceStoreInstanceID: UUID(), revision: 1, sampledAt: baseDate.addingTimeInterval(12),
            payload: .watch(WatchCaptureStatus(receiverLibraryInstanceID: store.libraryInstanceID, sessionID: sessionID, epochID: nil,
                                               activity: .idle, capturedDuration: 0, sealedDuration: 0, pendingChunkCount: 0, pendingBytes: 0))
        )
        await #expect(throws: ArchiveStatusError.sourceMismatch) { _ = try await store.receiveWatchStatusReport(foreignStatus, restored: false) }
        let foreignRec = try await store.receiveReconcileRequest(try ReconcileRequest(
            sourceDeviceID: foreignWatchID, receiverDeviceID: fixture.deviceID, libraryInstanceID: store.libraryInstanceID,
            items: [ReconcileChunkIdentity(envelope: foreignEnv)]
        ))
        #expect(foreignRec.results.first?.state == .conflict)
    }
}
