import Foundation
import Testing
import MoMoContracts
@testable import MoMoRecording

struct ChunkEnergyAndPriorityTests {
    @Test func energyTrackerSeparatesSilenceFromShortCrispWordsAndSoftSpeech() {
        // 1. Pure zeros -> likely silent
        var zeroTracker = ChunkEnergyTracker()
        for _ in 0..<16_000 { zeroTracker.accumulate(0) }
        let zeroActivity = zeroTracker.finalize()
        #expect(zeroActivity?.likelySilent == true)
        #expect(zeroActivity?.activeMs == 0)
        #expect(zeroActivity?.peakFrameDbfs == -120.0)

        // 2. Quiet overnight room floor (~ -56 dBFS) -> likely silent
        var floorTracker = ChunkEnergyTracker()
        let floorAmp: Float = 0.0015 // rms ~ -56.5 dBFS
        for i in 0..<16_000 {
            let s = sin(Float(i) * 2 * .pi * 120 / 16_000) * floorAmp
            floorTracker.accumulate(s)
        }
        let floorActivity = floorTracker.finalize()
        #expect(floorActivity?.likelySilent == true)
        #expect(floorActivity?.activeMs == 0)

        // 3. Single brief quiet rustle (40 ms at -47 dBFS) -> likely silent
        var rustleTracker = ChunkEnergyTracker()
        let rustleAmp: Float = 0.0063 // rms ~ -47 dBFS
        for i in 0..<16_000 {
            let s: Float = i < 640 ? sin(Float(i) * 2 * .pi * 300 / 16_000) * rustleAmp : 0
            rustleTracker.accumulate(s)
        }
        let rustleActivity = rustleTracker.finalize()
        #expect(rustleActivity?.likelySilent == true)
        #expect(rustleActivity?.activeMs == 40)

        // 4. Crisp short single-word utterance (80 ms at -32 dBFS) -> MUST stay in speech lane!
        var crispWordTracker = ChunkEnergyTracker()
        let crispAmp: Float = 0.035 // rms ~ -32 dBFS (> -44 dBFS ceiling)
        for i in 0..<16_000 {
            let s: Float = i < 1_280 ? sin(Float(i) * 2 * .pi * 440 / 16_000) * crispAmp : 0
            crispWordTracker.accumulate(s)
        }
        let crispActivity = crispWordTracker.finalize()
        #expect(crispActivity?.likelySilent == false, "Brief crisp speech (> -44 dBFS) must not be demoted to silent lane")
        #expect((crispActivity?.peakFrameDbfs ?? -120) > -40.0)

        // 5. Soft sustained whisper (240 ms at -47 dBFS) -> MUST stay in speech lane!
        var whisperTracker = ChunkEnergyTracker()
        for i in 0..<16_000 {
            let s: Float = i < 3_840 ? sin(Float(i) * 2 * .pi * 440 / 16_000) * rustleAmp : 0
            whisperTracker.accumulate(s)
        }
        let whisperActivity = whisperTracker.finalize()
        #expect(whisperActivity?.likelySilent == false, "Sustained soft speech (>=120 ms above -50 dBFS) must stay in speech lane")
        #expect((whisperActivity?.activeMs ?? 0) >= 200)

        // 6. Edge cases: empty -> nil; NaN/Inf -> treated as 0; clamped >1.0/-1.0 -> 0.0 dBFS; partial frames
        var emptyTracker = ChunkEnergyTracker()
        #expect(emptyTracker.finalize() == nil)

        var nonFiniteTracker = ChunkEnergyTracker()
        for _ in 0..<320 { nonFiniteTracker.accumulate(.nan) }
        for _ in 0..<320 { nonFiniteTracker.accumulate(.infinity) }
        for _ in 0..<320 { nonFiniteTracker.accumulate(-.infinity) }
        let nonFinite = nonFiniteTracker.finalize()
        #expect(nonFinite?.likelySilent == true)
        #expect(nonFinite?.peakFrameDbfs == -120.0)

        var clippedTracker = ChunkEnergyTracker()
        for _ in 0..<320 { clippedTracker.accumulate(5.0) }
        for _ in 0..<320 { clippedTracker.accumulate(-5.0) }
        let clipped = clippedTracker.finalize()
        #expect(clipped?.likelySilent == false)
        #expect(clipped?.peakFrameDbfs == 0.0)

        // Trailing partial frame (<80 samples ignored after a full silent frame; >=80 samples evaluated).
        var shortTail = ChunkEnergyTracker()
        for _ in 0..<320 { shortTail.accumulate(0) }
        for _ in 0..<40 { shortTail.accumulate(0.5) }
        #expect(shortTail.finalize()?.likelySilent == true)

        var longTail = ChunkEnergyTracker()
        for _ in 0..<320 { longTail.accumulate(0) }
        for _ in 0..<100 { longTail.accumulate(0.5) }
        #expect(longTail.finalize()?.likelySilent == false)

        // Single ultra-short clip (<80 samples total, 0 full frames) still evaluates.
        var tinyClip = ChunkEnergyTracker()
        for _ in 0..<40 { tinyClip.accumulate(0.5) }
        #expect(tinyClip.finalize()?.likelySilent == false)
    }

    @available(macOS 15, iOS 18, watchOS 10, tvOS 18, *)
    @Test func pcmCrashRecoveryPreservesCaptureTimeSilenceClassification() async throws {
        let fixture = try RecordingFixture()
        defer { fixture.clean() }
        let store = try fixture.store()
        let spoolRoot = fixture.root.appendingPathComponent("spool", isDirectory: true)
        let sessionID = UUID()
        let epochID = UUID()
        let epochDir = spoolRoot.appendingPathComponent(sessionID.uuidString).appendingPathComponent(epochID.uuidString)
        try FileManager.default.createDirectory(at: epochDir, withIntermediateDirectories: true)

        // Stage two interrupted drafts with raw .pcm files and missing .m4a containers:
        // chunk 0 = silence, chunk 1 = speech tone.
        let silentID = UUID()
        let speechID = UUID()
        for (idx, cid, amp) in [(0, silentID, Float(0.0)), (1, speechID, Float(0.15))] {
            let audioURL = epochDir.appendingPathComponent("\(cid.uuidString).m4a")
            let draft = CaptureDraft(
                version: 1, sessionID: sessionID, epochID: epochID, chunkID: cid,
                sourceDeviceID: fixture.envelope.manifest.sourceDeviceID, sourceBuild: "recover-test",
                sourceKind: .watch, sequence: Int64(idx), startFrame: Int64(idx * 16_000),
                maximumFrames: 16_000, sampleRate: 16_000,
                wallClockAnchor: Date(timeIntervalSince1970: 1_798_000_000), timezoneOffset: 28_800
            )
            try SealedCaptureSpool.preserveDraft(draft, audio: audioURL)
            // Simulate an unclosed/truncated .m4a left behind by a mid-chunk crash alongside the raw .pcm journal.
            try Data("unclosed".utf8).write(to: audioURL)
            var pcmData = Data(capacity: 16_000 * 2)
            for i in 0..<16_000 {
                let f = amp > 0 ? sin(Float(i) * 2 * .pi * 440 / 16_000) * amp : 0
                var sample = Int16((f * 32_767.0).rounded()).littleEndian
                withUnsafeBytes(of: &sample) { pcmData.append(contentsOf: $0) }
            }
            try pcmData.write(to: SealedCaptureSpool.pcmURL(for: audioURL))
        }

        let recovery = try await CaptureSpool.recover(directory: spoolRoot, store: store)
        #expect(Set(recovery.recovered) == [silentID, speechID])
        let recoveredSilent = try #require(await store.chunk(id: silentID))
        let recoveredSpeech = try #require(await store.chunk(id: speechID))
        #expect(recoveredSilent.envelope.manifest.isLikelySilent == true)
        #expect(recoveredSpeech.envelope.manifest.isLikelySilent == false)
    }

    @available(macOS 15, iOS 18, watchOS 10, tvOS 18, *)
    @Test func aacSegmentWriterTagsSilentAndSpeechChunksEndToEnd() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoEnergyAAC-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let writer = try AACSegmentWriter(
            directory: root,
            sessionID: UUID(),
            epochID: UUID(),
            sourceDeviceID: UUID(),
            sourceBuild: "energy-test",
            sourceKind: .watch,
            inputSampleRate: 16_000,
            targetSeconds: 1.0,
            wallClockAnchor: Date(timeIntervalSince1970: 1_798_000_000),
            timezoneOffset: 28_800
        )

        // Chunk 0: 1 second of pure silence (in 4,000-sample batches)
        var chunks: [EncodedChunk] = []
        let silentBatch = [Float](repeating: 0, count: 4_000)
        for _ in 0..<4 {
            chunks.append(contentsOf: try writer.append(silentBatch))
        }
        // Chunk 1: 1 second of speech-level 440 Hz tone (-20 dBFS)
        var speechBatch = [Float](repeating: 0, count: 4_000)
        for i in 0..<4_000 {
            speechBatch[i] = sin(Float(i) * 2 * .pi * 440 / 16_000) * 0.14
        }
        for _ in 0..<4 {
            chunks.append(contentsOf: try writer.append(speechBatch))
        }
        chunks.append(contentsOf: try writer.finish())

        #expect(chunks.count == 2)
        let silentManifest = chunks[0].envelope.manifest
        let speechManifest = chunks[1].envelope.manifest
        #expect(silentManifest.audioActivity != nil)
        #expect(silentManifest.isLikelySilent == true)
        #expect(speechManifest.audioActivity != nil)
        #expect(speechManifest.isLikelySilent == false)
        #expect((speechManifest.audioActivity?.activeMs ?? 0) >= 900)
    }

    @Test func chunkManifestOmitsNilAudioActivityForLegacyCompatibility() throws {
        let legacy = try ChunkManifest(
            sessionID: UUID(), epochID: UUID(), sourceDeviceID: UUID(),
            sourceBuild: "legacy-build", sequence: 0, frames: FrameRange(start: 0, count: 16_000),
            timebaseHz: 16_000, wallClockAnchor: Date(timeIntervalSince1970: 1_798_000_000),
            timezoneOffset: 28_800, codec: .aac, sampleRate: 16_000, channels: 1,
            decodedFrameCount: 16_000, byteCount: 2048, audioSHA256: String(repeating: "a", count: 64)
        )
        let encoded = try WireJSON.encode(legacy)
        let jsonString = try #require(String(data: encoded, encoding: .utf8))
        #expect(!jsonString.contains("audioActivity"), "Nil audioActivity must be omitted for wire-hash compatibility")
        let decoded = try WireJSON.decode(ChunkManifest.self, from: encoded)
        #expect(decoded.audioActivity == nil)
        #expect(decoded.isLikelySilent == false, "Legacy chunks without audioActivity must default to speech lane")
    }

    @Test func watchRecordingStoreSeparatesPrioritiesWithCoveringIndexAndZeroTempSort() async throws {
        let fixture = try RecordingFixture()
        defer { fixture.clean() }
        let store = try fixture.store()
        let base = fixture.envelope.manifest

        var speechIDs: [UUID] = []
        var silentIDs: [UUID] = []
        for idx in 0..<12 {
            let isSilent = idx % 3 != 0 // 4 speech (0,3,6,9), 8 silent (1,2,4,5,7,8,10,11)
            let cid = UUID()
            if isSilent { silentIDs.append(cid) } else { speechIDs.append(cid) }
            let activity = ChunkAudioActivity(
                peakFrameDbfs: isSilent ? -60.0 : -22.0,
                activeMs: isSilent ? 0 : 12_000,
                likelySilent: isSilent
            )
            let manifest = try ChunkManifest(
                sessionID: base.sessionID,
                epochID: base.epochID,
                chunkID: cid,
                sourceDeviceID: base.sourceDeviceID,
                sourceBuild: "priority-test",
                sequence: Int64(idx),
                frames: FrameRange(start: Int64(idx * 160), count: 160),
                timebaseHz: base.timebaseHz,
                wallClockAnchor: base.wallClockAnchor,
                timezoneOffset: base.timezoneOffset,
                codec: base.codec,
                sampleRate: base.sampleRate,
                channels: base.channels,
                decodedFrameCount: 160,
                byteCount: base.byteCount,
                audioSHA256: base.audioSHA256,
                sealedAt: Date(timeIntervalSince1970: 1_798_000_000 + Double(idx * 60)),
                sourceKind: .watch,
                audioActivity: activity
            )
            _ = try await store.sealChunk(audioAt: fixture.source, envelope: ManifestEnvelope(manifest: manifest))
        }

        let speechNewest = try await store.prioritizedPendingChunkPage(priority: 0, newestFirst: true, limit: 16)
        #expect(speechNewest.map(\.chunk.envelope.manifest.chunkID) == speechIDs.reversed())

        let speechOldest = try await store.prioritizedPendingChunkPage(priority: 0, newestFirst: false, limit: 16)
        #expect(speechOldest.map(\.chunk.envelope.manifest.chunkID) == speechIDs)

        // Pagination via `cursor:` returns disjoint slices.
        let speechPage1 = try await store.prioritizedPendingChunkPage(priority: 0, newestFirst: true, limit: 2)
        let speechPage2 = try await store.prioritizedPendingChunkPage(
            priority: 0, cursor: speechPage1.last?.sequence, newestFirst: true, limit: 2
        )
        #expect((speechPage1 + speechPage2).map(\.chunk.envelope.manifest.chunkID) == speechIDs.reversed())

        let silentNewest = try await store.prioritizedPendingChunkPage(priority: 1, newestFirst: true, limit: 16)
        #expect(silentNewest.map(\.chunk.envelope.manifest.chunkID) == silentIDs.reversed())

        // Verify EXPLAIN QUERY PLAN uses idx_chunks_state_priority with ZERO temp B-tree sort!
        let db = try RecordingDatabase(url: fixture.root.appendingPathComponent("watch/recording.sqlite"))
        for (label, sql) in [
            ("newestFirst", """
                EXPLAIN QUERY PLAN
                SELECT rowid,envelope FROM chunks INDEXED BY idx_chunks_state_priority
                WHERE speech_priority=0 AND rowid<=1000
                  AND state='ready' AND id NOT IN (SELECT chunk_id FROM reconciliation_file_actions)
                ORDER BY rowid DESC LIMIT 16
                """),
            ("oldestFirst", """
                EXPLAIN QUERY PLAN
                SELECT rowid,envelope FROM chunks INDEXED BY idx_chunks_state_priority
                WHERE speech_priority=0 AND rowid>0 AND rowid<=1000
                  AND state='ready' AND id NOT IN (SELECT chunk_id FROM reconciliation_file_actions)
                ORDER BY rowid ASC LIMIT 16
                """),
        ] {
            let plan = try db.rows(sql) { RecordingDatabase.text($0, 3) }.joined(separator: "\n")
            #expect(plan.contains("idx_chunks_state_priority"), "\(label) must use idx_chunks_state_priority: \(plan)")
            #expect(!plan.contains("TEMP B-TREE"), "\(label) must not incur TEMP B-TREE sort: \(plan)")
            #expect(!plan.contains("SCAN chunks"), "\(label) must not full-scan chunks: \(plan)")
        }
    }
}
