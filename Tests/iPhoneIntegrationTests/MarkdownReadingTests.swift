import Foundation
import SwiftUI
import XCTest
import MoMoAgentClient
import MoMoArchive
import MoMoContracts
import MoMoRecording
@testable import MoMoAgent

@MainActor
final class MarkdownReadingTests: XCTestCase {
    func testBlocksPreserveInlineEmphasisAndLinksWithoutExposingMarkup() throws {
        let source = """
        ## Visit plan

        Confirm **the time** and *the place*.

        - Read [the source](https://example.com/source).

        > The date remains unconfirmed.
        """
        let document = try MarkdownDocument(source)
        XCTAssertEqual(document.blocks.map(\.plainText), ["Visit plan", "Confirm the time and the place.",
            "Read the source.", "The date remains unconfirmed."])
        XCTAssertEqual(document.blocks.first?.headingLevel, 2)
        let paragraph = try XCTUnwrap(document.blocks.first { $0.plainText.hasPrefix("Confirm") })
        XCTAssertTrue(paragraph.text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(paragraph.text.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })
        let item = try XCTUnwrap(document.blocks.first { $0.listMarker != nil })
        XCTAssertEqual(item.listMarker, "•")
        XCTAssertEqual(item.text.runs.compactMap(\.link), [URL(string: "https://example.com/source")!])
        XCTAssertTrue(try XCTUnwrap(document.blocks.last).isQuote)
        XCTAssertEqual(Set(document.blocks.map(\.id)).count, document.blocks.count)
    }

    func testNestedListsAndContinuationParagraphsKeepTheirStructure() throws {
        let document = try MarkdownDocument("""
        3. First item.

           Another paragraph in the same item.

           - Nested detail.
        4. Last item.
        """)
        XCTAssertEqual(document.blocks.map(\.plainText), ["First item.", "Another paragraph in the same item.",
            "Nested detail.", "Last item."])
        XCTAssertEqual(document.blocks.map(\.listMarker), ["3.", nil, "•", "4."])
        XCTAssertEqual(document.blocks.map(\.listDepth), [1, 1, 2, 1])
    }

    func testIncompleteStreamingMarkdownKeepsTheAvailableWords() throws {
        for source in ["## Plan\n\n**Confirm", "## Plan\n\n**Confirm** the [source](momoagent://source/",
                       "## Plan\n\n**Confirm** the source."] {
            let text = try MarkdownDocument(source).blocks.map(\.plainText).joined(separator: "\n\n")
            XCTAssertTrue(text.contains("Plan"))
            XCTAssertTrue(text.contains("Confirm"))
        }
    }

    func testEscapedMarkersCodeAndSeparateParagraphsKeepLiteralContent() throws {
        let document = try MarkdownDocument("""
        Literal \\*asterisks\\* and `## code`.

        Next paragraph.

        ```text
        **not emphasis**
        ```
        """)
        XCTAssertEqual(document.blocks.count, 3)
        XCTAssertEqual(document.blocks[0].plainText, "Literal *asterisks* and ## code.")
        XCTAssertEqual(document.blocks[1].plainText, "Next paragraph.")
        XCTAssertTrue(document.blocks[2].isCode)
        XCTAssertTrue(document.blocks[2].plainText.contains("**not emphasis**"))
    }

    func testLongDocumentRetainsAllParagraphsAndStableBlockIdentities() throws {
        let markdown = (1...300).map { "Paragraph \($0): original words." }.joined(separator: "\n\n")
        let first = try MarkdownDocument(markdown)
        let restored = try MarkdownDocument(markdown)
        XCTAssertEqual(first.blocks.count, 300)
        XCTAssertEqual(first.blocks.map(\.id), restored.blocks.map(\.id))
        XCTAssertEqual(first.blocks.map(\.plainText), restored.blocks.map(\.plainText))
        XCTAssertEqual(first.blocks.last?.plainText, "Paragraph 300: original words.")
    }

    func testSourceURLPreservesVersionWithoutDependingOnTheLatestSyncCache() throws {
        let source = SourceReference(sessionID: UUID(), spanID: UUID(), transcriptVersion: 2, generation: 3)
        let base = "momoagent://source/\(source.sessionID)/\(source.spanID)"
        let valid = try XCTUnwrap(URL(string: base + "?version=2&generation=3"))
        XCTAssertEqual(RecordingSourceURL.source(for: valid), source)
        for suffix in ["?version=0&generation=3", "?version=2&generation=-1", "?version=2",
                       "?version=2&version=2", "?version=2&generation=3&generation=3",
                       "/extra?version=2&generation=3", "/?version=2&generation=3",
                       "?version=2&generation=3#fragment", "?version=two&generation=3",
                       "?version=02&generation=3", "?version=+2&generation=3"] {
            let url = try XCTUnwrap(URL(string: base + suffix))
            XCTAssertNil(RecordingSourceURL.source(for: url), suffix)
        }
        let malformed = try XCTUnwrap(URL(string: "momoagent://source/not-a-uuid/\(source.spanID)?version=2&generation=3"))
        XCTAssertNil(RecordingSourceURL.source(for: malformed))
    }

    func testOnlyModelAuthoredInlineCitationsBecomeLinks() throws {
        let used = SourceReference(sessionID: UUID(), spanID: UUID(), transcriptVersion: 2, generation: 3)
        let readButUnused = SourceReference(sessionID: UUID(), spanID: UUID(), transcriptVersion: 1, generation: 0)
        let markdown = "周五讨论方案。[录音1](\(used.citationURL))\n\n负责人待确认。[录音1](\(used.citationURL))"
        let document = try MarkdownDocument(markdown)
        XCTAssertEqual(document.blocks.map(\.plainText), ["周五讨论方案。录音1", "负责人待确认。录音1"])
        let links = document.blocks.flatMap { $0.text.runs.compactMap(\.link) }
        XCTAssertEqual(links.count, 2)
        for link in links {
            XCTAssertEqual(RecordingSourceURL.source(for: link), used)
        }
        XCTAssertFalse(links.contains { $0.absoluteString == readButUnused.citationURL })
        XCTAssertTrue(try MarkdownDocument("这是我的建议，未采用录音资料。").blocks
            .flatMap { $0.text.runs.compactMap(\.link) }.isEmpty)
    }

    func testOnlyWebOrWellFormedSourceLinksReachTheArchiveResolver() throws {
        let source = SourceReference(sessionID: UUID(), spanID: UUID(), transcriptVersion: 1, generation: 0)
        let sourceURL = try XCTUnwrap(URL(string:
            "momoagent://source/\(source.sessionID)/\(source.spanID)?version=1&generation=0"))
        XCTAssertEqual(RecordingSourceURL.destination(for: sourceURL), .source(source))
        for value in ["https://example.com", "http://example.com/path"] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertEqual(RecordingSourceURL.destination(for: url), .web)
        }
        for value in ["tel:123", "mailto:test@example.com", "file:///tmp/test.txt",
                      "custom://open", "javascript:alert(1)", "https:relative", "/relative"] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertEqual(RecordingSourceURL.destination(for: url), .unavailable, value)
        }
    }

    func testHistoricalCitationResolvesOfflineAfterAppendButNotAfterEditOrDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SourceLink-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let sessionID = UUID()
        var writer = try PCM16SegmentWriter(directory: root.appendingPathComponent("fixture"),
            sessionID: sessionID, epochID: UUID(), sourceDeviceID: UUID(), sourceBuild: "source-link-test",
            sourceKind: .fixture, targetFrames: 1600, wallClockAnchor: Date(), timezoneOffset: 28800)
        var first: SourceReference?
        for index in 0..<2 {
            let chunk = try XCTUnwrap(writer.append([Int16](repeating: 0, count: 1600)).first)
            let item = try archive.inbox.preserve(fileURL: chunk.audioURL, envelope: chunk.envelope)
            _ = try await archive.commitReceivedChunk(item)
            let job = try await archive.claimAnalysisJob(configurationHash: "source-link-test")
            let ticket = try XCTUnwrap(job)
            let document = try await archive.commitTranscript(ticket: ticket, spans: [
                TranscriptSpan(chunkID: ticket.chunkID, frames: ticket.manifest.frames, text: "讨论原文 \(index)")
            ])
            if index == 0 { first = document.source(for: try XCTUnwrap(document.spans.first)) }
        }
        let cited = try XCTUnwrap(first)
        let url = try XCTUnwrap(URL(string: cited.citationURL))
        guard case .source(let resolved) = RecordingSourceURL.destination(for: url) else {
            return XCTFail("The old reference must reach archive validation without a connection or sync cache")
        }
        XCTAssertEqual(resolved, cited)
        try await archive.validateSources([resolved])
        let current = try await archive.readTranscript(sessionID: sessionID)
        XCTAssertGreaterThan(current.version, resolved.transcriptVersion)
        XCTAssertEqual(current.spans.first(where: { $0.id == resolved.spanID })?.text, "讨论原文 0")
        let audio = try await archive.acquireAudioTimeline(source: resolved)
        XCTAssertFalse(audio.isEmpty)
        for part in audio { await archive.releaseAudioLease(id: part.lease.id) }

        let invented = SourceReference(sessionID: sessionID, spanID: UUID(), transcriptVersion: current.version, generation: current.generation)
        do { try await archive.validateSources([invented]); XCTFail("Unknown spans must not open") }
        catch ArchiveError.staleSource { }
        _ = try await archive.reviseTranscript(sessionID: sessionID, expectedVersion: current.version, spans: current.spans)
        do { try await archive.validateSources([resolved]); XCTFail("Edited sources must not be silently retargeted") }
        catch ArchiveError.staleSource { }
        _ = try await archive.deleteSession(id: sessionID)
        do { try await archive.validateSources([resolved]); XCTFail("Deleted sources must not open") }
        catch ArchiveError.sessionDeleted { }
    }

    func testTimelineSummaryRendersMarkdownAndPreviewStripsSyntax() throws {
        let summary = """
        本周对齐了产品首发节奏。

        ### 核心结论

        - 确认 **周五下午** 完成联调
        - 跟进手表的跨版本无感同步
        """
        let preview = MarkdownDocument.plainTextPreview(summary)
        XCTAssertEqual(preview, "本周对齐了产品首发节奏。  核心结论  确认 周五下午 完成联调  跟进手表的跨版本无感同步")
        XCTAssertFalse(preview.contains("###"))
        XCTAssertFalse(preview.contains("**"))

        let renderer = ImageRenderer(
            content: TimelineSummaryView(text: summary)
                .frame(width: 350)
                .padding(16)
                .background(.white)
                .environment(\.dynamicTypeSize, .large)
        )
        let image = try XCTUnwrap(renderer.uiImage)
        XCTAssertGreaterThan(image.size.height, 80)
    }

    func testSummaryDigestExtractsTitleAndLeadForTimeline() throws {
        let structured = """
        ## MoMo 个人上下文与时间线评审

        三人梳理了转录页列表过密的问题，确认列表改用主题标题配简短导语，原音回听与手表标记留在详情页。

        ### 核心要点

        - 确认 **周五下午** 完成联调
        - 跟进手表的跨版本无感同步
        """
        let digest = MarkdownDocument.summaryDigest(structured)
        XCTAssertEqual(digest.title, "MoMo 个人上下文与时间线评审")
        XCTAssertEqual(digest.lead, "三人梳理了转录页列表过密的问题，确认列表改用主题标题配简短导语，原音回听与手表标记留在详情页。")
        XCTAssertFalse(digest.lead.contains("##"))
        XCTAssertFalse(digest.lead.contains("**"))

        let headingWithSubheadingAndTrailingNote = """
        ## 晚间复盘

        ### 要点

        - 核对音频窗口回归项
        - 确认下周真机联调

        > 备注：下周再复核。
        """
        let bulletDigest = MarkdownDocument.summaryDigest(headingWithSubheadingAndTrailingNote)
        XCTAssertEqual(bulletDigest.title, "晚间复盘")
        XCTAssertEqual(bulletDigest.lead, "核对音频窗口回归项")

        let legacyMarkdown = """
        本周对齐了产品首发节奏。

        ### 核心结论

        - 确认 **周五下午** 完成联调
        - 跟进手表的跨版本无感同步
        """
        let legacyMarkdownDigest = MarkdownDocument.summaryDigest(legacyMarkdown)
        XCTAssertNil(legacyMarkdownDigest.title)
        XCTAssertFalse(legacyMarkdownDigest.lead.contains("###"))
        XCTAssertFalse(legacyMarkdownDigest.lead.contains("**"))
        XCTAssertFalse(legacyMarkdownDigest.lead.contains("- "))
        XCTAssertTrue(legacyMarkdownDigest.lead.contains("本周对齐了产品首发节奏"))

        let legacy = "昨天讨论了这周的安排，决定周三交付。"
        let legacyDigest = MarkdownDocument.summaryDigest(legacy)
        XCTAssertNil(legacyDigest.title)
        XCTAssertEqual(legacyDigest.lead, legacy)

        let empty = MarkdownDocument.summaryDigest("   \n  ")
        XCTAssertNil(empty.title)
        XCTAssertEqual(empty.lead, "")
    }

    func testTimelineSpineEntriesPlaceTimedWorkoutsChronologicallyAndFallbackToRingOnlyAtEnd() async throws {
        var calendar = Calendar(identifier: .gregorian)
        let tz = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        calendar.timeZone = tz
        let tSunrise = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 6, minute: 48)))
        let tMorningWorkout = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 7, minute: 20)))
        let t1 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 14, minute: 30)))
        let tSunset = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 17, minute: 1)))
        let tEveningWorkout = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 18, minute: 30)))
        let t2 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 20, minute: 53)))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SpineEntries-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        for (idx, timestamp) in [t1, t2].enumerated() {
            var writer = try PCM16SegmentWriter(
                directory: root.appendingPathComponent("fixture-\(idx)"),
                sessionID: UUID(),
                epochID: UUID(),
                sourceDeviceID: UUID(),
                sourceBuild: "spine-test",
                sourceKind: .fixture,
                targetFrames: 1600,
                wallClockAnchor: timestamp,
                timezoneOffset: 28_800
            )
            let chunk = try XCTUnwrap(writer.append([Int16](repeating: 0, count: 1600)).first)
            let item = try archive.inbox.preserve(fileURL: chunk.audioURL, envelope: chunk.envelope)
            _ = try await archive.commitReceivedChunk(item)
            if let ticket = try await archive.claimAnalysisJob(configurationHash: "spine-test") {
                _ = try await archive.commitTranscript(ticket: ticket, spans: [
                    TranscriptSpan(chunkID: ticket.chunkID, frames: ticket.manifest.frames, text: "记录 \(idx)")
                ])
            }
        }

        let day = TimelineDay(t1, calendar: calendar, startHour: 0)
        let snapshot = try await archive.timelineDaySnapshot(day, configurationFingerprint: nil)
        XCTAssertEqual(snapshot.windows.count, 2)
        let orderedWindows = snapshot.windows.sorted { $0.id.start < $1.id.start }
        let w1 = orderedWindows[0]
        let w2 = orderedWindows[1]

        // 1. Explicit HKWorkout sessions + sunrise & sunset appear chronologically at their real timestamps with no bottom "全天" duplicate.
        let timedContext = TimelineDayContext(
            dayKey: "2026-12-20",
            weather: DayWeatherSummary(symbolName: "cloud.snow.fill", conditionCode: "snow", highCelsius: 5, lowCelsius: 1),
            sun: DaySunSummary(sunrise: tSunrise, sunset: tSunset, timezoneOffsetSeconds: 28_800, source: "local_noaa"),
            exercise: DayExerciseSummary(
                totalMinutes: 75,
                workoutCount: 2,
                workouts: [
                    DayWorkoutItem(
                        startAt: tEveningWorkout,
                        durationMinutes: 40,
                        activityType: "running",
                        timezoneOffsetSeconds: 28_800
                    ),
                    DayWorkoutItem(
                        startAt: tMorningWorkout,
                        durationMinutes: 30,
                        activityType: "traditional_strength_training",
                        timezoneOffsetSeconds: 28_800
                    ),
                ]
            ),
            updatedAt: t2,
            isFinalized: true
        )

        let timedEntries = TimelinePresentation.spineEntries(windows: [w1, w2], dayContext: timedContext, now: t2, fallbackTimeZone: tz)
        XCTAssertEqual(timedEntries.count, 6)
        XCTAssertEqual(Set(timedEntries.map(\.id)).count, 6)
        guard case .sun(.sunrise, let srLabel, _) = timedEntries[0], srLabel == "06:48" else {
            return XCTFail("Expected sunrise 06:48 at index 0")
        }
        guard case .workout(_, let w0Time, _, let w0Symbol, _, let w0Mins) = timedEntries[1],
              w0Time == "07:20", w0Symbol == "figure.strengthtraining.traditional", w0Mins == 30 else {
            return XCTFail("Expected morning strength workout at index 1")
        }
        guard case .window(let e2) = timedEntries[2], e2.id == w1.id else { return XCTFail("Expected first window at index 2") }
        guard case .sun(.sunset, let ssLabel, _) = timedEntries[3], ssLabel == "17:01" else { return XCTFail("Expected sunset 17:01 at index 3") }
        guard case .workout(_, let w4Time, _, let w4Symbol, _, let w4Mins) = timedEntries[4],
              w4Time == "18:30", w4Symbol == "figure.run", w4Mins == 40 else {
            return XCTFail("Expected evening running workout at index 4")
        }
        guard case .window(let e5) = timedEntries[5], e5.id == w2.id else { return XCTFail("Expected second window at index 5") }

        // 1a. Before sunrise occurs (e.g. 06:00 on the same day), neither sunrise nor sunset may appear.
        let tBeforeSunrise = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 6, minute: 0)))
        let beforeSunriseEntries = TimelinePresentation.spineEntries(
            windows: [w1],
            dayContext: timedContext,
            now: tBeforeSunrise,
            fallbackTimeZone: tz
        )
        XCTAssertFalse(beforeSunriseEntries.contains {
            if case .sun = $0 { return true }
            return false
        }, "Future sunrise and sunset must stay hidden until their wall-clock timestamps occur.")

        // 1b. Between sunrise and sunset (e.g. 14:45), sunrise appears while future sunset stays hidden.
        let tBeforeSunset = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 14, minute: 45)))
        let beforeSunsetEntries = TimelinePresentation.spineEntries(
            windows: [w1],
            dayContext: timedContext,
            now: tBeforeSunset,
            fallbackTimeZone: tz
        )
        XCTAssertTrue(beforeSunsetEntries.contains {
            if case .sun(.sunrise, "06:48", _) = $0 { return true }
            return false
        }, "Occurred sunrise must appear once sunrise <= now.")
        XCTAssertFalse(beforeSunsetEntries.contains {
            if case .sun(.sunset, _, _) = $0 { return true }
            return false
        }, "Future sunset must stay hidden until sunset <= now.")

        // 2. Ambient Exercise ring minutes without HKWorkout sessions fall back to bottom "全天" row; nil sunrise omits sunrise cleanly.
        let ringOnlyContext = TimelineDayContext(
            dayKey: "2026-12-20",
            weather: DayWeatherSummary(symbolName: "cloud.snow.fill", conditionCode: "snow", highCelsius: 5, lowCelsius: 1),
            sun: DaySunSummary(sunrise: nil, sunset: tSunset, timezoneOffsetSeconds: 28_800, source: "local_noaa"),
            exercise: DayExerciseSummary(totalMinutes: 15, workoutCount: 0, workouts: []),
            updatedAt: t2,
            isFinalized: true
        )

        let ringEntries = TimelinePresentation.spineEntries(windows: [w1, w2], dayContext: ringOnlyContext, now: t2, fallbackTimeZone: tz)
        XCTAssertEqual(ringEntries.count, 4)
        guard case .window(let r0) = ringEntries[0], r0.id == w1.id else { return XCTFail("Expected first window at index 0") }
        guard case .sun(.sunset, let r1Label, _) = ringEntries[1], r1Label == "17:01" else { return XCTFail("Expected sunset 17:01 at index 1") }
        guard case .window(let r2) = ringEntries[2], r2.id == w2.id else { return XCTFail("Expected second window at index 2") }
        guard case .exercise(let minutes, let count) = ringEntries[3], minutes == 15, count == 0 else {
            return XCTFail("Expected all-day exercise fallback at index 3")
        }

        // 3. Empty-day (no transcripts) with simultaneous workouts preserves deterministic order and unique IDs.
        let simultaneousContext = TimelineDayContext(
            dayKey: "2026-12-20",
            weather: nil,
            sun: DaySunSummary(sunrise: tSunrise, sunset: tSunset, timezoneOffsetSeconds: 28_800, source: "local_noaa"),
            exercise: DayExerciseSummary(
                totalMinutes: 50,
                workoutCount: 2,
                workouts: [
                    DayWorkoutItem(startAt: tEveningWorkout, durationMinutes: 30, activityType: "running", timezoneOffsetSeconds: 28_800),
                    DayWorkoutItem(startAt: tEveningWorkout, durationMinutes: 20, activityType: "cycling", timezoneOffsetSeconds: 28_800),
                ]
            ),
            updatedAt: t2,
            isFinalized: false
        )
        let emptyDayEntries = TimelinePresentation.spineEntries(windows: [], dayContext: simultaneousContext, now: t2, fallbackTimeZone: tz)
        XCTAssertEqual(emptyDayEntries.count, 4)
        XCTAssertEqual(Set(emptyDayEntries.map(\.id)).count, 4)
        guard case .sun(.sunrise, let srEmptyLabel, _) = emptyDayEntries[0], srEmptyLabel == "06:48" else {
            return XCTFail("Expected sunrise first on empty day")
        }
        guard case .sun(.sunset, let sLabel, _) = emptyDayEntries[1], sLabel == "17:01" else {
            return XCTFail("Expected sunset second on empty day")
        }
        guard case .workout(_, let firstTime, _, let firstSymbol, _, let firstMins) = emptyDayEntries[2],
              firstTime == "18:30", firstSymbol == "figure.outdoor.cycle", firstMins == 20 else {
            return XCTFail("Expected cycling workout before running on identical timestamp")
        }
        guard case .workout(_, let secondTime, _, let secondSymbol, _, let secondMins) = emptyDayEntries[3],
              secondTime == "18:30", secondSymbol == "figure.run", secondMins == 30 else {
            return XCTFail("Expected running workout second on identical timestamp")
        }

        // 4. Completely empty day (no windows, weather, or exercise) hides solar anchors so blank days stay clean.
        let blankContext = TimelineDayContext(
            dayKey: "2026-12-20",
            weather: nil,
            sun: DaySunSummary(sunrise: tSunrise, sunset: tSunset, timezoneOffsetSeconds: 28_800, source: "local_noaa"),
            exercise: nil,
            updatedAt: t2,
            isFinalized: false
        )
        let blankDayEntries = TimelinePresentation.spineEntries(windows: [], dayContext: blankContext, now: t2, fallbackTimeZone: tz)
        XCTAssertTrue(blankDayEntries.isEmpty, "Blank day without windows/weather/exercise must not emit lone solar anchors.")

        // 5. Early-only day collapsed (`windows: []`, `hasAnyWindows: true`) without weather/exercise still keeps occurred solar anchors.
        let earlyOnlyCollapsedEntries = TimelinePresentation.spineEntries(
            windows: [],
            dayContext: blankContext,
            hasAnyWindows: true,
            now: t2,
            fallbackTimeZone: tz
        )
        XCTAssertEqual(earlyOnlyCollapsedEntries.count, 2)
        guard case .sun(.sunrise, "06:48", _) = earlyOnlyCollapsedEntries[0],
              case .sun(.sunset, "17:01", _) = earlyOnlyCollapsedEntries[1] else {
            return XCTFail("Expected sunrise and sunset preserved when early-only recordings are collapsed")
        }

        // 6. Identical timestamp tie-breaker orders solar anchor (0) before workout (1) before transcript window (2).
        let tieContext = TimelineDayContext(
            dayKey: "2026-12-20",
            weather: nil,
            sun: DaySunSummary(sunrise: w1.id.start, sunset: nil, timezoneOffsetSeconds: 28_800, source: "local_noaa"),
            exercise: DayExerciseSummary(
                totalMinutes: 20,
                workoutCount: 1,
                workouts: [DayWorkoutItem(startAt: w1.id.start, durationMinutes: 20, activityType: "running", timezoneOffsetSeconds: 28_800)]
            ),
            updatedAt: t2,
            isFinalized: false
        )
        let tieEntries = TimelinePresentation.spineEntries(windows: [w1], dayContext: tieContext, now: t2, fallbackTimeZone: tz)
        XCTAssertEqual(tieEntries.count, 3)
        guard case .sun(.sunrise, _, _) = tieEntries[0],
              case .workout = tieEntries[1],
              case .window(let tiedWindow) = tieEntries[2], tiedWindow.id == w1.id else {
            return XCTFail("Expected sun < workout < window priority order on identical timestamp")
        }
    }

    func testCompactReportStylesInlineCodeAndPreservesCharactersAndEmphasis() throws {
        let source = """
        ### iOS / TestFlight `v1.0.13`

        已触发 [`v1.0.13`](https://example.com/release)（Build 197），**审核通过**后 ***自动同步*** *`italicCode`* `versions.json`。

        > 引用 `quoteCode` 与 **引用加粗**

        - 列表 `listCode`

        ```bash
        swift test
        ```
        """
        let document = try MarkdownDocument(source)
        XCTAssertEqual(document.blocks.count, 5)

        let codeBg = Color.black.opacity(0.048)

        let headingBlock = document.blocks[0]
        XCTAssertEqual(headingBlock.headingLevel, 3)
        let styledHeading = MarkdownReadingView.styledCompactAttributedText(
            headingBlock.text,
            headingLevel: headingBlock.headingLevel,
            bodySize: 14.5,
            codeSize: 12.5,
            codeBackground: codeBg
        )
        XCTAssertEqual(String(styledHeading.characters), headingBlock.plainText)
        let headingCodeRuns = styledHeading.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
        XCTAssertEqual(headingCodeRuns.count, 1)
        XCTAssertEqual(headingCodeRuns.first?.backgroundColor, codeBg)
        XCTAssertEqual(headingCodeRuns.first?.font, .system(size: 12.5, weight: .medium, design: .monospaced))

        let bodyBlock = document.blocks[1]
        XCTAssertNil(bodyBlock.headingLevel)
        let styledBody = MarkdownReadingView.styledCompactAttributedText(
            bodyBlock.text,
            headingLevel: nil,
            bodySize: 14.5,
            codeSize: 12.5,
            codeBackground: codeBg
        )
        XCTAssertEqual(String(styledBody.characters), bodyBlock.plainText)
        let bodyCodeRuns = styledBody.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
        XCTAssertEqual(bodyCodeRuns.count, 2)
        for run in bodyCodeRuns {
            XCTAssertEqual(run.backgroundColor, codeBg)
            XCTAssertNotNil(run.font)
        }
        let linkRuns = styledBody.runs.filter { $0.link == URL(string: "https://example.com/release") }
        XCTAssertEqual(linkRuns.count, 1)
        let italicCodeRuns = bodyCodeRuns.filter { $0.inlinePresentationIntent?.contains(.emphasized) == true }
        XCTAssertEqual(italicCodeRuns.count, 1)
        XCTAssertEqual(italicCodeRuns.first?.font, Font.system(size: 12.5, weight: .regular, design: .monospaced).italic())

        var syntheticLinkedCode = AttributedString("v1.0.13")
        syntheticLinkedCode.inlinePresentationIntent = .code
        syntheticLinkedCode.link = URL(string: "https://example.com/release")
        let styledLinkedCode = MarkdownReadingView.styledCompactAttributedText(
            syntheticLinkedCode,
            headingLevel: nil,
            bodySize: 14.5,
            codeSize: 12.5,
            codeBackground: codeBg
        )
        XCTAssertEqual(styledLinkedCode.runs.first?.link, URL(string: "https://example.com/release"))
        XCTAssertEqual(styledLinkedCode.runs.first?.backgroundColor, codeBg)
        XCTAssertEqual(styledLinkedCode.runs.first?.font, .system(size: 12.5, weight: .regular, design: .monospaced))

        let plainTextRuns = styledBody.runs.filter { $0.inlinePresentationIntent?.contains(.code) != true }
        XCTAssertTrue(plainTextRuns.allSatisfy { $0.backgroundColor == nil })
        let boldRuns = styledBody.runs.filter {
            let intent = $0.inlinePresentationIntent ?? []
            return intent.contains(.stronglyEmphasized) && !intent.contains(.code)
        }
        XCTAssertGreaterThanOrEqual(boldRuns.count, 2)
        XCTAssertTrue(boldRuns.allSatisfy { $0.font != nil })

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let renderer = ImageRenderer(
                content: MarkdownReadingView(
                    markdown: source,
                    accessibilityID: "test.compactReport",
                    style: .compactReport
                )
                .frame(width: 353)
                .padding(.horizontal, 20)
                .background(MoMoPalette.canvas)
                .environment(\.colorScheme, scheme)
                .environment(\.dynamicTypeSize, .large)
            )
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertGreaterThan(image.size.height, 80)
        }
    }
}
