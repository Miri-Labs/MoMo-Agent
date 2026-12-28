import Foundation
import Testing
import MoMoContracts
@testable import MoMoArchive

struct TimelineExportTests {
    // Natural midnight in the recording timezone.
    private let boundary = ISO8601DateFormatter().date(from: "2026-10-19T16:00:00Z")!

    @Test func dayMatchesRecordingLocalDateAndIncludesMarksWithoutNeedingCaptureEndOrAudio() async throws {
        let f = try Fixture(); defer { f.remove() }
        let store = try f.store()
        let old = try await receive(f, store: store, at: boundary.addingTimeInterval(-60), text: "昨天的文字")
        _ = try await receive(f, store: store, at: boundary, text: "今天的文字 <script> & **原样**")
        let manifest = old.manifest
        try await store.receiveMark(CaptureMark(sessionID: manifest.sessionID, epochID: manifest.epochID,
            sourceDeviceID: manifest.sourceDeviceID, sourceFrame: 800))
        for receipt in try await store.pendingReceipts() { try await store.applyReceipt(ReceiptApplied(receipt: receipt)) }
        _ = try await store.expireAudio(olderThan: .distantFuture, replayFloors: [manifest.epochID: 1600])
        let day = TimelineDay(boundary.addingTimeInterval(-1 + 28_800), calendar: TimelineDay.calendar)
        let artifact = try await store.prepareTimelineExport(scope: .day(day))
        #expect(artifact.fileURLs.count == 1)
        #expect(artifact.fileURLs[0].lastPathComponent == "2026-10-19.md")
        let markdown = try String(contentsOf: artifact.fileURLs[0], encoding: .utf8)
        #expect(markdown.contains("昨天的文字"))
        #expect(!markdown.contains("今天的文字"))
        #expect(markdown.contains("⚑"))
        #expect(markdown.contains("2026-10-19 23:59:00 +08:00"))
        try await store.validateExportSource(artifact)
        try await store.removeExport(artifact)
        #expect(!FileManager.default.fileExists(atPath: artifact.fileURLs[0].path))
    }

    @Test func intervalCrossesMidnightSortsAndExcludesBothOutsideBoundaries() async throws {
        let f = try Fixture(); defer { f.remove() }
        let store = try f.store()
        let start = boundary.addingTimeInterval(-60), end = boundary.addingTimeInterval(60)
        _ = try await receive(f, store: store, at: end, text: "不包含结束边界")
        _ = try await receive(f, store: store, at: boundary, text: "第二段 <html> & **原样**")
        _ = try await receive(f, store: store, at: start.addingTimeInterval(-1), text: "不包含开始之前")
        _ = try await receive(f, store: store, at: start, text: "第一段")
        let artifact = try await store.prepareTimelineExport(scope: .interval(DateInterval(start: start, end: end)))
        let markdown = try String(contentsOf: artifact.fileURLs[0], encoding: .utf8)
        #expect(markdown.contains("第一段") && markdown.contains("第二段"))
        #expect(!markdown.contains("不包含"))
        #expect(try #require(markdown.range(of: "第一段")).lowerBound < #require(markdown.range(of: "第二段")).lowerBound)
        #expect(markdown.contains("&lt;html&gt; &amp; \\*\\*原样\\*\\*"))
        #expect(artifact.fileURLs[0].pathExtension == "md")
        try await store.removeExport(artifact)
    }

    @Test func emptyRangeCreatesNoFileAndSourceRevisionOrDeletionRejectsSharing() async throws {
        let f = try Fixture(); defer { f.remove() }
        let store = try f.store()
        let scope = TimelineExportScope.day(TimelineDay(boundary.addingTimeInterval(28_800), calendar: TimelineDay.calendar))
        await #expect(throws: ArchiveExportError.noTranscriptInRange) { try await store.prepareTimelineExport(scope: scope) }
        let received = try await receive(f, store: store, at: boundary, text: "原来的安排")
        let artifact = try await store.prepareTimelineExport(scope: scope)
        let span = received.document.spans[0]
        _ = try await store.reviseTranscript(sessionID: received.manifest.sessionID, expectedVersion: received.document.version,
            spans: [TranscriptSpan(id: span.id, chunkID: span.chunkID, frames: span.frames, text: "更正后的安排")])
        await #expect(throws: ArchiveExportError.sourceChanged) { try await store.validateExportSource(artifact) }
        let revised = try await store.prepareTimelineExport(scope: scope)
        _ = try await store.deleteSession(id: received.manifest.sessionID)
        await #expect(throws: ArchiveExportError.sourceChanged) { try await store.validateExportSource(revised) }
        try await store.removeExport(artifact)
        try await store.removeExport(revised)
        #expect(try await store.storageUsage(modelDirectory: nil).temporaryBytes == 0)
    }

    @Test func invalidIntervalIsRejected() async throws {
        let f = try Fixture(); defer { f.remove() }
        let store = try f.store()
        await #expect(throws: ArchiveError.invalidQuery) {
            try await store.prepareTimelineExport(scope: .interval(DateInterval(start: boundary, duration: 0)))
        }
    }

    @Test func windowScopeExportsOnlySelectedWindowWithSummaryAndValidatesSource() async throws {
        let f = try Fixture(); defer { f.remove() }
        let store = try f.store()
        let firstTime = boundary.addingTimeInterval(3600) // 01:00 +08:00
        let secondTime = boundary.addingTimeInterval(7200) // 02:00 +08:00 (distinct window)
        _ = try await receive(f, store: store, at: firstTime, text: "第一场对话内容")
        let second = try await receive(f, store: store, at: secondTime, text: "第二场对话 **原样**")
        let day = TimelineDay(firstTime.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day)
        #expect(windows.count == 2)
        let targetWindow = try #require(windows.first { window in
            window.paragraphs.contains { $0.source.sessionID == second.manifest.sessionID }
        })

        let artifact = try await store.prepareTimelineExport(
            scope: .window(targetWindow, summary: "访谈总结\n\n### 要点\n- 确认本周测试")
        )
        #expect(artifact.fileURLs.count == 1)
        #expect(artifact.fileURLs[0].lastPathComponent == "2026-10-20_02-00_02-00.md")
        let markdown = try String(contentsOf: artifact.fileURLs[0], encoding: .utf8)
        #expect(markdown.contains("# 2026-10-20 02:00–02:00 +08:00"))
        #expect(markdown.contains("### 要点\n- 确认本周测试"))
        #expect(markdown.contains("### 2026-10-20 02:00:00 +08:00"))
        #expect(markdown.contains("第二场对话 \\*\\*原样\\*\\*"))
        #expect(!markdown.contains("第一场对话内容"))
        try await store.validateExportSource(artifact)

        let span = second.document.spans[0]
        _ = try await store.reviseTranscript(
            sessionID: second.manifest.sessionID,
            expectedVersion: second.document.version,
            spans: [TranscriptSpan(id: span.id, chunkID: span.chunkID, frames: span.frames, text: "更正后的对话")]
        )
        await #expect(throws: ArchiveExportError.sourceChanged) {
            try await store.validateExportSource(artifact)
        }
        try await store.removeExport(artifact)
        #expect(try await store.storageUsage(modelDirectory: nil).temporaryBytes == 0)
    }

    @Test func windowScopeWithoutSummaryCrossMidnightAndInvalidBounds() async throws {
        let f = try Fixture(); defer { f.remove() }
        let store = try f.store()
        let lateNight = boundary.addingTimeInterval(-300) // 2026-10-19 23:55 +08:00
        _ = try await receive(f, store: store, at: lateNight, text: "跨午夜讨论")
        let day = TimelineDay(lateNight.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let baseWindow = try #require(try await store.timelineDay(day).first)
        func copy(_ window: TimelineWindow, end: Date? = nil, paragraphs: [TimelineParagraph]? = nil) -> TimelineWindow {
            TimelineWindow(
                id: window.id,
                end: end ?? window.end,
                sources: window.sources,
                paragraphs: paragraphs ?? window.paragraphs,
                state: window.state,
                isFinal: window.isFinal,
                isMarked: window.isMarked,
                unavailableAudio: window.unavailableAudio,
                revision: window.revision,
                configurationFingerprint: window.configurationFingerprint,
                speechIntervals: window.speechIntervals
            )
        }

        let crossMidnightWindow = copy(baseWindow, end: boundary.addingTimeInterval(600)) // 2026-10-20 00:10 +08:00
        let artifact = try await store.prepareTimelineExport(scope: .window(crossMidnightWindow, summary: "   \n  "))
        #expect(artifact.fileURLs[0].lastPathComponent == "2026-10-19_23-55_2026-10-20_00-10.md")
        let markdown = try String(contentsOf: artifact.fileURLs[0], encoding: .utf8)
        #expect(markdown.contains("# 2026-10-19 23:55 – 2026-10-20 00:10 +08:00"))
        #expect(markdown.contains("## 2026-10-19 23:55:00 +08:00"))
        #expect(markdown.contains("跨午夜讨论"))
        try await store.removeExport(artifact)

        let reversedBounds = copy(baseWindow, end: baseWindow.id.start.addingTimeInterval(-600))
        let clamped = try await store.prepareTimelineExport(scope: .window(reversedBounds))
        #expect(clamped.fileURLs[0].lastPathComponent == "2026-10-19_23-55_23-55.md")
        let clampedMarkdown = try String(contentsOf: clamped.fileURLs[0], encoding: .utf8)
        #expect(clampedMarkdown.contains("# 2026-10-19 23:55–23:55 +08:00"))
        try await store.removeExport(clamped)

        let nonFiniteBounds = copy(baseWindow, end: Date(timeIntervalSince1970: .nan))
        await #expect(throws: ArchiveError.invalidQuery) {
            try await store.prepareTimelineExport(scope: .window(nonFiniteBounds))
        }

        let emptyWindow = copy(baseWindow, paragraphs: [])
        await #expect(throws: ArchiveExportError.noTranscriptInRange) {
            try await store.prepareTimelineExport(scope: .window(emptyWindow, summary: "不应在无正文时导出"))
        }
        #expect(try await store.storageUsage(modelDirectory: nil).temporaryBytes == 0)
    }

    private func receive(_ f: Fixture, store: ArchiveStore, at date: Date, text: String) async throws
        -> (manifest: ChunkManifest, document: TranscriptDocument) {
        let manifest = try ChunkManifest(sessionID: UUID(), epochID: UUID(), chunkID: UUID(), sourceDeviceID: f.deviceID,
            sourceBuild: "timeline-export-test", sequence: 0, frames: FrameRange(start: 0, count: 1600), timebaseHz: 16000,
            wallClockAnchor: date, timezoneOffset: 28800, codec: .pcmInt16, sampleRate: 16000, channels: 1,
            decodedFrameCount: 1600, byteCount: Int64(f.audio.count), audioSHA256: ContentHash.sha256(f.audio),
            sealedAt: date.addingTimeInterval(1), sourceKind: .fixture)
        _ = try await store.commitReceivedChunk(f.deliver(ManifestEnvelope(manifest: manifest), to: store))
        let ticket = try #require(await store.claimAnalysisJob(configurationHash: "timeline-export-test"))
        let document = try await store.commitTranscript(ticket: ticket,
            spans: [TranscriptSpan(chunkID: manifest.chunkID, frames: manifest.frames, text: text)])
        return (manifest, document)
    }
}
