import Foundation
import Testing
import MoMoContracts
@testable import MoMoArchive

struct TimelineTests {
    private let anchor = Date(timeIntervalSince1970: 1_792_023_000)

    @Test func punctuationOnlyResultsAreOmittedButOriginalAudioAndPendingStateRemain() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        try await add(fixture, store: store, at: anchor, text: "……。 \n")
        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let window = try #require(await store.timelineDay(day).first)
        #expect(window.omitsPunctuationOnlyResult)
        #expect(window.text.isEmpty)
        #expect(window.references.isEmpty)
        #expect(window.paragraphs.isEmpty)
        #expect(try await store.readTranscript(sessionID: window.sources[0].sessionID).spans.isEmpty)
        #expect(try await store.playbackTimelines(sources: window.sources).first?.parts.first?.audioAvailable == true)
        try await add(fixture, store: store, at: anchor.addingTimeInterval(1), text: "", finish: false)
        let pending = try #require(await store.timelineDay(day).first)
        #expect(!pending.omitsPunctuationOnlyResult)
        let job = try #require(await store.claimAnalysisJob(configurationHash: "timeline"))
        _ = try await store.commitTranscript(ticket: job, spans: [TranscriptSpan(chunkID: job.chunkID,
            frames: job.manifest.frames, text: "这段后来补齐的文字应正常展示，纯标点不进入预览或引用。")])
        let mixed = try #require(await store.timelineWindow(window.id))
        #expect(!mixed.omitsPunctuationOnlyResult)
        #expect(!mixed.text.contains("……"))
        #expect(mixed.references.count == 1)
        let paragraph = try #require(mixed.paragraphs.first)
        let blank = TimelineParagraph(source: paragraph.source, text: " \n\t", recordedAt: paragraph.recordedAt, audioAvailable: true)
        #expect(!blank.hasReadableText)
        let blankRecording = try await add(fixture, store: store, at: anchor.addingTimeInterval(3_600), text: " \n\t")
        #expect(try await store.readTranscript(sessionID: blankRecording.sessionID).spans.isEmpty)
    }

    @Test func existingPunctuationIsRevisedAwayOnceWithoutDeletingOriginalAudio() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let manifest = try await add(fixture, store: store, at: anchor, text: "原有文本")
        let old = try await store.readTranscript(sessionID: manifest.sessionID)
        let noise = TranscriptSpan(chunkID: manifest.chunkID, frames: manifest.frames, text: "。")
        let historical = TranscriptDocument(sessionID: old.sessionID, version: old.version + 1,
            generation: old.generation, spans: [noise], updatedAt: Date())
        try await store.storeDocument(historical)
        let reference = historical.source(for: noise)
        try await store.discardPunctuationOnlyTranscripts()
        try await store.projectPendingDocuments()
        let cleaned = try await store.readTranscript(sessionID: manifest.sessionID)
        #expect(cleaned.spans.isEmpty)
        #expect(cleaned.generation == old.generation + 1)
        await #expect(throws: ArchiveError.staleSource) { try await store.validateSources([reference]) }
        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let window = try #require(await store.timelineDay(day).first)
        #expect(window.omitsPunctuationOnlyResult)
        #expect(try await store.playbackTimelines(sources: window.sources).first?.parts.first?.audioAvailable == true)
        try await store.discardPunctuationOnlyTranscripts()
        #expect(try await store.readTranscript(sessionID: manifest.sessionID).version == cleaned.version)
    }

    @Test func groupsAllSessionsBeforeFilteringIncludingBeyondListPage() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        for _ in 0..<51 { try await add(fixture, store: store, at: anchor, text: "简短文字") }
        let windows = try await store.timelineDay(day)
        #expect(windows.count == 1)
        let window = try #require(windows.first)
        #expect(window.sources.count == 51)
        #expect(window.paragraphs.count == 51)
        #expect(!window.omitsPunctuationOnlyResult)
        #expect(window.state == .complete)
        #expect(window.isFinal)
        #expect(try await store.recordingsPage().items.count == 50)
    }

    @Test func halfHourDoesNotSplitAnActiveConversation() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let boundary = Date(timeIntervalSince1970: ceil(anchor.timeIntervalSince1970 / 1_800) * 1_800)
        try await add(fixture, store: store, at: boundary.addingTimeInterval(-0.05), text: "跨过半小时的一句完整转录，必须只保留一次，不能从中间截断。")
        let day = TimelineDay(boundary.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day)
        #expect(windows.count == 1)
        #expect(windows.flatMap(\.paragraphs).count == 1)
        #expect(windows.flatMap(\.sources).reduce(0) { $0 + $1.frames.count } == 1_600)
        let frozen = try await store.playbackTimelines(sources: windows.flatMap(\.sources))
        #expect(frozen.flatMap(\.parts).reduce(0) { $0 + $1.frames.count } == 1_600)
    }

    @Test func shortContentHasANormalTimeWindowAndPendingContentIsNeverHidden() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let received = try await add(fixture, store: store, at: anchor, text: "提醒", finish: false)
        let pending = try #require(await store.timelineDay(day).first)
        #expect(!pending.omitsPunctuationOnlyResult)
        #expect(pending.state == .waitingForTranscription)
        let ticket = try #require(await store.claimAnalysisJob(configurationHash: "timeline"))
        _ = try await store.commitTranscript(ticket: ticket, spans: [TranscriptSpan(chunkID: ticket.chunkID, frames: ticket.manifest.frames, text: "提醒")])
        let short = try #require(await store.timelineDay(day).first)
        #expect(!short.omitsPunctuationOnlyResult)
        #expect(short.id.start == anchor)
        #expect(!short.canSummarize)
        #expect(short.text == "提醒")
        #expect(try await store.playbackTimelines(sources: short.sources).first?.parts.first?.audioAvailable == true)
        #expect(try await store.timelineWindow(containing: short.references[0])?.id == short.id)
        _ = try await store.deleteSession(id: received.sessionID)
        await #expect(throws: ArchiveError.staleSource) { try await store.validateTimelineWindow(short) }
    }

    @Test func nearbySpeechCrossesTheOldBoundaryAndLongInactivityStartsANewNode() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let boundary = Date(timeIntervalSince1970: ceil(anchor.timeIntervalSince1970 / 1_800) * 1_800)
        let first = try await add(fixture, store: store, at: boundary.addingTimeInterval(-60), text: "前一段交谈的内容需要跟后面短暂间歇的交谈放在一起。")
        let second = try await add(fixture, store: store, at: boundary.addingTimeInterval(60), text: "这次停止之后继续录音，不应该因为越过半小时边界而拆开。")
        try await add(fixture, store: store, at: boundary.addingTimeInterval(660), text: "相隔十分钟后的说话应成为一个新的节点。")
        let date = TimelineDay(boundary.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(date)
        #expect(windows.count == 2)
        let combined = try #require(windows.last)
        #expect(Set(combined.sources.map(\.sessionID)) == Set([first.sessionID, second.sessionID]))
        #expect(combined.paragraphs.count == 2)
    }

    @Test func midnightConservesAudioFramesAndDoesNotDuplicateSentenceText() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let date = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let next = date.adding(days: 1)
        let boundary = next.startDate(calendar: TimelineDay.calendar).addingTimeInterval(-28_800)
        try await add(fixture, store: store, at: boundary.addingTimeInterval(-0.05), text: "跨午夜的一句原文只出现一次，原音保持连续。")
        let before = try await store.timelineDay(date), after = try await store.timelineDay(next)
        #expect(before.count == 1 && after.count == 1)
        #expect((before + after).flatMap(\.paragraphs).count == 1)
        #expect(after[0].paragraphs.isEmpty)
        #expect(before[0].paragraphs[0].audioSource?.frames.count == 1_600)
        #expect(before[0].sources[0].frames.end == after[0].sources[0].frames.start)
        #expect(before[0].sources[0].epochID == after[0].sources[0].epochID)
        let frames: Int64 = (before + after).flatMap(\.sources).reduce(0) { $0 + $1.frames.count }
        #expect(frames == 1_600)
        let playback = try await store.playbackTimelines(sources: (before + after).flatMap(\.sources))
        #expect(playback.flatMap(\.parts).reduce(0) { $0 + $1.frames.count } == 1_600)
    }

    @Test func sentenceCrossingEightDoesNotInventAnEmptyDaytimeRow() async throws {
        let f = try Fixture(); defer { f.remove() }
        let store = try f.store()
        let eight = ISO8601DateFormatter().date(from: "2026-11-16T00:00:00Z")!
        try await add(f, store: store, at: eight.addingTimeInterval(-0.05), text: "一句话跨过八点仍应完整。")
        let day = TimelineDay(eight.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day)
        #expect(windows.count == 1)
        #expect(windows.flatMap(\.paragraphs).count == 1)
        #expect(windows.flatMap(\.sources).reduce(0) { $0 + $1.frames.count } == 1600)
    }

    @Test func conversationFrom0759To0801KeepsDaytimeTextOutsideTheFold() async throws {
        let f = try Fixture(); defer { f.remove() }
        let store = try f.store()
        let eight = try #require(ISO8601DateFormatter().date(from: "2026-11-16T00:00:00Z"))
        try await add(f, store: store, at: eight.addingTimeInterval(-60), text: "七点五十九的原文")
        try await add(f, store: store, at: eight.addingTimeInterval(60), text: "八点零一的原文")
        let day = TimelineDay(eight.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let folded = try await store.timelineDay(day, earlyHour: 8)
        let all = try await store.timelineDay(day, earlyHour: 0)
        #expect(folded.count == 2)
        #expect(all.count == 1)
        let daytime = folded.filter { !TranscriptReadingBoundary.isEarly($0.id.start, offset: $0.id.timezoneOffset, hour: 8) }
        #expect(daytime.flatMap(\.paragraphs).map(\.text) == ["八点零一的原文"])
        #expect(Set(folded.flatMap(\.paragraphs).map(\.id)) == Set(all.flatMap(\.paragraphs).map(\.id)))
        #expect(folded.flatMap(\.sources).reduce(0) { $0 + $1.frames.count } == 3_200)
    }

    @Test func recordedTimezoneAndMidnightDetermineDayNotPhoneOrReceiptTime() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let utcDay = TimelineDay(anchor, calendar: TimelineDay.calendar)
        let dayStart = utcDay.startDate(calendar: TimelineDay.calendar)
        try await add(fixture, store: store, at: dayStart.addingTimeInterval(20 * 3_600), text: "第二天凌晨的内容")
        #expect(try await store.timelineDay(utcDay).isEmpty)
        let next = try await store.timelineDay(utcDay.adding(days: 1))
        #expect(next.count == 1)
        #expect(next[0].id.day == utcDay.adding(days: 1))
        #expect(try await store.earliestTimelineDay() == utcDay.adding(days: 1))
    }

    @Test func naturalDaysIgnoreLegacyStartHourAndSplitTheReadingBoundary() async throws {
        #expect(TimelineDay.defaultStartHour == 0)
        #expect(TimelineDay.currentStartHour == 0)
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        // 2026-11-04 23:30:00 +08:00 -> 2026-11-04 15:30:00Z
        let lateEvening = try #require(ISO8601DateFormatter().date(from: "2026-11-04T15:30:00Z"))
        // 2026-11-05 01:30:00 +08:00 -> 2026-11-04 17:30:00Z
        let afterMidnight = try #require(ISO8601DateFormatter().date(from: "2026-11-04T17:30:00Z"))
        // 2026-11-05 07:59:30 +08:00 -> 2026-11-04 23:59:30Z
        let beforeEightAM = try #require(ISO8601DateFormatter().date(from: "2026-11-04T23:59:30Z"))
        // 2026-11-05 08:00:00 +08:00 -> 2026-11-05 00:00:00Z
        let atEightAM = try #require(ISO8601DateFormatter().date(from: "2026-11-05T00:00:00Z"))

        try await add(fixture, store: store, at: lateEvening, text: "深夜十一点半的讨论")
        try await add(fixture, store: store, at: afterMidnight, text: "凌晨一点半继续的讨论")
        try await add(fixture, store: store, at: beforeEightAM, text: "早上七点五十九分的补充")
        try await add(fixture, store: store, at: atEightAM, text: "早上八点新一天的开始")

        let nov4 = TimelineDay(lateEvening.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let nov5 = nov4.adding(days: 1)
        #expect(nov4.year == 2026 && nov4.month == 11 && nov4.day == 4)
        #expect(nov5.year == 2026 && nov5.month == 11 && nov5.day == 5)
        #expect(TimelineDay(afterMidnight.addingTimeInterval(28_800), calendar: TimelineDay.calendar) == nov5)
        #expect(TimelineDay(beforeEightAM.addingTimeInterval(28_800), calendar: TimelineDay.calendar) == nov5)
        #expect(TimelineDay(atEightAM.addingTimeInterval(28_800), calendar: TimelineDay.calendar) == nov5)
        // Literal calendar picker date never shifts backward even at 00:00.
        #expect(TimelineDay(calendarDate: nov5.date(calendar: TimelineDay.calendar), calendar: TimelineDay.calendar) == nov5)
        // Old caller arguments cannot shift natural-day ownership.
        for legacyHour in [0, 8, 23] {
            #expect(TimelineDay(afterMidnight.addingTimeInterval(28_800), calendar: TimelineDay.calendar, startHour: legacyHour) == nov5)
            #expect(nov5.startDate(calendar: TimelineDay.calendar, startHour: legacyHour) == nov5.startDate(calendar: TimelineDay.calendar))
        }

        let nov4Windows = try await store.timelineDay(nov4)
        let nov5Windows = try await store.timelineDay(nov5)
        let nov4Texts = nov4Windows.flatMap(\.paragraphs).map(\.text)
        let nov5Texts = nov5Windows.flatMap(\.paragraphs).map(\.text)
        #expect(nov4Texts.contains("深夜十一点半的讨论"))
        #expect(!nov4Texts.contains("凌晨一点半继续的讨论"))
        #expect(!nov4Texts.contains("早上七点五十九分的补充"))
        #expect(!nov4Texts.contains("早上八点新一天的开始"))
        #expect(Set(nov5Texts) == Set(["凌晨一点半继续的讨论", "早上七点五十九分的补充", "早上八点新一天的开始"]))
        #expect(nov5Texts.count == 3)
        #expect(nov5Windows.count == 3)
        let unfolded = try await store.timelineDay(nov5, earlyHour: 0)
        #expect(unfolded.count == 2)
        #expect(Set(unfolded.flatMap(\.paragraphs).map(\.id)) == Set(nov5Windows.flatMap(\.paragraphs).map(\.id)))
        #expect(try await store.earliestTimelineDay() == nov4)
    }

    @Test func oldWindowRevisionIsRejectedAfterNewTextAndPlaybackChecksEachSession() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let first = try await add(fixture, store: store, at: anchor, text: "一段较长的转录正文用于验证时间线中的版本校验和来源归属。")
        let old = try #require(await store.timelineDay(day).first)
        let second = try await add(fixture, store: store, at: anchor.addingTimeInterval(1), text: "另一段内容")
        await #expect(throws: ArchiveError.staleSource) { try await store.validateTimelineWindow(old) }
        let window = try #require(await store.timelineDay(day).first)
        let playback = try await store.playbackTimelines(sources: window.sources)
        #expect(Set(playback.map(\.sessionID)) == Set([first.sessionID, second.sessionID]))
        _ = try await store.deleteSession(id: second.sessionID)
        let member = try #require(playback.first { $0.sessionID == second.sessionID })
        await #expect(throws: ArchiveError.sessionDeleted(second.sessionID)) { try await store.validatePlaybackTimeline(member) }
        #expect(try await store.timelineDay(day).first?.sources.count == 1)
    }

    @Test func unrelatedAppendDoesNotRegenerateEarlierWindowSummary() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let first = try await add(fixture, store: store, at: anchor, text: "第一段的正文保持不变，不应该因为同一录音在别的时间产生文字就重复总结。")
        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let original = try #require(await store.timelineDay(day).first)
        let next = try ChunkManifest(sessionID: first.sessionID, epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 1_600), timebaseHz: 16_000,
            wallClockAnchor: anchor.addingTimeInterval(3_600), timezoneOffset: 28_800, codec: .pcmInt16, sampleRate: 16_000,
            channels: 1, decodedFrameCount: 1_600, byteCount: Int64(fixture.audio.count), audioSHA256: ContentHash.sha256(fixture.audio), sourceKind: .fixture)
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: next), to: store))
        let ticket = try #require(await store.claimAnalysisJob(configurationHash: "timeline"))
        _ = try await store.commitTranscript(ticket: ticket, spans: [TranscriptSpan(chunkID: ticket.chunkID, frames: ticket.manifest.frames, text: "另一个时段的新内容。")])
        let refreshed = try #require(await store.timelineWindow(original.id))
        #expect(refreshed.revision == original.revision)
        #expect(refreshed.paragraphs.first?.source.transcriptVersion != original.paragraphs.first?.source.transcriptVersion)
        try await store.validateTimelineWindow(original)
    }

    private func makeWAV(frames: Int64) -> Data {
        var audio = Data(Fixture.audioData().prefix(44))
        var riffBytes = UInt32(frames * 2 + 36).littleEndian
        var pcmBytes = UInt32(frames * 2).littleEndian
        withUnsafeBytes(of: &riffBytes) { audio.replaceSubrange(4..<8, with: $0) }
        withUnsafeBytes(of: &pcmBytes) { audio.replaceSubrange(40..<44, with: $0) }
        audio.append(Data(repeating: 0, count: Int(frames * 2)))
        return audio
    }

    @Test func unreceivedAndUnfinishedBackfillNeverBridgesDistinctTranscribedConversations() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let sessionID = UUID()
        let epochID = UUID()
        let rate: Double = 16_000
        let minuteFrames: Int64 = 60 * 16_000
        let chunkAudio = makeWAV(frames: minuteFrames)
        let chunkSHA = ContentHash.sha256(chunkAudio)

        // Reproduces the exact Dec 23 symptom in one continuous Watch epoch:
        // - 0..60s (12:10): transcribed speech (morning/noon conversation)
        // - 60..2400s (12:11..12:50): mix of unreceived watch chunks & unfinished local chunks (backfill hole > 5m)
        // - 2460..2520s (12:51): newly transcribed live speech (afternoon meeting)
        let earlyChunk = try ChunkManifest(
            sessionID: sessionID, epochID: epochID, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: minuteFrames),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: minuteFrames,
            byteCount: Int64(chunkAudio.count), audioSHA256: chunkSHA, sourceKind: .fixture
        )
        let pendingBackfillChunk = try ChunkManifest(
            sessionID: sessionID, epochID: epochID, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 1, frames: FrameRange(start: minuteFrames, count: minuteFrames),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: minuteFrames,
            byteCount: Int64(chunkAudio.count), audioSHA256: chunkSHA, sourceKind: .fixture
        )
        // Sequence 2..40 are not yet received from Watch (`epoch.notReceived` gap of 39 minutes!).
        let liveChunk = try ChunkManifest(
            sessionID: sessionID, epochID: epochID, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 41, frames: FrameRange(start: 41 * minuteFrames, count: minuteFrames),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: minuteFrames,
            byteCount: Int64(chunkAudio.count), audioSHA256: chunkSHA, sourceKind: .fixture
        )
        for manifest in [earlyChunk, pendingBackfillChunk, liveChunk] {
            _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: manifest), to: store, audio: chunkAudio))
        }
        _ = try await store.markMacAudioChunksStatus([earlyChunk.chunkID: "done", liveChunk.chunkID: "done"])
        try await store.cacheMacRemoteTranscript(
            sessionID: sessionID,
            spans: [
                MacRemoteTranscriptSpanInput(id: UUID(), text: "十二点十分的午间简短沟通内容。", recordedAt: anchor.addingTimeInterval(5), endAt: anchor.addingTimeInterval(15), timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: UUID(), text: "下午最新一场核心会议的实时转录内容。", recordedAt: anchor.addingTimeInterval(41 * 60 + 5), endAt: anchor.addingTimeInterval(41 * 60 + 20), timezoneOffset: 28_800),
            ],
            macGeneration: 1,
            macVersion: 1
        )

        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day)
        // Must NOT glue 12:10 and 12:51 into a single window starting at 12:10!
        let transcribed = windows.filter { !$0.paragraphs.isEmpty }
        #expect(transcribed.count == 2)
        #expect(transcribed[0].id.start >= anchor.addingTimeInterval(41 * 60))
        #expect(transcribed[0].text.contains("下午最新一场核心会议"))
        #expect(transcribed[1].id.start < anchor.addingTimeInterval(60))
        #expect(transcribed[1].text.contains("十二点十分"))
        // The 40-minute unreceived/unfinished backfill hole remains tracked separately.
        let pendingOnly = windows.filter { $0.paragraphs.isEmpty }
        #expect(!pendingOnly.isEmpty)
        #expect(pendingOnly.allSatisfy { $0.state == .waitingForSync || $0.state == .waitingForTranscription })
    }

    @Test func macCanonicalEventWindowsOverrideBoundariesWithChaptersAndPreserveAudio() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let sessionID = UUID()
        let epochID = UUID()
        let rate: Double = 16_000
        let totalFrames: Int64 = 1200 * 16_000
        let audio = makeWAV(frames: totalFrames)
        let manifest = try ChunkManifest(
            sessionID: sessionID, epochID: epochID, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: totalFrames),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: totalFrames,
            byteCount: Int64(audio.count), audioSHA256: ContentHash.sha256(audio), sourceKind: .fixture
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: manifest), to: store, audio: audio))
        _ = try await store.markMacAudioChunksStatus([manifest.chunkID: "done"])

        let s1 = UUID(), s2 = UUID(), s3 = UUID()
        // s1 (0s) and s2 (450s) are 7.5m apart -> Mac merges them (same transit ride).
        // s2 (450s) and s3 (546s) are only 96s apart -> Mac splits them (transit -> office shift).
        try await store.cacheMacRemoteTranscript(
            sessionID: sessionID,
            spans: [
                MacRemoteTranscriptSpanInput(id: s1, text: "上车去公司路上前半段聊天。", recordedAt: anchor.addingTimeInterval(10), endAt: anchor.addingTimeInterval(20), timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: s2, text: "快到公司楼下了准备下车。", recordedAt: anchor.addingTimeInterval(450), endAt: anchor.addingTimeInterval(460), timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: s3, text: "进入办公室开始正式需求评审会议。", recordedAt: anchor.addingTimeInterval(546), endAt: anchor.addingTimeInterval(560), timezoneOffset: 28_800),
            ],
            macGeneration: 1,
            macVersion: 1
        )

        let revBefore = try await store.timelineReadRevision()
        let chapter = TimelineChapter(at: anchor.addingTimeInterval(546), title: "需求评审开场")
        try await store.replaceMacEventWindows(
            sessionID: sessionID,
            earlyHour: 8,
            windows: [
                MacEventWindowInput(
                    startAt: anchor.addingTimeInterval(10),
                    endAt: anchor.addingTimeInterval(460),
                    firstSpanID: s1,
                    lastSpanID: s2,
                    timezoneOffset: 28_800,
                    scene: "transit"
                ),
                MacEventWindowInput(
                    startAt: anchor.addingTimeInterval(546),
                    endAt: anchor.addingTimeInterval(560),
                    firstSpanID: s3,
                    lastSpanID: s3,
                    timezoneOffset: 28_800,
                    scene: "office",
                    chapters: [chapter]
                ),
            ]
        )
        let revAfter = try await store.timelineReadRevision()
        #expect(revAfter != revBefore, "Updating mac_event_windows must advance timelineReadRevision")

        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day, earlyHour: 8)
        #expect(windows.count == 2)
        // Sorted newest-first
        let officeWin = windows[0]
        let transitWin = windows[1]
        #expect(officeWin.scene == "office")
        #expect(officeWin.resolvedChapters == [chapter])
        #expect(officeWin.paragraphs.map(\.id) == [s3])
        #expect(transitWin.scene == "transit")
        #expect(transitWin.paragraphs.map(\.id) == [s1, s2])
        // Playback & source citations stay 100% valid
        try await store.validateSources(officeWin.references + transitWin.references)
        let playback = try await store.playbackTimelines(sources: officeWin.sources + transitWin.sources)
        #expect(!playback.isEmpty)
        #expect(playback.allSatisfy { $0.parts.allSatisfy(\.audioAvailable) })
    }

    @Test func degenerateFillerLoopIsSuppressedOnMacModeWhileKeepingRealShortSpeech() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let sessionID = UUID()
        let epochID = UUID()
        let rate: Double = 16_000
        let totalFrames: Int64 = 600 * 16_000
        let audio = makeWAV(frames: totalFrames)
        let manifest = try ChunkManifest(
            sessionID: sessionID, epochID: epochID, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: totalFrames),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: totalFrames,
            byteCount: Int64(audio.count), audioSHA256: ContentHash.sha256(audio), sourceKind: .fixture
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: manifest), to: store, audio: audio))
        _ = try await store.markMacAudioChunksStatus([manifest.chunkID: "done"])

        var spans: [MacRemoteTranscriptSpanInput] = (0..<10).map { i in
            MacRemoteTranscriptSpanInput(
                id: UUID(),
                text: "嗯",
                recordedAt: anchor.addingTimeInterval(Double(i * 2)),
                endAt: anchor.addingTimeInterval(Double(i * 2 + 1)),
                timezoneOffset: 28_800
            )
        }
        let realID = UUID()
        spans.append(MacRemoteTranscriptSpanInput(
            id: realID,
            text: "好",
            recordedAt: anchor.addingTimeInterval(400),
            endAt: anchor.addingTimeInterval(401),
            timezoneOffset: 28_800
        ))
        try await store.cacheMacRemoteTranscript(sessionID: sessionID, spans: spans, macGeneration: 1, macVersion: 1)

        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day)
        #expect(windows.count == 1)
        #expect(windows[0].paragraphs.map(\.id) == [realID])
        #expect(windows[0].text == "好")
    }

    @Test func watchMarkAndShortSpeechInsidePendingBackfillChunkNeverDuplicateOrOverlap() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let sessionID = UUID()
        let epochID = UUID()
        let rate: Double = 16_000
        let totalFrames: Int64 = 1_200 * 16_000
        let audio = makeWAV(frames: totalFrames)
        // Leave transcription_jobs pending (NOT marked done) so the full 20m chunk is unfinished.
        let manifest = try ChunkManifest(
            sessionID: sessionID, epochID: epochID, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: totalFrames),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: totalFrames,
            byteCount: Int64(audio.count), audioSHA256: ContentHash.sha256(audio), sourceKind: .fixture
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: manifest), to: store, audio: audio))

        // Place a 2s Watch Mark at +100s and a 4s speech span at +500s right inside the unfinished pending chunk.
        let mark = try CaptureMark(sessionID: sessionID, epochID: epochID, sourceDeviceID: fixture.deviceID, sourceFrame: 100 * 16_000)
        try await store.receiveMark(mark)
        let spanID = UUID()
        try await store.cacheMacRemoteTranscript(
            sessionID: sessionID,
            spans: [
                MacRemoteTranscriptSpanInput(
                    id: spanID,
                    text: "中间已提前回传的一句语音内容。",
                    recordedAt: anchor.addingTimeInterval(500),
                    endAt: anchor.addingTimeInterval(504),
                    timezoneOffset: 28_800
                ),
            ],
            macGeneration: 1,
            macVersion: 1
        )

        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day)
        // Every mark and paragraph must appear EXACTLY once — never duplicated by pending bridging!
        let allMarks = windows.flatMap(\.marks)
        let allParagraphs = windows.flatMap(\.paragraphs)
        #expect(allMarks.map(\.id) == [mark.markID])
        #expect(allParagraphs.map(\.id) == [spanID])
        // All resulting windows must be strictly non-overlapping in wall-clock time.
        let chronological = windows.sorted { $0.id.start < $1.id.start }
        for i in 1..<chronological.count {
            #expect(chronological[i].id.start >= chronological[i - 1].end.addingTimeInterval(-0.001))
        }
    }

    @Test func macCanonicalEventWindowsWorkAcrossEarlyHourDifferencesAndAtomicHash() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let sessionID = UUID()
        let epochID = UUID()
        let rate: Double = 16_000
        let totalFrames: Int64 = 600 * 16_000
        let audio = makeWAV(frames: totalFrames)
        let manifest = try ChunkManifest(
            sessionID: sessionID, epochID: epochID, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: totalFrames),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: totalFrames,
            byteCount: Int64(audio.count), audioSHA256: ContentHash.sha256(audio), sourceKind: .fixture
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: manifest), to: store, audio: audio))
        _ = try await store.markMacAudioChunksStatus([manifest.chunkID: "done"])

        let s1 = UUID(), s2 = UUID()
        try await store.cacheMacRemoteTranscript(
            sessionID: sessionID,
            spans: [
                MacRemoteTranscriptSpanInput(id: s1, text: "第一段会议讨论。", recordedAt: anchor.addingTimeInterval(10), endAt: anchor.addingTimeInterval(20), timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: s2, text: "两分钟后切换另一场会议。", recordedAt: anchor.addingTimeInterval(140), endAt: anchor.addingTimeInterval(150), timezoneOffset: 28_800),
            ],
            macGeneration: 1,
            macVersion: 1
        )

        let chapter = TimelineChapter(at: anchor.addingTimeInterval(140), title: "切换会议")
        let persisted = try await store.replaceMacEventWindows(
            sessionID: sessionID,
            earlyHour: 8,
            windows: [
                MacEventWindowInput(startAt: anchor.addingTimeInterval(10), endAt: anchor.addingTimeInterval(20), firstSpanID: s1, lastSpanID: s1, timezoneOffset: 28_800),
                MacEventWindowInput(startAt: anchor.addingTimeInterval(140), endAt: anchor.addingTimeInterval(150), firstSpanID: s2, lastSpanID: s2, timezoneOffset: 28_800, chapters: [chapter]),
            ],
            eventsHashSourceID: "lib/\(sessionID.uuidString.lowercased())",
            eventsHash: "evhash-v1"
        )
        #expect(persisted)
        #expect(try await store.macSyncedEventHashes()["lib/\(sessionID.uuidString.lowercased())"] == "evhash-v1")

        // Missing/deleted session must return false and NOT record synced hash.
        let missing = try await store.replaceMacEventWindows(
            sessionID: UUID(),
            earlyHour: 8,
            windows: [],
            eventsHashSourceID: "lib/missing",
            eventsHash: "should-not-write"
        )
        #expect(!missing)
        #expect(try await store.macSyncedEventHashes()["lib/missing"] == nil)

        // Querying with a DIFFERENT local earlyHour (6 or 0) must still apply Mac splits, chapters, and stable event keys!
        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        for localEarlyHour in [0, 6, 8] {
            let wins = try await store.timelineDay(day, earlyHour: localEarlyHour)
            #expect(wins.count == 2)
            #expect(wins[0].resolvedChapters == [chapter])
            #expect(wins[0].paragraphs.map(\.id) == [s2])
            #expect(wins[0].macEventKey == TimelineEventKey(sessionID: sessionID, firstSpanID: s2))
            #expect(wins[1].paragraphs.map(\.id) == [s1])
            #expect(wins[1].macEventKey == TimelineEventKey(sessionID: sessionID, firstSpanID: s1))
        }
    }

    @Test func macSplitSurvivesMixedSessionOverlapAndMultiEpochEventMerges() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let rate: Double = 16_000
        let audio300 = makeWAV(frames: 300 * 16_000)

        // Part A: Multi-epoch event in one session separated by 400s (> 5m inactivityGap) merges via Mac event.
        let sessMulti = UUID()
        let ep1 = UUID(), ep2 = UUID()
        let m1 = try ChunkManifest(
            sessionID: sessMulti, epochID: ep1, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 300 * 16_000),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 300 * 16_000,
            byteCount: Int64(audio300.count), audioSHA256: ContentHash.sha256(audio300), sourceKind: .fixture
        )
        let m2 = try ChunkManifest(
            sessionID: sessMulti, epochID: ep2, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 300 * 16_000),
            timebaseHz: rate, wallClockAnchor: anchor.addingTimeInterval(700), timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 300 * 16_000,
            byteCount: Int64(audio300.count), audioSHA256: ContentHash.sha256(audio300), sourceKind: .fixture
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: m1), to: store, audio: audio300))
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: m2), to: store, audio: audio300))
        _ = try await store.markMacAudioChunksStatus([m1.chunkID: "done", m2.chunkID: "done"])
        let e1Span = UUID(), e2Span = UUID()
        try await store.cacheMacRemoteTranscript(
            sessionID: sessMulti,
            spans: [
                MacRemoteTranscriptSpanInput(id: e1Span, text: "第一段跨 epoch 讨论开始。", recordedAt: anchor.addingTimeInterval(10), endAt: anchor.addingTimeInterval(20), timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: e2Span, text: "第二段跨 epoch 讨论继续。", recordedAt: anchor.addingTimeInterval(710), endAt: anchor.addingTimeInterval(720), timezoneOffset: 28_800),
            ],
            macGeneration: 1,
            macVersion: 1
        )
        try await store.replaceMacEventWindows(
            sessionID: sessMulti,
            windows: [
                MacEventWindowInput(
                    startAt: anchor.addingTimeInterval(10),
                    endAt: anchor.addingTimeInterval(720),
                    firstSpanID: e1Span,
                    lastSpanID: e2Span,
                    timezoneOffset: 28_800,
                    scene: "office"
                ),
            ]
        )

        // Part B: Session A split by Mac must NOT re-merge when another session B overlaps sA1.
        let sessA = UUID(), sessB = UUID()
        let mA = try ChunkManifest(
            sessionID: sessA, epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 300 * 16_000),
            timebaseHz: rate, wallClockAnchor: anchor.addingTimeInterval(3_600), timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 300 * 16_000,
            byteCount: Int64(audio300.count), audioSHA256: ContentHash.sha256(audio300), sourceKind: .fixture
        )
        let mB = try ChunkManifest(
            sessionID: sessB, epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 300 * 16_000),
            timebaseHz: rate, wallClockAnchor: anchor.addingTimeInterval(3_600), timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 300 * 16_000,
            byteCount: Int64(audio300.count), audioSHA256: ContentHash.sha256(audio300), sourceKind: .fixture
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: mA), to: store, audio: audio300))
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: mB), to: store, audio: audio300))
        _ = try await store.markMacAudioChunksStatus([mA.chunkID: "done", mB.chunkID: "done"])
        let sA1 = UUID(), sA2 = UUID(), sB1 = UUID()
        try await store.cacheMacRemoteTranscript(
            sessionID: sessA,
            spans: [
                MacRemoteTranscriptSpanInput(id: sA1, text: "A 会话第一场会议。", recordedAt: anchor.addingTimeInterval(3_620), endAt: anchor.addingTimeInterval(3_630), timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: sA2, text: "A 会话第二场会议。", recordedAt: anchor.addingTimeInterval(3_660), endAt: anchor.addingTimeInterval(3_670), timezoneOffset: 28_800),
            ],
            macGeneration: 1,
            macVersion: 1
        )
        try await store.cacheMacRemoteTranscript(
            sessionID: sessB,
            spans: [
                MacRemoteTranscriptSpanInput(id: sB1, text: "B 会话同时录音。", recordedAt: anchor.addingTimeInterval(3_605), endAt: anchor.addingTimeInterval(3_625), timezoneOffset: 28_800),
            ],
            macGeneration: 1,
            macVersion: 1
        )
        try await store.replaceMacEventWindows(
            sessionID: sessA,
            windows: [
                MacEventWindowInput(startAt: anchor.addingTimeInterval(3_620), endAt: anchor.addingTimeInterval(3_630), firstSpanID: sA1, lastSpanID: sA1, timezoneOffset: 28_800),
                MacEventWindowInput(startAt: anchor.addingTimeInterval(3_660), endAt: anchor.addingTimeInterval(3_670), firstSpanID: sA2, lastSpanID: sA2, timezoneOffset: 28_800),
            ]
        )

        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let wins = try await store.timelineDay(day)
        // Multi-epoch event merged into 1 window; sessA split remains 2 separate windows -> 3 total windows.
        #expect(wins.count == 3)
        let multiWin = try #require(wins.first { $0.paragraphs.contains { $0.id == e1Span } })
        #expect(multiWin.paragraphs.map(\.id) == [e1Span, e2Span])
        let winA1 = try #require(wins.first { $0.paragraphs.contains { $0.id == sA1 } })
        let winA2 = try #require(wins.first { $0.paragraphs.contains { $0.id == sA2 } })
        #expect(winA1.id != winA2.id)
    }

    @Test func hallucinationFilterPreservesGoodbyesAndShortWordsWhileDroppingStuckLoop() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let sessionID = UUID()
        let epochID = UUID()
        let rate: Double = 16_000
        let totalFrames: Int64 = 1_200 * 16_000
        let audio = makeWAV(frames: totalFrames)
        let manifest = try ChunkManifest(
            sessionID: sessionID, epochID: epochID, sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: totalFrames),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: totalFrames,
            byteCount: Int64(audio.count), audioSHA256: ContentHash.sha256(audio), sourceKind: .fixture
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: manifest), to: store, audio: audio))
        _ = try await store.markMacAudioChunksStatus([manifest.chunkID: "done"])

        var spans: [MacRemoteTranscriptSpanInput] = []
        var expectedKept: [UUID] = []
        // 8 human goodbyes across speakers (gap 0.8s, dur 0.6s) -> MUST KEEP ALL 8!
        for i in 0..<8 {
            let id = UUID()
            expectedKept.append(id)
            spans.append(MacRemoteTranscriptSpanInput(
                id: id,
                text: "拜拜",
                recordedAt: anchor.addingTimeInterval(Double(i) * 1.4),
                endAt: anchor.addingTimeInterval(Double(i) * 1.4 + 0.6),
                speaker: i % 2 == 0 ? "我" : "Alice",
                timezoneOffset: 28_800
            ))
        }
        // 6 short lexical confirmations ("好") -> MUST KEEP ALL 6!
        for i in 0..<6 {
            let id = UUID()
            expectedKept.append(id)
            spans.append(MacRemoteTranscriptSpanInput(
                id: id,
                text: "好",
                recordedAt: anchor.addingTimeInterval(200 + Double(i) * 2.0),
                endAt: anchor.addingTimeInterval(200 + Double(i) * 2.0 + 0.8),
                timezoneOffset: 28_800
            ))
        }
        // 12 tight machine-gun "嗯" loop (gap 0.1s, dur 0.5s) -> MUST DROP!
        for i in 0..<12 {
            spans.append(MacRemoteTranscriptSpanInput(
                id: UUID(),
                text: "嗯",
                recordedAt: anchor.addingTimeInterval(500 + Double(i) * 0.6),
                endAt: anchor.addingTimeInterval(500 + Double(i) * 0.6 + 0.5),
                timezoneOffset: 28_800
            ))
        }
        // Speaker-prefixed prompt-leak-only span -> MUST DROP!
        spans.append(MacRemoteTranscriptSpanInput(
            id: UUID(),
            text: "[Alice] （主要语言：中文）",
            recordedAt: anchor.addingTimeInterval(700),
            endAt: anchor.addingTimeInterval(702),
            timezoneOffset: 28_800
        ))

        try await store.cacheMacRemoteTranscript(sessionID: sessionID, spans: spans, macGeneration: 1, macVersion: 1)
        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day)
        let keptIDs = Set(windows.flatMap(\.paragraphs).map(\.id))
        #expect(keptIDs == Set(expectedKept))
    }

    @Test func internalPendingHolesMergeIntoContainingContentWindowAndTagSilentPending() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let rate: Double = 16_000
        let audio60 = makeWAV(frames: 60 * 16_000)

        // Transcribed conversation spanning 14:50 -> 15:27 (37 minutes) in chunks <= 5m apart
        // with two unreceived/pending backfill holes strictly INSIDE it (15:06 and 15:11).
        let mainSession = UUID()
        let offsetsMinutes = [0, 4, 8, 12, 16, 20, 24, 28, 32, 36]
        var mainSpans: [MacRemoteTranscriptSpanInput] = []
        for (idx, mins) in offsetsMinutes.enumerated() {
            let startAt = anchor.addingTimeInterval(Double(mins * 60))
            let m = try ChunkManifest(
                sessionID: mainSession, epochID: UUID(), sourceDeviceID: fixture.deviceID,
                sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 60 * 16_000),
                timebaseHz: rate, wallClockAnchor: startAt, timezoneOffset: 28_800,
                codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 60 * 16_000,
                byteCount: Int64(audio60.count), audioSHA256: ContentHash.sha256(audio60), sourceKind: .fixture
            )
            _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: m), to: store, audio: audio60))
            _ = try await store.markMacAudioChunksStatus([m.chunkID: "done"])
            mainSpans.append(MacRemoteTranscriptSpanInput(
                id: UUID(),
                text: "第 \(idx + 1) 段已转出对话正文。",
                recordedAt: startAt.addingTimeInterval(5),
                endAt: startAt.addingTimeInterval(45),
                timezoneOffset: 28_800
            ))
        }
        try await store.cacheMacRemoteTranscript(sessionID: mainSession, spans: mainSpans, macGeneration: 1, macVersion: 1)

        // Two pending holes from separate epochs falling strictly inside [14:50, 15:27]: +16m30s (15:06) and +21m30s (15:11).
        for holeOffsetSec in [16.0 * 60 + 30, 21.0 * 60 + 30] {
            let holeManifest = try ChunkManifest(
                sessionID: UUID(), epochID: UUID(), sourceDeviceID: fixture.deviceID,
                sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 60 * 16_000),
                timebaseHz: rate, wallClockAnchor: anchor.addingTimeInterval(holeOffsetSec), timezoneOffset: 28_800,
                codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 60 * 16_000,
                byteCount: Int64(audio60.count), audioSHA256: ContentHash.sha256(audio60), sourceKind: .fixture,
                audioActivity: ChunkAudioActivity(peakFrameDbfs: -80, activeMs: 0, likelySilent: true)
            )
            _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: holeManifest), to: store, audio: audio60))
        }

        // One standalone likely-silent pending chunk 20m AFTER the conversation (+57m).
        let silentTail = try ChunkManifest(
            sessionID: UUID(), epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 60 * 16_000),
            timebaseHz: rate, wallClockAnchor: anchor.addingTimeInterval(57 * 60), timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 60 * 16_000,
            byteCount: Int64(audio60.count), audioSHA256: ContentHash.sha256(audio60), sourceKind: .fixture,
            audioActivity: ChunkAudioActivity(peakFrameDbfs: -80, activeMs: 0, likelySilent: true)
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: silentTail), to: store, audio: audio60))

        // One standalone speech pending chunk 30m AFTER (+67m).
        let speechTail = try ChunkManifest(
            sessionID: UUID(), epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 60 * 16_000),
            timebaseHz: rate, wallClockAnchor: anchor.addingTimeInterval(67 * 60), timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 60 * 16_000,
            byteCount: Int64(audio60.count), audioSHA256: ContentHash.sha256(audio60), sourceKind: .fixture,
            audioActivity: ChunkAudioActivity(peakFrameDbfs: -18, activeMs: 4_000, likelySilent: false)
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: speechTail), to: store, audio: audio60))

        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day)
        // Must have exactly 3 windows: main conversation (absorbing both internal holes), silentTail, and speechTail.
        #expect(windows.count == 3)
        let mainWin = try #require(windows.first { $0.paragraphs.count == offsetsMinutes.count })
        #expect(mainWin.id.start == anchor.addingTimeInterval(5))
        #expect(mainWin.isLikelySilentPending == nil)

        let silentWin = try #require(windows.first { $0.id.start == anchor.addingTimeInterval(57 * 60) })
        #expect(silentWin.isLikelySilentPending == true)

        let speechWin = try #require(windows.first { $0.id.start == anchor.addingTimeInterval(67 * 60) })
        #expect(speechWin.isLikelySilentPending == nil)
    }

    @Test func mixedSilentAndSpeechPendingStaysVisibleAndOverlappingPendingDoesNotCrossMacSplit() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let rate: Double = 16_000
        let audio60 = makeWAV(frames: 60 * 16_000)

        // 1. Two adjacent pending chunks (1m apart): one silent, one non-silent -> merged pending window must NOT be marked likelySilent.
        let mixedStart = anchor.addingTimeInterval(40 * 60)
        let silentPart = try ChunkManifest(
            sessionID: UUID(), epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 60 * 16_000),
            timebaseHz: rate, wallClockAnchor: mixedStart, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 60 * 16_000,
            byteCount: Int64(audio60.count), audioSHA256: ContentHash.sha256(audio60), sourceKind: .fixture,
            audioActivity: ChunkAudioActivity(peakFrameDbfs: -80, activeMs: 0, likelySilent: true)
        )
        let speechPart = try ChunkManifest(
            sessionID: UUID(), epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 60 * 16_000),
            timebaseHz: rate, wallClockAnchor: mixedStart.addingTimeInterval(70), timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 60 * 16_000,
            byteCount: Int64(audio60.count), audioSHA256: ContentHash.sha256(audio60), sourceKind: .fixture,
            audioActivity: ChunkAudioActivity(peakFrameDbfs: -20, activeMs: 5_000, likelySilent: false)
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: silentPart), to: store, audio: audio60))
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: speechPart), to: store, audio: audio60))

        // 2. Two transcribed Mac-split events separated by 30s, plus an out-of-epoch pending chunk that starts near event 1's end
        //    and extends past event 2's start (+100s -> +200s while event 2 starts at +130s).
        let splitSession = UUID()
        let audio300 = makeWAV(frames: 300 * 16_000)
        let mainManifest = try ChunkManifest(
            sessionID: splitSession, epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 300 * 16_000),
            timebaseHz: rate, wallClockAnchor: anchor, timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 300 * 16_000,
            byteCount: Int64(audio300.count), audioSHA256: ContentHash.sha256(audio300), sourceKind: .fixture
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: mainManifest), to: store, audio: audio300))
        _ = try await store.markMacAudioChunksStatus([mainManifest.chunkID: "done"])

        let s1 = UUID()
        let s2 = UUID()
        try await store.cacheMacRemoteTranscript(
            sessionID: splitSession,
            spans: [
                MacRemoteTranscriptSpanInput(id: s1, text: "第一场会议总结。", recordedAt: anchor.addingTimeInterval(10), endAt: anchor.addingTimeInterval(90), timezoneOffset: 28_800),
                MacRemoteTranscriptSpanInput(id: s2, text: "第二场咖啡馆闲聊。", recordedAt: anchor.addingTimeInterval(130), endAt: anchor.addingTimeInterval(220), timezoneOffset: 28_800),
            ],
            macGeneration: 1,
            macVersion: 1
        )
        try await store.replaceMacEventWindows(
            sessionID: splitSession,
            earlyHour: 8,
            windows: [
                MacEventWindowInput(startAt: anchor.addingTimeInterval(10), endAt: anchor.addingTimeInterval(90), firstSpanID: s1, lastSpanID: s1, timezoneOffset: 28_800, scene: "office"),
                MacEventWindowInput(startAt: anchor.addingTimeInterval(130), endAt: anchor.addingTimeInterval(220), firstSpanID: s2, lastSpanID: s2, timezoneOffset: 28_800, scene: "cafe"),
            ]
        )

        let audio100 = makeWAV(frames: 100 * 16_000)
        let overlappingPending = try ChunkManifest(
            sessionID: UUID(), epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 100 * 16_000),
            timebaseHz: rate, wallClockAnchor: anchor.addingTimeInterval(100), timezoneOffset: 28_800,
            codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 100 * 16_000,
            byteCount: Int64(audio100.count), audioSHA256: ContentHash.sha256(audio100), sourceKind: .fixture
        )
        _ = try await store.commitReceivedChunk(fixture.deliver(ManifestEnvelope(manifest: overlappingPending), to: store, audio: audio100))

        let day = TimelineDay(anchor.addingTimeInterval(28_800), calendar: TimelineDay.calendar)
        let windows = try await store.timelineDay(day, earlyHour: 8)
        let mixedWin = try #require(windows.first { $0.id.start == mixedStart })
        #expect(mixedWin.isLikelySilentPending == nil, "Mixed silent+speech pending window must never be tagged likelySilent.")

        let officeWin = try #require(windows.first { $0.paragraphs.map(\.id) == [s1] })
        let cafeWin = try #require(windows.first { $0.paragraphs.map(\.id) == [s2] })
        #expect(officeWin.end <= cafeWin.id.start, "Overlapping pending chunk must not extend event 1 across a Mac event split into event 2.")
    }

    @discardableResult
    private func add(_ fixture: Fixture, store: ArchiveStore, at date: Date, text: String, finish: Bool = true) async throws -> ChunkManifest {
        let manifest = try ChunkManifest(sessionID: UUID(), epochID: UUID(), sourceDeviceID: fixture.deviceID,
            sourceBuild: "timeline-test", sequence: 0, frames: FrameRange(start: 0, count: 1_600), timebaseHz: 16_000,
            wallClockAnchor: date, timezoneOffset: 28_800, codec: .pcmInt16, sampleRate: 16_000, channels: 1,
            decodedFrameCount: 1_600, byteCount: Int64(fixture.audio.count), audioSHA256: ContentHash.sha256(fixture.audio), sourceKind: .fixture)
        let envelope = try ManifestEnvelope(manifest: manifest)
        _ = try await store.commitReceivedChunk(fixture.deliver(envelope, to: store))
        try await store.receiveEpochEnd(CaptureEpochEnded(sessionID: manifest.sessionID, epochID: manifest.epochID,
            sourceDeviceID: fixture.deviceID, endFrame: 1_600, reason: .stopped))
        if finish {
            let ticket = try #require(await store.claimAnalysisJob(configurationHash: "timeline"))
            _ = try await store.commitTranscript(ticket: ticket, spans: [TranscriptSpan(chunkID: ticket.chunkID, frames: ticket.manifest.frames, text: text)])
        }
        return manifest
    }
}
