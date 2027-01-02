import Foundation
import XCTest
@testable import MoMoArchive
import MoMoContracts
import MoMoRecording
import SwiftUI
import Observation
import UIKit
import Vision
@testable import MoMoAgent

@MainActor
final class TimelineDateNavigationTests: XCTestCase {
    func testUnchangedRefreshReusesTheDayUntilArchiveContentChanges() async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let day = TimelineDay(Date())
        let model = TimelineModel(archive: archive, configurationFingerprint: nil)
        let firstAt = day.date().addingTimeInterval(9 * 3_600)
        try await receive(archive, root: root, at: firstAt, offset: TimeZone.current.secondsFromGMT(for: firstAt))
        await model.load(day)
        let initialBuilds = await archive.timelineDayBuildCount
        for _ in 0..<8 { await model.refresh() }
        let unchangedBuilds = await archive.timelineDayBuildCount
        XCTAssertEqual(unchangedBuilds, initialBuilds, "Status refreshes must not rebuild unchanged date content.")
        let secondAt = day.date().addingTimeInterval(11 * 3_600)
        try await receive(archive, root: root, at: secondAt, offset: TimeZone.current.secondsFromGMT(for: secondAt))
        await model.refresh()
        let changedBuilds = await archive.timelineDayBuildCount
        XCTAssertEqual(changedBuilds, initialBuilds + 1)
        XCTAssertEqual(model.listWindows[day]?.count, 2)
        XCTAssertEqual(model.listWindows[day]?.map(\.id.start), model.listWindows[day]?.map(\.id.start).sorted())
    }

    func testCancelledQueuedDayDoesNotBlockAnImmediateReturnToThatDay() async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let day = TimelineDay(Date()), model = TimelineModel(archive: archive, configurationFingerprint: nil)
        let at = day.date().addingTimeInterval(9 * 3_600)
        try await receive(archive, root: root, at: at, offset: TimeZone.current.secondsFromGMT(for: at))
        let baseline = await archive.timelineDayBuildCount
        let entered = expectation(description: "Archive busy before navigation")
        let release = DispatchSemaphore(value: 0)
        let holding = Task.detached { try await archive.holdTimelineDateRead(entered: entered, release: release) }
        defer { release.signal() }
        await fulfillment(of: [entered], timeout: 3)
        let first = Task { await model.load(day) }
        try await waitForLoading(model, day: day)
        first.cancel()
        try await Task.sleep(for: .milliseconds(30))
        let returned = Task { await model.load(day) }
        try await Task.sleep(for: .milliseconds(30))
        release.signal()
        try await holding.value
        await first.value
        await returned.value
        let builds = await archive.timelineDayBuildCount
        XCTAssertEqual(builds, baseline + 1, "The cancelled queued read must exit before scanning the archive.")
        XCTAssertEqual(model.snapshots[day]?.count, 1)
        XCTAssertFalse(model.loading.contains(day))
        XCTAssertNil(model.failures[day])
    }

    func testCancellingListReadKeepsTheSharedDetailReadAlive() async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let day = TimelineDay(Date()), model = TimelineModel(archive: archive, configurationFingerprint: nil)
        let at = day.date().addingTimeInterval(9 * 3_600)
        try await receive(archive, root: root, at: at, offset: TimeZone.current.secondsFromGMT(for: at))
        let windows = try await archive.timelineDay(day)
        let id = try XCTUnwrap(windows.first?.id)
        let baseline = await archive.timelineDayBuildCount
        let entered = expectation(description: "Archive busy before shared read")
        let release = DispatchSemaphore(value: 0)
        let holding = Task.detached { try await archive.holdTimelineDateRead(entered: entered, release: release) }
        defer { release.signal() }
        await fulfillment(of: [entered], timeout: 3)
        let list = Task { await model.load(day) }
        try await waitForLoading(model, day: day)
        let detail = Task { try await model.loadWindow(id) }
        try await Task.sleep(for: .milliseconds(30))
        list.cancel()
        try await Task.sleep(for: .milliseconds(30))
        release.signal()
        try await holding.value
        let loaded = try await detail.value
        await list.value
        XCTAssertEqual(loaded?.window.id, id)
        let builds = await archive.timelineDayBuildCount
        XCTAssertEqual(builds, baseline + 1)
        XCTAssertFalse(model.loading.contains(day))
    }

    func testClockOverlapHandlesNestedAndEqualRangesAcrossOffsets() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func window(_ start: Double, _ end: Double, offset: Int) -> TimelineWindow {
            let id = TimelineWindowID(start: base.addingTimeInterval(start - Double(offset)), timezoneOffset: offset)
            return TimelineWindow(id: id, end: base.addingTimeInterval(end - Double(offset)), sources: [], paragraphs: [],
                state: .complete, isFinal: true, isMarked: false, unavailableAudio: false, revision: id.key,
                configurationFingerprint: nil, speechIntervals: [])
        }
        let outer = window(0, 3_600, offset: 0)
        let inner = window(600, 900, offset: 3_600)
        let same = window(600, 900, offset: 7_200)
        let separate = window(7_200, 7_800, offset: 0)
        XCTAssertEqual(TimelineDate.repeatedClockRanges(in: [separate, inner, outer, same]), [outer.id, inner.id, same.id])
        let mixed = (0..<160).map { index in
            let start = Double((index * 97) % 1_000) * 60
            return window(start, start + Double((index * 31) % 100) * 60,
                offset: [0, 3_600, -3_600, 19_800][index % 4])
        }
        var expected: Set<TimelineWindowID> = []
        for (index, value) in mixed.enumerated() {
            let start = floor((value.id.start.timeIntervalSince1970 + Double(value.id.timezoneOffset)) / 60)
            let end = floor((value.end.timeIntervalSince1970 + Double(value.id.timezoneOffset)) / 60)
            for other in mixed.dropFirst(index + 1) where value.id.timezoneOffset != other.id.timezoneOffset {
                let otherStart = floor((other.id.start.timeIntervalSince1970 + Double(other.id.timezoneOffset)) / 60)
                let otherEnd = floor((other.end.timeIntervalSince1970 + Double(other.id.timezoneOffset)) / 60)
                if start <= otherEnd, otherStart <= end { expected.formUnion([value.id, other.id]) }
            }
        }
        XCTAssertEqual(TimelineDate.repeatedClockRanges(in: mixed), expected)
        let many = (0..<12_000).map { window(Double($0) * 120, Double($0) * 120 + 30, offset: 0) }
        let start = ContinuousClock.now
        XCTAssertTrue(TimelineDate.repeatedClockRanges(in: many).isEmpty)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1), "Uniform-offset history must not perform pairwise comparisons.")
    }

    private func waitForLoading(_ model: TimelineModel, day: TimelineDay) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !model.loading.contains(day), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.loading.contains(day))
        try await Task.sleep(for: .milliseconds(30))
    }

    func testTimelineAsyncLoadStartsAtTheDayMasthead() async throws {
        try await assertInitialPosition(preloaded: false)
    }

    func testTimelineCachedDayStartsAtTheDayMasthead() async throws {
        try await assertInitialPosition(preloaded: true)
    }

    func testShortTimelineKeepsHorizontalInsetsAfterAsyncLoad() async throws {
        try await assertInitialPosition(preloaded: false, hours: 17...19)
    }

    func testShortTimelineKeepsHorizontalInsetsWhenCached() async throws {
        try await assertInitialPosition(preloaded: true, hours: 17...19)
    }

    func testHistoricalTimelineKeepsHorizontalInsetsWhenCached() async throws {
        try await assertInitialPosition(preloaded: true, hours: 17...19, dayOffset: -2)
    }

    func testSingleWindowKeepsInsetsInPhoneTabsAfterRefreshAndReturn() async throws {
        try await assertInitialPosition(preloaded: false, hours: 19...19, inTabs: true)
    }

    func testHistoricalShortListKeepsInsetsInPhoneTabsAfterRefreshAndReturn() async throws {
        try await assertInitialPosition(preloaded: true, hours: 17...19, dayOffset: -2, inTabs: true)
    }

    func testHistoricalLongListKeepsInsetsInPhoneTabsAfterRefreshAndReturn() async throws {
        try await assertInitialPosition(preloaded: true, hours: 8...19, dayOffset: -2, inTabs: true)
    }

    private func assertInitialPosition(preloaded: Bool, hours: ClosedRange<Int> = 8...19, dayOffset: Int = 0,
                                       inTabs: Bool = false) async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let day = TimelineDay(Date()).adding(days: dayOffset), base = day.date()
        let yesterday = base.addingTimeInterval(-12 * 3_600)
        try await receive(archive, root: root, at: yesterday, offset: TimeZone.current.secondsFromGMT(for: yesterday))
        for hour in hours {
            let at = base.addingTimeInterval(Double(hour) * 3_600 + (hour == 8 ? 600 : 0))
            try await receive(archive, root: root, at: at, offset: TimeZone.current.secondsFromGMT(for: at))
        }
        let model = LibraryModel(archive: archive, configurationFingerprint: nil)
        model.timeline.select(day)
        if preloaded { await model.refresh() }
        let player = AudioPlaybackController(archive: archive)
        addTeardownBlock { await player.stop() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        let selection = TimelineLayoutTabSelection()
        let library = NavigationStack {
            LibraryView(model: model, playback: player,
                delete: { _ in }, refresh: { await model.refresh() }, canDiscuss: false, discuss: { _ in })
        }.environment(\.colorScheme, .light)
        if inTabs {
            window.rootViewController = UIHostingController(rootView: TimelineLayoutTabs(selection: selection) { library })
        } else {
            window.rootViewController = UIHostingController(rootView: library)
        }
        window.overrideUserInterfaceStyle = .light
        window.makeKeyAndVisible()

        func verticalScrollView(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView,
               scroll.alwaysBounceVertical,
               scroll.contentSize.height > 0,
               scroll.contentSize.width <= scroll.bounds.width + 1,
               scroll.convert(scroll.bounds, to: window).intersection(window.bounds).width > 100 {
                return scroll
            }
            return view.subviews.lazy.compactMap { verticalScrollView(in: $0) }.first
        }
        func visibleText() throws -> String {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image {
                _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate; request.recognitionLanguages = ["zh-Hans", "en-US"]
            try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
            // OCR verifies visible content, not layout: its glyph bounds vary with the
            // recognition model. Insets are measured from UIKit below and from actual
            // row frames in PhoneTimelineJourneyTests.
            let attachment = XCTAttachment(image: image)
            attachment.name = "timeline-entry-\(preloaded ? "cached" : "async")-\(hours.count)-rows"
            attachment.lifetime = .keepAlways
            add(attachment)
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined()
        }
        var scroll: UIScrollView?
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
            scroll = verticalScrollView(in: window)
            if let scroll, model.timeline.listWindows[day]?.count == hours.count,
               abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) < 3 { break }
        } while ContinuousClock.now < deadline
        // Let UIKit finish presenting the hosting window before measuring rendered text.
        try await Task.sleep(for: .milliseconds(500))
        window.layoutIfNeeded()
        let content = try XCTUnwrap(scroll)
        XCTAssertEqual(content.contentOffset.x, -content.adjustedContentInset.left, accuracy: 1,
            "Vertical reading must not shift the page horizontally.")
        XCTAssertEqual(content.contentOffset.y, -content.adjustedContentInset.top, accuracy: 3,
            "A new date starts at its masthead, leaving room for all of that day's stickers.")
        let first = try XCTUnwrap(model.timeline.listWindows[day]?.first)
        XCTAssertTrue(try visibleText().contains(TimelineDate.time(first.id.start, offset: first.id.timezoneOffset)),
            "Read the date in chronological order, without jumping to the newest record.")
        if inTabs {
            for cycle in 0..<2 {
                // Discover older archive pages while the user is reading a different day.
                let older = day.adding(days: -5 - cycle).date().addingTimeInterval(12 * 3_600)
                try await receive(archive, root: root, at: older, offset: TimeZone.current.secondsFromGMT(for: older))
                let priorIDs = model.timeline.listWindows[day, default: []].map(\.id)
                // Late audio joins each visible group and changes its start/identity.
                // This exercises the production reading-position replacement path.
                for hour in hours {
                    let at = base.addingTimeInterval(Double(hour) * 3_600 + (hour == 8 ? 600 : 0) - Double(cycle + 1) * 30)
                    try await receive(archive, root: root, at: at, offset: TimeZone.current.secondsFromGMT(for: at))
                }
                await model.refresh()
                let currentIDs = Set(model.timeline.listWindows[day, default: []].map(\.id))
                XCTAssertEqual(priorIDs.count, hours.count)
                XCTAssertEqual(currentIDs.count, hours.count)
                for prior in priorIDs {
                    let replacement = try XCTUnwrap(model.timeline.currentID(prior))
                    XCTAssertNotEqual(replacement, prior)
                    XCTAssertTrue(currentIDs.contains(replacement))
                }
                try await Task.sleep(for: .milliseconds(500))
                let refreshed = try XCTUnwrap(verticalScrollView(in: window))
                print("TIMELINE_REGROUP rows=\(hours.count) dayOffset=\(dayOffset) cycle=\(cycle) offsetX=\(refreshed.contentOffset.x)")
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image {
                    _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                let attachment = XCTAttachment(image: image)
                attachment.name = "timeline-regrouped-\(hours.count)-rows-cycle-\(cycle)"
                attachment.lifetime = .keepAlways
                add(attachment)
                XCTAssertEqual(refreshed.contentOffset.x, -refreshed.adjustedContentInset.left, accuracy: 1,
                    "Replacing archive groups must not scroll the reading pane horizontally.")
                let readingOffset = refreshed.contentOffset.y
                selection.value = 0
                try await Task.sleep(for: .milliseconds(200))
                selection.value = 1
                try await Task.sleep(for: .milliseconds(500))
                window.layoutIfNeeded()
                let restored = try XCTUnwrap(verticalScrollView(in: window))
                XCTAssertEqual(restored.contentOffset.x, -restored.adjustedContentInset.left, accuracy: 1,
                    "Returning to the transcript tab after refresh must preserve horizontal insets (cycle \(cycle)).")
                XCTAssertEqual(restored.contentOffset.y, readingOffset, accuracy: 3,
                    "Returning to the date must preserve the previous reading position.")
            }
        }
    }

    func testDelayedArchiveRangeRemainsUnknownUntilRealBoundsArrive() async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let today = TimelineDay(Date()), first = today.adding(days: -3)
        let recordedAt = first.date().addingTimeInterval(12 * 3_600)
        try await receive(archive, root: root, at: recordedAt, offset: TimeZone.current.secondsFromGMT(for: recordedAt))
        let model = TimelineModel(archive: archive, configurationFingerprint: nil)
        let entered = expectation(description: "Archive read gate entered")
        let release = DispatchSemaphore(value: 0)
        let holding = Task.detached { try await archive.holdTimelineDateRead(entered: entered, release: release) }
        defer { release.signal() }
        await fulfillment(of: [entered], timeout: 3)
        let loading = Task { await model.load(today) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !model.loading.contains(today), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(model.loading.contains(today))
        XCTAssertNil(model.earliestDay)
        XCTAssertFalse(model.hasLoadedDateRange, "A suspended real archive query is not an empty archive.")
        let unknown = TimelineDateRange(earliestDay: model.earliestDay, hasLoaded: model.hasLoadedDateRange, today: today)
        XCTAssertTrue(unknown.isUnknown)
        XCTAssertTrue(unknown.canRequest(today.adding(days: -1), today: today),
                      "Earlier navigation remains requestable while the real range is loading.")
        XCTAssertFalse(unknown.canRequest(today.adding(days: 1), today: today))

        release.signal()
        try await holding.value
        await loading.value
        XCTAssertTrue(model.hasLoadedDateRange)
        XCTAssertEqual(model.earliestDay, first)
        XCTAssertEqual(model.days, (0...3).map { first.adding(days: $0) })
        let known = TimelineDateRange(earliestDay: model.earliestDay, hasLoaded: model.hasLoadedDateRange, today: today)
        XCTAssertEqual(known, .known(first...today))
        XCTAssertTrue(known.canRequest(first, today: today))
        XCTAssertTrue(known.canRequest(today.adding(days: -1), today: today), "Empty days inside the real range remain reachable.")
        XCTAssertFalse(known.canRequest(first.adding(days: -1), today: today))
        XCTAssertFalse(known.canRequest(today.adding(days: 1), today: today))
    }

    func testFailedRangeQueryCanRetryWithoutClaimingEmptyOrLosingKnownBounds() async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let today = TimelineDay(Date()), first = today.adding(days: -2)
        let recordedAt = first.date().addingTimeInterval(12 * 3_600)
        try await receive(archive, root: root, at: recordedAt, offset: TimeZone.current.secondsFromGMT(for: recordedAt))
        let model = TimelineModel(archive: archive, configurationFingerprint: nil)

        try await archive.hideTimelineDateTable()
        await model.load(today)
        XCTAssertFalse(model.hasLoadedDateRange)
        XCTAssertNil(model.earliestDay)
        XCTAssertNotNil(model.failures[today])
        XCTAssertTrue(model.snapshots.isEmpty)
        try await archive.restoreTimelineDateTable()
        await model.load(today)
        XCTAssertTrue(model.hasLoadedDateRange)
        XCTAssertEqual(model.earliestDay, first)
        XCTAssertNil(model.failures[today])

        try await archive.hideTimelineDateTable()
        await model.load(first)
        XCTAssertNotNil(model.failures[first])
        XCTAssertTrue(model.hasLoadedDateRange, "A refresh failure must preserve previously admitted bounds.")
        XCTAssertEqual(model.earliestDay, first)
        try await archive.restoreTimelineDateTable()
        await model.load(first)
        XCTAssertNil(model.failures[first])
        XCTAssertEqual(model.snapshots[first]?.count, 1, "Recover the actual retained recording after the query fault is removed.")
    }

    func testConfirmedEmptyRangeBecomesNavigableWhenHistoryArrives() async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let today = TimelineDay(Date()), yesterday = today.adding(days: -1)
        let model = TimelineModel(archive: archive, configurationFingerprint: nil)
        await model.load(today)
        XCTAssertTrue(model.hasLoadedDateRange)
        XCTAssertNil(model.earliestDay)
        let empty = TimelineDateRange(earliestDay: model.earliestDay, hasLoaded: model.hasLoadedDateRange, today: today)
        XCTAssertEqual(empty, .empty)
        XCTAssertTrue(empty.canRequest(today, today: today))
        XCTAssertFalse(empty.canRequest(yesterday, today: today))

        let recordedAt = yesterday.date().addingTimeInterval(12 * 3_600)
        try await receive(archive, root: root, at: recordedAt, offset: TimeZone.current.secondsFromGMT(for: recordedAt))
        await model.load(today)
        XCTAssertEqual(model.earliestDay, yesterday)
        XCTAssertTrue(TimelineDateRange(earliestDay: model.earliestDay, hasLoaded: model.hasLoadedDateRange, today: today)
            .canRequest(yesterday, today: today))
    }

    func testFallBackClockLabelsUseRecordedOffsetsWithoutChangingArchiveIdentity() async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let formatter = ISO8601DateFormatter()
        let first = try XCTUnwrap(formatter.date(from: "2026-11-01T05:30:00Z"))
        let repeated = try XCTUnwrap(formatter.date(from: "2026-11-01T06:30:00Z"))
        let later = try XCTUnwrap(formatter.date(from: "2026-11-01T07:30:00Z"))
        try await receive(archive, root: root, at: first, offset: -14_400)
        try await receive(archive, root: root, at: repeated, offset: -18_000)
        try await receive(archive, root: root, at: later, offset: -18_000)
        let day = TimelineDay(first, calendar: TimelineDay.calendar)
        let windows = try await archive.timelineDay(day)
        XCTAssertEqual(windows.count, 3)
        let firstID = TimelineWindowID(start: first, timezoneOffset: -14_400)
        let secondID = TimelineWindowID(start: repeated, timezoneOffset: -18_000)
        let laterID = TimelineWindowID(start: later, timezoneOffset: -18_000)
        XCTAssertEqual(Set(windows.map(\.id)), [firstID, secondID, laterID])
        XCTAssertNotEqual(firstID.key, secondID.key)
        XCTAssertEqual(TimelineDate.repeatedClockRanges(in: windows), [firstID, secondID])
        XCTAssertEqual(TimelineDate.time(first, offset: firstID.timezoneOffset), "01:30")
        XCTAssertEqual(TimelineDate.time(repeated, offset: secondID.timezoneOffset), "01:30")
        XCTAssertEqual(TimelineDate.range(firstID, end: first.addingTimeInterval(0.1)), "01:30 · UTC−04:00")
        XCTAssertEqual(TimelineDate.range(secondID, end: repeated.addingTimeInterval(0.1)), "01:30 · UTC−05:00")
        XCTAssertEqual(TimelineDate.range(laterID, end: later.addingTimeInterval(0.1), includeUTCOffset: false), "02:30")
        let reread = try await archive.timelineDay(day)
        XCTAssertEqual(reread.map(\.id), windows.map(\.id))
        XCTAssertEqual(reread.map(\.sources), windows.map(\.sources))
        let quarterHourOffset = TimelineWindowID(start: Date(timeIntervalSince1970: 0), timezoneOffset: 20_700)
        XCTAssertEqual(TimelineDate.range(quarterHourOffset, end: quarterHourOffset.start), "05:45 · UTC+05:45")
    }

    func testYesterdayShowsReceivedAudioProgressFromTheSameArchiveSnapshot() async throws {
        try await checkReceivedAudioProgress(dayOffset: -1)
    }

    func testTodayShowsRemainingAudioAsTheQueueGrowsAndHidesWhenCaughtUp() async throws {
        try await checkReceivedAudioProgress(dayOffset: 0)
    }

    func testDayPagerNeverStaysSplitBetweenDaysAcrossProgressBannerAndManyDays() async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let today = TimelineDay(Date())
        let yesterday = today.adding(days: -1)
        let earliest = today.adding(days: -25)
        let fingerprint = ContentHash.sha256(Data("day-pager-alignment".utf8))

        for day in [earliest, yesterday] {
            let at = day.date().addingTimeInterval(15 * 3_600)
            let offset = TimeZone.current.secondsFromGMT(for: at)
            try await receive(archive, root: root, at: at, offset: offset, frames: 960_000)
        }
        let todayAt = today.date().addingTimeInterval(15 * 3_600)
        let todayOffset = TimeZone.current.secondsFromGMT(for: todayAt)
        try await receive(archive, root: root, at: todayAt, offset: todayOffset, frames: 960_000)
        while let job = try await archive.claimAnalysisJob(configurationHash: fingerprint) {
            _ = try await archive.commitTranscript(ticket: job, spans: [TranscriptSpan(chunkID: job.chunkID,
                frames: job.manifest.frames, text: "已整理完的历史转录片段。")])
        }
        // Leave an unprocessed recording on today only, so today renders the pending alert row while yesterday does not.
        try await receive(archive, root: root, at: todayAt.addingTimeInterval(3_600), offset: todayOffset, frames: 960_000)

        let model = LibraryModel(archive: archive, configurationFingerprint: fingerprint)
        let player = AudioPlaybackController(archive: archive)
        addTeardownBlock { await player.stop() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            LibraryView(model: model, playback: player,
                delete: { _ in }, refresh: { await model.refresh() }, canDiscuss: false, discuss: { _ in })
        }.environment(\.colorScheme, .light))
        window.overrideUserInterfaceStyle = .light
        window.makeKeyAndVisible()

        func horizontalPager(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView,
               !scroll.alwaysBounceVertical,
               scroll.bounds.width > 300,
               scroll.contentSize.width > scroll.bounds.width * 1.5 {
                return scroll
            }
            return view.subviews.lazy.compactMap { horizontalPager(in: $0) }.first
        }
        func visibleDayPanes(in view: UIView) -> [CGRect] {
            var result: [CGRect] = []
            if let scroll = view as? UIScrollView, scroll.alwaysBounceVertical, scroll.bounds.height > 150 {
                let frame = scroll.convert(scroll.bounds, to: window)
                if frame.intersection(window.bounds).width > 1 {
                    result.append(frame)
                }
            } else {
                for child in view.subviews { result.append(contentsOf: visibleDayPanes(in: child)) }
            }
            return result
        }
        func waitForSingleAlignedPane(stage: String) async throws -> UIScrollView {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                let panes = visibleDayPanes(in: window)
                if let pager = horizontalPager(in: window),
                   model.timeline.days.count == 26,
                   panes.count == 1,
                   abs(panes[0].minX - 24) <= 1,
                   abs(panes[0].maxX - (window.bounds.width - 24)) <= 1 {
                    return pager
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            let panes = visibleDayPanes(in: window)
            XCTFail("Day pager did not settle on a single aligned page (\(stage)): panes=\(panes), selected=\(model.timeline.selectedDay)")
            throw CancellationError()
        }

        let pager = try await waitForSingleAlignedPane(stage: "initial-26-day-entry")
        XCTAssertEqual(model.timeline.selectedDay, today)
        try await assertProgressText(in: window, contains: "转录较慢", expectedOccurrences: 1, excludes: ["%", "原音已安全", "有声优先"], name: "pager-initial-today")
        func hasAccessibilityID(_ id: String, in view: UIView) -> Bool {
            if view.accessibilityIdentifier == id { return true }
            return view.subviews.contains { hasAccessibilityID(id, in: $0) }
        }
        XCTAssertFalse(hasAccessibilityID("timeline.alertBanner", in: window), "Top L2 alert banner must not render on timeline page.")

        // Simulate a swipe interrupted mid-page (45% yesterday / 55% today, matching the 181pt split).
        let todayAlignedX = pager.contentOffset.x
        pager.setContentOffset(CGPoint(x: max(0, todayAlignedX - 181), y: 0), animated: false)
        window.layoutIfNeeded()
        XCTAssertGreaterThan(visibleDayPanes(in: window).count, 1, "Precondition: viewport is split across two days.")

        _ = try await waitForSingleAlignedPane(stage: "recover-from-mid-page-split")
        XCTAssertEqual(model.timeline.selectedDay, today)
    }

    func testReadingPreferenceRefreshKeepsSelectedNaturalDay() async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let day = TimelineDay(Date()).adding(days: -2)
        let at = day.date().addingTimeInterval(2 * 3_600)
        try await receive(archive, root: root, at: at, offset: TimeZone.current.secondsFromGMT(for: at))
        let model = LibraryModel(archive: archive, configurationFingerprint: nil)
        model.timeline.select(day)
        await model.timeline.load(day)
        let before = model.timeline.listWindows[day]
        model.timeline.handleDayBoundaryChanged()
        XCTAssertEqual(model.timeline.selectedDay, day)
        XCTAssertEqual(model.timeline.listWindows[day], before, "Keep mounted content while refreshing.")
        await model.timeline.refresh()
        XCTAssertEqual(model.timeline.selectedDay, day)
        XCTAssertFalse(model.timeline.listWindows[day, default: []].isEmpty)
        let preceding = try await archive.timelineDay(day.adding(days: -1))
        XCTAssertTrue(preceding.isEmpty)
    }

    private func checkReceivedAudioProgress(dayOffset: Int) async throws {
        let root = temporaryRoot()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let archive = try ArchiveStore(rootURL: root, receiverDeviceID: UUID())
        let day = TimelineDay(Date()).adding(days: dayOffset)
        let at = day.date().addingTimeInterval(12 * 3_600)
        let offset = TimeZone.current.secondsFromGMT(for: at)
        try await receive(archive, root: root, at: at, offset: offset, frames: 960_000)
        try await receive(archive, root: root, at: at.addingTimeInterval(120), offset: offset, frames: 960_000)
        let fingerprint = ContentHash.sha256(Data("day-progress-ui".utf8))
        let claimed = try await archive.claimAnalysisJob(configurationHash: fingerprint)
        let job = try XCTUnwrap(claimed)
        _ = try await archive.commitTranscript(ticket: job, spans: [TranscriptSpan(chunkID: job.chunkID,
            frames: job.manifest.frames, text: "这是用于验证昨日整理进度的独立测试录音。")])
        let model = LibraryModel(archive: archive, configurationFingerprint: fingerprint)
        await model.refresh()
        model.timeline.select(day)
        await model.timeline.load(day)
        XCTAssertEqual(model.timeline.processingProgress[day]?.received, 120)
        XCTAssertEqual(model.timeline.processingProgress[day]?.processed, 60)
        let player = AudioPlaybackController(archive: archive)
        addTeardownBlock { await player.stop() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            LibraryView(model: model, playback: player,
                delete: { _ in }, refresh: { await model.refresh() }, canDiscuss: false, discuss: { _ in })
        }.environment(\.colorScheme, .light))
        window.overrideUserInterfaceStyle = .light
        window.makeKeyAndVisible()
        if dayOffset == 0 {
            // Readable text with an absorbed pending hole stays quiet (L0): no top progress bar, keeps duration.
            try await assertProgressText(in: window, contains: "独立测试录音", excludes: ["等待转录", "%", "补传"],
                name: "today-processing-silent-absorbed")
            try await receive(archive, root: root, at: at.addingTimeInterval(240), offset: offset, frames: 960_000)
            await model.refresh()
            await model.timeline.load(day)
            try await assertProgressText(in: window, contains: "独立测试录音", excludes: ["等待转录", "%", "补传"],
                name: "today-processing-new-arrival-silent")
            while let job = try await archive.claimAnalysisJob(configurationHash: fingerprint) {
                _ = try await archive.commitTranscript(ticket: job, spans: [TranscriptSpan(chunkID: job.chunkID,
                    frames: job.manifest.frames, text: "新的录音已经整理完成。")])
            }
            await model.refresh()
            await model.timeline.load(day)
            XCTAssertEqual(model.timeline.processingProgress[day]?.remaining, 0)
            try await assertProgressText(in: window, contains: "今天", excludes: ["等待转录", "%", "后台整理"],
                name: "today-processing-complete")
        } else {
            // Yesterday's backfill stays completely silent (L0): no percentage bar or backfill banners.
            try await assertProgressText(in: window, contains: "独立测试录音", excludes: ["50%", "等待转录", "补传"],
                name: "yesterday-processing-silent")
        }
    }

    private func assertProgressText(in window: UIWindow, contains expected: String, expectedOccurrences: Int? = nil, excludes: [String], name: String) async throws {
        var visible = false
        var text = ""
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate; request.recognitionLanguages = ["zh-Hans", "en-US"]
            try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
            text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined()
                .replacingOccurrences(of: " ", with: "")
            let countMatches: Bool = if let expectedOccurrences {
                text.components(separatedBy: expected).count - 1 == expectedOccurrences
            } else {
                text.contains(expected)
            }
            visible = countMatches && !excludes.contains(where: { text.contains($0) })
            if visible {
                let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways
                add(attachment)
            }
        } while !visible && ContinuousClock.now < deadline
        XCTAssertTrue(visible, "Expected \(expected) (occurrences=\(String(describing: expectedOccurrences))), excluding \(excludes); rendered: \(text)")
    }

    private func makeParagraph(at date: Date, text: String, speaker: String? = nil) -> TimelineParagraph {
        TimelineParagraph(
            source: SourceReference(sessionID: UUID(), spanID: UUID(), transcriptVersion: 1, generation: 1),
            text: text,
            recordedAt: date,
            audioAvailable: true,
            speaker: speaker
        )
    }

    private func makeWindow(
        start: Date,
        offset: Int = 8 * 3_600,
        span: TimeInterval,
        state: TimelineProcessingState = .complete,
        sources: [TimelineAudioSource] = [],
        paragraphs: [TimelineParagraph] = [],
        speech: TimeInterval = 0
    ) -> TimelineWindow {
        TimelineWindow(
            id: TimelineWindowID(start: start, timezoneOffset: offset),
            end: start.addingTimeInterval(span),
            sources: sources,
            paragraphs: paragraphs,
            state: state,
            isFinal: state == .complete || state == .failed,
            isMarked: false,
            unavailableAudio: false,
            revision: UUID().uuidString,
            configurationFingerprint: nil,
            speechIntervals: speech > 0 ? [DateInterval(start: start, duration: speech)] : []
        )
    }

    func testTimelineRowTrailingLabelOmitsEndClock() throws {
        let start = Date(timeIntervalSince1970: 1_798_032_840) // 21:34 +08:00
        let shortSource = TimelineAudioSource(
            sessionID: UUID(), generation: 1, epochID: UUID(),
            frames: try FrameRange(start: 0, count: 1_440_000), // 90s @ 16kHz -> "2m"
            timebaseHz: 16_000, wallClockAnchor: start
        )
        let partialLong = makeWindow(
            start: start, span: 30 * 60, state: .failed,
            paragraphs: [makeParagraph(at: start, text: "已转出的一段可读文本")]
        )
        let readableWithPendingHole = makeWindow(
            start: start, span: 37 * 60, state: .waitingForTranscription,
            paragraphs: [makeParagraph(at: start, text: "已转出的对话正文")],
            speech: 10 * 60
        )
        let readableWithPendingHoleAndAudio = makeWindow(
            start: start, span: 37 * 60, state: .waitingForTranscription,
            paragraphs: [
                TimelineParagraph(
                    source: SourceReference(sessionID: UUID(), spanID: UUID(), transcriptVersion: 1, generation: 1),
                    text: "已转出的对话正文，持续到第 22 分钟。",
                    recordedAt: start,
                    audioAvailable: true,
                    audioSource: TimelineAudioSource(
                        sessionID: UUID(),
                        generation: 1,
                        epochID: UUID(),
                        frames: try FrameRange(start: 0, count: 22 * 60 * 16_000),
                        timebaseHz: 16_000,
                        wallClockAnchor: start
                    )
                )
            ],
            speech: 10 * 60
        )
        let longSpanWithAudio = makeWindow(
            start: start,
            span: 329 * 60, // 5h29m
            paragraphs: [
                TimelineParagraph(
                    source: SourceReference(sessionID: UUID(), spanID: UUID(), transcriptVersion: 1, generation: 1),
                    text: "全程跨度 5h29m，净说话 2h25m。",
                    recordedAt: start,
                    audioAvailable: true,
                    audioSource: TimelineAudioSource(
                        sessionID: UUID(),
                        generation: 1,
                        epochID: UUID(),
                        frames: try FrameRange(start: 0, count: 329 * 60 * 16_000),
                        timebaseHz: 16_000,
                        wallClockAnchor: start
                    )
                )
            ],
            speech: 145 * 60 // 2h25m net speech
        )
        let cases: [(TimelineWindow, Bool, String?)] = [
            (makeWindow(start: start, span: 30 * 60, speech: 7 * 60), false, "30m"),
            (makeWindow(start: start, span: 31, speech: 31), false, "31s"),
            (makeWindow(start: start, span: 30 * 60), false, nil),
            (partialLong, false, String(localized: "部分未完成")),
            // Single audio-less paragraph with pending tail must NOT inflate to 37m un-transcribed span; falls back to 10m speech.
            (readableWithPendingHole, false, "10m"),
            // Readable audio spanning 22m + pending tail to 37m reports readable span 22m (matching left end clock).
            (readableWithPendingHoleAndAudio, false, "22m"),
            (longSpanWithAudio, false, "5h29m"),
            (makeWindow(start: start, span: 30 * 60, state: .waitingForTranscription, sources: [shortSource]), true, "2m"),
            (makeWindow(start: start, span: 128 * 60, state: .waitingForTranscription), true, "2h08m"),
            (makeWindow(start: start, span: 0, state: .waitingForTranscription), true, nil),
        ]
        for (window, isStatusOnly, expected) in cases {
            let status = TimelinePresentation.status(window)
            let label = TimelinePresentation.trailingLabel(for: window, status: status, isStatusOnly: isStatusOnly)
            XCTAssertEqual(label, expected)
            XCTAssertFalse(label?.contains("至") == true)
        }
        // Detail view header formats net speech duration (`说话约 2 小时 25 分钟`) independently of list span (`5h29m`).
        XCTAssertEqual(TimelineDate.duration(longSpanWithAudio.speechDuration), String(localized: "2 小时 25 分钟"))
    }

    func testTimelineV2SpanAndL0L2PendingStates() throws {
        // 14:50 +08:00
        let t1450 = Date(timeIntervalSince1970: 1_798_095_000)
        let t1527 = t1450.addingTimeInterval(37 * 60)
        let t1529 = t1450.addingTimeInterval(39 * 60)

        // 1. V2 span end clock uses latest readable utterance end time (15:27), ignoring un-transcribed tail padding,
        //    and stays nil for short (<5m) recordings.
        let longParagraphs = (0..<7).map { idx in
            let pStart = t1450.addingTimeInterval(Double(idx * 6 * 60))
            let src = TimelineAudioSource(
                sessionID: UUID(), generation: 1, epochID: UUID(),
                frames: try! FrameRange(start: 0, count: 60 * 16_000),
                timebaseHz: 16_000, wallClockAnchor: pStart
            )
            return TimelineParagraph(
                source: SourceReference(sessionID: src.sessionID, spanID: UUID(), transcriptVersion: 1, generation: 1),
                text: "这是第 \(idx + 1) 段已转出正文内容。",
                recordedAt: pStart, audioAvailable: true, speaker: "我", attribution: nil, audioSource: src
            )
        }
        let w1450 = TimelineWindow(
            id: TimelineWindowID(start: t1450, timezoneOffset: 28_800),
            end: t1450.addingTimeInterval(40 * 60),
            sources: [],
            paragraphs: longParagraphs,
            state: .waitingForTranscription,
            isFinal: false,
            isMarked: false,
            unavailableAudio: false,
            revision: UUID().uuidString,
            configurationFingerprint: nil,
            speechIntervals: [DateInterval(start: t1450, duration: 10 * 60)]
        )
        XCTAssertEqual(TimelinePresentation.spanEndClock(for: w1450), TimelineDate.time(t1527, offset: 28_800))

        // Preview must NOT include "最新 · " prefix even for long active unsummarized windows.
        let previewText = TimelinePresentation.preview(w1450, summary: nil)
        XCTAssertFalse(previewText.contains("最新"))
        XCTAssertTrue(previewText.contains("第 7 段"))

        // Short recording (<5m) keeps single timestamp (nil end clock).
        let shortWindow = makeWindow(
            start: t1450.addingTimeInterval(-35 * 60),
            span: 18,
            paragraphs: [makeParagraph(at: t1450.addingTimeInterval(-35 * 60), text: "短录音测试")],
            speech: 18
        )
        XCTAssertNil(TimelinePresentation.spanEndClock(for: shortWindow))

        // 2. Bug 2 + L0: historical pending hole (15:06-15:08) ending <= latestTranscribedEnd (15:27)
        //    and likely-silent pending slices are silently omitted.
        let hole1506 = makeWindow(start: t1450.addingTimeInterval(16 * 60), span: 2 * 60, state: .waitingForTranscription)
        var silentTail = makeWindow(start: t1529.addingTimeInterval(-30), span: 20, state: .waitingForTranscription)
        silentTail.isLikelySilentPending = true

        let normalEntries = TimelinePresentation.spineEntries(
            windows: [shortWindow, w1450, hole1506, silentTail],
            dayContext: nil,
            isMacDisconnected: false,
            now: t1529
        )
        XCTAssertEqual(normalEntries.count, 2, "Historical pending hole & likely-silent slice must be L0 silent.")

        // 3. L1: freshly spoken live tail (online, <=5m old) renders as calm live row.
        let liveTail1528 = makeWindow(start: t1529.addingTimeInterval(-45), span: 28, state: .waitingForTranscription)
        let liveEntries = TimelinePresentation.spineEntries(
            windows: [w1450, hole1506, liveTail1528],
            dayContext: nil,
            isMacDisconnected: false,
            now: t1529
        )
        XCTAssertEqual(liveEntries.count, 2)
        if case .window(let tailWin) = liveEntries[1] {
            XCTAssertEqual(tailWin.id, liveTail1528.id)
            XCTAssertEqual(TimelinePresentation.liveTailStatusLabel(for: tailWin), String(localized: "整理中"))
        } else {
            XCTFail("Expected live tail to stay a calm L1 window entry")
        }

        // 4. L2 (Mac disconnected): 3 pending segments collapse into 1 orange alert row on the spine (zero top banner).
        let disc1 = makeWindow(start: t1529, span: 7 * 60, state: .waitingForTranscription)
        let disc2 = makeWindow(start: t1529.addingTimeInterval(8 * 60), span: 6 * 60, state: .waitingForTranscription)
        let disc3 = makeWindow(start: t1529.addingTimeInterval(15 * 60), span: 5 * 60, state: .waitingForTranscription)
        let t1550 = t1529.addingTimeInterval(21 * 60)
        let discEntries = TimelinePresentation.spineEntries(
            windows: [w1450, hole1506, disc1, disc2, disc3],
            dayContext: nil,
            isMacDisconnected: true,
            now: t1550
        )
        XCTAssertEqual(discEntries.count, 2, "3 disconnected pending segments must aggregate into 1 L2 alert row")
        if case .alertPendingGroup(_, let alertWindows, let startClock, let endClock, let label, let dur, _) = discEntries[1] {
            XCTAssertEqual(alertWindows.map(\.id), [disc1.id, disc2.id, disc3.id], "Aggregated L2 group must retain all windows chronologically for playback.")
            XCTAssertEqual(startClock, TimelineDate.time(disc1.id.start, offset: 28_800))
            XCTAssertEqual(endClock, TimelineDate.time(disc3.end, offset: 28_800))
            XCTAssertEqual(label, String(localized: "Mac 未连接 · 待转录"))
            XCTAssertEqual(dur, "18m")
        } else {
            XCTFail("Expected aggregated alertPendingGroup row when Mac is disconnected")
        }

        // 5. L2 (Online stall > 5m): escalates to alertPendingGroup on the spine.
        let stalledOnline = makeWindow(start: t1529, span: 60, state: .waitingForTranscription)
        let tStallNow = t1529.addingTimeInterval(7 * 60)
        let stallEntries = TimelinePresentation.spineEntries(windows: [w1450, stalledOnline], dayContext: nil, isMacDisconnected: false, now: tStallNow)
        if case .alertPendingGroup(_, let stalledWindows, _, _, let stallLabel, let stallDur, _) = stallEntries.last {
            XCTAssertEqual(stalledWindows.map(\.id), [stalledOnline.id])
            XCTAssertEqual(stallLabel, String(localized: "转录较慢"))
            XCTAssertEqual(stallDur, "1m")
        } else {
            XCTFail("Expected online >5m stall to escalate to alertPendingGroup")
        }

        // 6. .waitingForSync honesty: empty preview (enables L1), calm L1 label (stays L1 <5m even when Mac disconnected),
        //    and honest Watch-sync L2 copy once stalled >5m.
        let watchSyncTail = makeWindow(start: t1529.addingTimeInterval(-30), span: 20, state: .waitingForSync)
        XCTAssertEqual(TimelinePresentation.preview(watchSyncTail, summary: nil), "")
        XCTAssertEqual(TimelinePresentation.liveTailStatusLabel(for: watchSyncTail), String(localized: "同步中"))
        let watchFreshEntries = TimelinePresentation.spineEntries(windows: [w1450, watchSyncTail], dayContext: nil, isMacDisconnected: true, now: t1529)
        if case .window(let freshWatchWin) = watchFreshEntries.last {
            XCTAssertEqual(freshWatchWin.id, watchSyncTail.id)
        } else {
            XCTFail("Fresh Watch waitingForSync (<5m) must stay calm L1 even while Mac is disconnected")
        }
        let watchStallNow = watchSyncTail.end.addingTimeInterval(6 * 60)
        let watchOnlyEntries = TimelinePresentation.spineEntries(windows: [w1450, watchSyncTail], dayContext: nil, isMacDisconnected: true, now: watchStallNow)
        if case .alertPendingGroup(_, let grouped, _, _, let statusLabel, _, _) = watchOnlyEntries.last {
            XCTAssertEqual(grouped.map(\.id), [watchSyncTail.id])
            XCTAssertEqual(statusLabel, String(localized: "待手表同步"))
        } else {
            XCTFail("Expected Watch waitingForSync L2 group")
        }
        let mixedDiscEntries = TimelinePresentation.spineEntries(windows: [w1450, watchSyncTail, disc1], dayContext: nil, isMacDisconnected: true, now: t1550)
        if case .alertPendingGroup(_, _, _, _, let mixedLabel, _, _) = mixedDiscEntries.last {
            XCTAssertEqual(mixedLabel, String(localized: "Mac 未连接 · 待同步与转录"))
        } else {
            XCTFail("Expected disconnected mixed alertPendingGroup")
        }
        let onlineMixedEntries = TimelinePresentation.spineEntries(windows: [w1450, watchSyncTail, disc1], dayContext: nil, isMacDisconnected: false, now: t1550)
        if case .alertPendingGroup(_, _, _, _, let onlineMixedLabel, _, _) = onlineMixedEntries.last {
            XCTAssertEqual(onlineMixedLabel, String(localized: "待同步与转录"))
        } else {
            XCTFail("Expected online mixed alertPendingGroup")
        }
        XCTAssertEqual(TimelinePresentation.explanation(disc1), String(localized: "等待 Mac 转录"))
        XCTAssertEqual(TimelinePresentation.explanation(watchSyncTail), String(localized: "等待手表同步原音"))
        let failedEmpty = makeWindow(start: t1529, span: 60, state: .failed)
        XCTAssertEqual(TimelinePresentation.explanation(failedEmpty), String(localized: "未能生成文字"))
        let failedPartial = makeWindow(start: t1529, span: 60, state: .failed, paragraphs: [makeParagraph(at: t1529, text: "已有文字")])
        XCTAssertEqual(TimelinePresentation.explanation(failedPartial), String(localized: "部分文字未能生成"))

        // 7. projectDay filters L0 silent windows BEFORE early/daytime split, tracks hasEarlyAlertPending for fold visibility,
        //    and nextPendingDeadline tracks 5m stall deadline without early/daytime projection overhead.
        let t0200 = t1450.addingTimeInterval(-12 * 3_600 - 50 * 60) // 02:00 +08:00 (early)
        var earlySilent = makeWindow(start: t0200, span: 60, state: .waitingForTranscription)
        earlySilent.isLikelySilentPending = true
        let earlyOnlySilentProjection = TimelinePresentation.projectDay(
            windows: [earlySilent],
            earlyHour: 8,
            isMacDisconnected: false,
            now: t1529
        )
        XCTAssertTrue(earlyOnlySilentProjection.earlyWindows.isEmpty, "L0 silent early windows must not create phantom early fold.")
        XCTAssertTrue(earlyOnlySilentProjection.visibleWindows.isEmpty, "Day with only L0 silent windows must project empty.")
        XCTAssertFalse(earlyOnlySilentProjection.hasEarlyAlertPending)
        XCTAssertNil(TimelinePresentation.nextPendingDeadline(windows: [earlySilent], isMacDisconnected: false, now: t1529))

        let earlyBackfillWithDaytime = TimelinePresentation.projectDay(
            windows: [makeWindow(start: t0200, span: 60, state: .waitingForTranscription), w1450, liveTail1528],
            earlyHour: 8,
            isMacDisconnected: false,
            now: t1529
        )
        XCTAssertTrue(earlyBackfillWithDaytime.earlyWindows.isEmpty, "Historical early backfill before daytime transcript must stay L0 silent.")
        XCTAssertEqual(earlyBackfillWithDaytime.daytimeWindows.count, 2)
        XCTAssertFalse(earlyBackfillWithDaytime.hasEarlyAlertPending)
        XCTAssertEqual(
            TimelinePresentation.nextPendingDeadline(
                windows: [makeWindow(start: t0200, span: 60, state: .waitingForTranscription), w1450, liveTail1528],
                isMacDisconnected: false,
                now: t1529
            ),
            liveTail1528.end.addingTimeInterval(TimelinePresentation.pendingStallThreshold)
        )
        XCTAssertNil(
            TimelinePresentation.nextPendingDeadline(
                windows: [w1450, liveTail1528],
                isMacDisconnected: true,
                now: t1529
            )
        )

        // Edge case: when daytime has only an unreadable failed window (anchorEnd == nil) while early morning
        // has a stalled/disconnected L2 pending window, hasEarlyAlertPending must stay true so the early fold auto-opens.
        let earlyStalled = makeWindow(start: t0200, span: 60, state: .waitingForTranscription)
        let daytimeFailedOnly = makeWindow(start: t1450, span: 60, state: .failed)
        let earlyAlertProjection = TimelinePresentation.projectDay(
            windows: [earlyStalled, daytimeFailedOnly],
            earlyHour: 8,
            isMacDisconnected: false,
            now: t1529
        )
        XCTAssertTrue(earlyAlertProjection.hasEarlyAlertPending, "Early L2 alert must not hide behind a collapsed early fold when anchorEnd is nil.")

        // 8. Slimmed TimelineIssuePresentation copy covers all failure reasons and issue kinds without redundant defensive tails.
        let issueSource = TimelineAudioSource(
            sessionID: UUID(), generation: 1, epochID: UUID(),
            frames: try FrameRange(start: 0, count: 16_000),
            timebaseHz: 16_000, wallClockAnchor: t1529
        )
        func issueExplanation(_ kind: TimelineIssue.Kind, reason: TimelineIssue.FailureReason? = nil) -> String {
            TimelineIssuePresentation(issue: TimelineIssue(kind: kind, source: issueSource, failureReason: reason)).explanation
        }
        XCTAssertEqual(issueExplanation(.transcriptionFailed, reason: .speechProcessing), String(localized: "语音处理未能完成"))
        XCTAssertEqual(issueExplanation(.transcriptionFailed, reason: .audioRead), String(localized: "无法读取这段原音"))
        XCTAssertEqual(issueExplanation(.transcriptionFailed, reason: .archiveStorage), String(localized: "本地存档写入未完成"))
        XCTAssertEqual(issueExplanation(.transcriptionFailed, reason: .unspecified), String(localized: "转录未能完成"))
        XCTAssertEqual(issueExplanation(.transcriptionFailed), String(localized: "转录未能完成"))
        XCTAssertEqual(issueExplanation(.waitingForSync), String(localized: "同步后自动转录"))
        XCTAssertEqual(issueExplanation(.waitingForAnalysis), String(localized: "转录完成后，文字会显示在这里。"))
        XCTAssertEqual(issueExplanation(.waitingForTranscription), String(localized: "转录完成后，文字会显示在这里。"))
        XCTAssertEqual(issueExplanation(.audioUnavailable), String(localized: "原音未同步或已清理"))
        XCTAssertEqual(issueExplanation(.transcriptUnavailable), String(localized: "本地导出文件与记录不一致，恢复后可继续查看。"))
        XCTAssertEqual(TimelinePresentation.preview(failedEmpty, summary: nil), String(localized: "未能生成文字"))
    }

    func testPendingTranscriptionRowAlignsStatusOnLeadingColumnAndTrailingMetaOnRightEdge() async throws {
        let baseStart = Date(timeIntervalSince1970: 1_798_032_840) // 21:34 +08:00
        let shortSource = TimelineAudioSource(
            sessionID: UUID(),
            generation: 1,
            epochID: UUID(),
            frames: try FrameRange(start: 0, count: 1_440_000), // 90s @ 16kHz -> "2m"
            timebaseHz: 16_000,
            wallClockAnchor: baseStart
        )
        let zeroHzSource = TimelineAudioSource(
            sessionID: UUID(),
            generation: 1,
            epochID: UUID(),
            frames: try FrameRange(start: 0, count: 16_000),
            timebaseHz: 0,
            wallClockAnchor: baseStart
        )
        let completedStart = baseStart.addingTimeInterval(-2 * 60) // 21:32 +08:00
        let completedLong = makeWindow(
            start: completedStart,
            span: 20 * 60, // 21:52 +08:00 (>= 15m span)
            paragraphs: [
                makeParagraph(at: completedStart, text: "录音夹杂了家庭起居对话、电影的剧情伏笔与镜头解说，以及试穿穿搭讨论。", speaker: "说话人 1"),
                makeParagraph(at: completedStart.addingTimeInterval(20 * 60), text: "顺便聊了几个镜头调度细节。", speaker: "说话人 2"),
            ],
            speech: 6 * 60
        )
        let completedSummary = "# 居家试衣闲聊与电影影评解说\n\n录音夹杂了家庭起居对话、电影的剧情伏笔与镜头解说，以及试穿穿搭讨论。"

        let shortPending = makeWindow(
            start: baseStart,
            span: 90,
            state: .waitingForTranscription,
            sources: [shortSource, zeroHzSource]
        )
        XCTAssertEqual(TimelinePresentation.recordedDuration(shortPending), 90, accuracy: 0.01)

        let longStart = baseStart.addingTimeInterval(18 * 60) // 21:52 +08:00
        let longPending = makeWindow(
            start: longStart,
            span: 128 * 60, // 00:00 +08:00
            state: .waitingForTranscription
        )
        XCTAssertEqual(TimelinePresentation.recordedDuration(longPending), 0)

        // Compact row height must satisfy 44pt minimum tap target without bloated empty-body spacing.
        let singleRowHost = UIHostingController(rootView: TimelineRow(
            window: shortPending,
            summary: nil,
            status: TimelinePresentation.status(shortPending),
            connected: true,
            continuesFromPrevious: true,
            now: shortPending.end.addingTimeInterval(30)
        ))
        let fitted = singleRowHost.sizeThatFits(in: CGSize(width: 345, height: CGFloat.greatestFiniteMagnitude))
        XCTAssertGreaterThanOrEqual(fitted.height, 44, "Status-only pending row must keep a 44pt tap target.")
        XCTAssertLessThanOrEqual(fitted.height, 52, "Status-only pending row should remain compact.")

        // Travel-day includeUTCOffset must NOT suppress status-only L1 rendering on pure-pending rows.
        let travelPendingHost = UIHostingController(rootView: TimelineRow(
            window: shortPending,
            summary: nil,
            status: TimelinePresentation.status(shortPending),
            connected: true,
            continuesFromPrevious: true,
            includeUTCOffset: true,
            isMacDisconnected: false,
            now: shortPending.end.addingTimeInterval(30)
        ))
        let travelFitted = travelPendingHost.sizeThatFits(in: CGSize(width: 345, height: CGFloat.greatestFiniteMagnitude))
        XCTAssertLessThanOrEqual(travelFitted.height, 52, "Travel-day pure-pending row must stay status-only compact.")

        // All 37 curated SF Symbols must resolve natively on iOS and invalid/legacy icons fall back safely.
        XCTAssertEqual(TranscriptIconCatalog.orderedSymbols.count, 37)
        for sym in TranscriptIconCatalog.orderedSymbols {
            XCTAssertNotNil(UIImage(systemName: sym), "Whitelisted SF Symbol \(sym) must exist natively on iOS")
            XCTAssertEqual(TranscriptIconCatalog.resolve(sym).symbolName, sym)
        }
        XCTAssertEqual(TranscriptIconCatalog.resolve("`Cup.And.Saucer`"), TranscriptIconCatalog.ResolvedIcon(symbolName: "cup.and.saucer", group: .food))
        XCTAssertEqual(TranscriptIconCatalog.resolve("sparkles"), .fallback)
        XCTAssertEqual(TranscriptIconCatalog.resolve("figure.run"), .fallback)
        XCTAssertEqual(TranscriptIconCatalog.resolve(nil), .fallback)

        // Two-density card classification + whisper:
        // >=10m with title+lead -> .summary; <10m or headingless -> .compact; <30s & <=24 chars unsummarized -> .whisper.
        let shortSummarized = makeWindow(
            start: baseStart.addingTimeInterval(25 * 60),
            span: 6 * 60,
            paragraphs: [
                makeParagraph(at: baseStart.addingTimeInterval(25 * 60), text: "确认了帽子颜色和穿搭搭配。", speaker: "我"),
            ],
            speech: 3 * 60
        )
        let shortSummary = "## 穿搭造型与帽子试戴交流\n\n试戴了几款不同帽型并确认配色。"
        let whisperClip = makeWindow(
            start: baseStart.addingTimeInterval(32 * 60),
            span: 12,
            paragraphs: [
                makeParagraph(at: baseStart.addingTimeInterval(32 * 60), text: "好，马上下来", speaker: "我"),
            ],
            speech: 4
        )
        XCTAssertEqual(
            TimelinePresentation.cardDensity(
                for: completedLong,
                summary: completedSummary,
                digest: TimelinePresentation.digest(completedLong, summary: completedSummary),
                status: nil
            ),
            .summary
        )
        XCTAssertEqual(
            TimelinePresentation.cardDensity(
                for: completedLong,
                summary: nil,
                digest: TimelinePresentation.digest(completedLong, summary: nil),
                status: nil
            ),
            .compact,
            "Long unsummarized window without a heading must resolve to .compact to match rendered card density."
        )
        XCTAssertEqual(
            TimelinePresentation.cardDensity(
                for: shortSummarized,
                summary: shortSummary,
                digest: TimelinePresentation.digest(shortSummarized, summary: shortSummary),
                status: nil
            ),
            .compact
        )
        XCTAssertEqual(
            TimelinePresentation.cardDensity(
                for: whisperClip,
                summary: nil,
                digest: TimelinePresentation.digest(whisperClip, summary: nil),
                status: nil
            ),
            .whisper
        )

        let timelineStack = ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                TimelineRow(
                    window: completedLong,
                    summary: completedSummary,
                    summaryIcon: "tshirt",
                    status: TimelinePresentation.status(completedLong),
                    connected: true,
                    continuesFromPrevious: false
                )
                TimelineRow(
                    window: shortSummarized,
                    summary: shortSummary,
                    summaryIcon: "bag",
                    status: TimelinePresentation.status(shortSummarized),
                    connected: true,
                    continuesFromPrevious: true
                )
                TimelineRow(
                    window: shortPending,
                    summary: nil,
                    status: TimelinePresentation.status(shortPending),
                    connected: true,
                    continuesFromPrevious: true,
                    now: shortPending.end.addingTimeInterval(30)
                )
                TimelineTranscriptSpineRow(
                    timeLabel: "21:52",
                    title: nil,
                    lead: "",
                    statusLabel: String(localized: "Mac 未连接 · 待转录"),
                    statusTone: .alert,
                    trailingLabel: "2h08m",
                    isStatusTrailing: false,
                    markCount: 0,
                    connected: true,
                    continuesFromPrevious: true
                )
                TimelineTranscriptSpineRow(
                    timeLabel: "21:59",
                    title: nil,
                    lead: "",
                    trailingLabel: "42s",
                    isStatusTrailing: false,
                    markCount: 0,
                    connected: true,
                    continuesFromPrevious: true
                )
                TimelineAmbientSpineRow(
                    timeLabel: String(localized: "全天"),
                    symbolName: "figure.run",
                    symbolColor: TimelineAccentColors.green,
                    title: String(localized: "锻炼"),
                    trailingLabel: "7m",
                    connected: false,
                    continuesFromPrevious: true
                )
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)
        }
        .background(MoMoPalette.canvas)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }

        for (style, scheme, label) in [(UIUserInterfaceStyle.light, ColorScheme.light, "pending-row-light"),
                                       (UIUserInterfaceStyle.dark, ColorScheme.dark, "pending-row-dark")] {
            window.rootViewController = UIHostingController(rootView: timelineStack.environment(\.colorScheme, scheme))
            window.overrideUserInterfaceStyle = style
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(150))
            window.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = label
            attachment.lifetime = .keepAlways
            add(attachment)

            if scheme == .light {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
                let observations = request.results ?? []
                func find(_ needle: String) -> [VNRecognizedTextObservation] {
                    observations.filter {
                        ($0.topCandidates(1).first?.string ?? "").replacingOccurrences(of: " ", with: "").contains(needle)
                    }
                }
                let allOCR = observations.compactMap { $0.topCandidates(1).first?.string }
                let liveObs = try XCTUnwrap(find("整理中").first, "Missing 整理中 in OCR: \(allOCR)")
                let alertObs = try XCTUnwrap(find("待转录").first, "Missing 待转录 in OCR: \(allOCR)")
                let titleObs = try XCTUnwrap(find("居家试衣闲聊").first, "Missing title in OCR: \(allOCR)")
                let compactTitleObs = try XCTUnwrap(find("穿搭造型与帽子试戴交流").first, "Missing compact card title in OCR: \(allOCR)")
                let completedDurObs = try XCTUnwrap(find("20m").first, "Missing 20m in OCR: \(allOCR)")
                let compactDurObs = try XCTUnwrap(find("6m").first, "Missing 6m in OCR: \(allOCR)")
                let shortDurObs = try XCTUnwrap(find("2m").first, "Missing 2m in OCR: \(allOCR)")
                let longDurObs = try XCTUnwrap(
                    find("2h08m").first ?? find("2ho8m").first ?? find("2hO8m").first,
                    "Missing 2h08m in OCR: \(allOCR)"
                )
                let fallbackTrailingObs = try XCTUnwrap(find("42s").first, "Missing 42s in OCR: \(allOCR)")
                let startClockObs = try XCTUnwrap(find("21:32").first, "Missing 21:32 in OCR: \(allOCR)")

                XCTAssertTrue(find("至").isEmpty,
                              "Timeline rows must not render '至 HH:mm' end-time spans.")
                XCTAssertTrue(find("试戴了几款不同帽型").isEmpty,
                              "Compact (<10m) cards must hide summary lead on the list row.")
                XCTAssertLessThan(startClockObs.boundingBox.maxX, 0.25,
                                  "Left rail start clock must stay in the leading rail column.")
                XCTAssertGreaterThan(completedDurObs.boundingBox.minX, 0.70,
                                     "Completed long row duration must stay pinned to the trailing edge.")
                XCTAssertEqual(titleObs.boundingBox.midY, completedDurObs.boundingBox.midY, accuracy: 0.025,
                               "Completed long row title and duration must align on the first baseline.")
                XCTAssertEqual(compactTitleObs.boundingBox.midY, compactDurObs.boundingBox.midY, accuracy: 0.025,
                               "Compact card title and duration must align on the single row baseline.")
                for obs in [liveObs, alertObs] {
                    let text = (obs.topCandidates(1).first?.string ?? "").replacingOccurrences(of: " ", with: "")
                    XCTAssertFalse(text.contains("2h08m"),
                                   "Trailing duration must be separated on the right edge instead of concatenated with status.")
                    XCTAssertGreaterThanOrEqual(obs.boundingBox.minX, titleObs.boundingBox.minX - 0.06,
                                                "Pending status row must stay within the timeline content column.")
                    XCTAssertLessThan(obs.boundingBox.minX, 0.42,
                                      "Pending status label must stay anchored on the leading content column.")
                }
                XCTAssertGreaterThan(shortDurObs.boundingBox.minX, 0.70,
                                     "Short pending duration must stay pinned to the trailing edge.")
                XCTAssertEqual(liveObs.boundingBox.midY, shortDurObs.boundingBox.midY, accuracy: 0.025,
                               "Short live pending status and duration must sit on the same horizontal baseline.")

                XCTAssertGreaterThan(longDurObs.boundingBox.minX, 0.65,
                                     "Long alert pending duration label must stay pinned to the trailing edge.")
                XCTAssertEqual(alertObs.boundingBox.midY, longDurObs.boundingBox.midY, accuracy: 0.025,
                               "Alert pending status and trailing duration must sit on the same horizontal baseline.")
                XCTAssertGreaterThan(fallbackTrailingObs.boundingBox.minX, 0.65,
                                     "Fallback empty-body trailing metadata must stay pinned to the right edge.")
            }
        }
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MoMoTimelineDates-\(UUID())")
    }

    private func receive(_ archive: ArchiveStore, root: URL, at date: Date, offset: Int, frames: Int = 1_600) async throws {
        var writer = try PCM16SegmentWriter(directory: root.appendingPathComponent("input-\(UUID())"), sessionID: UUID(),
            epochID: UUID(), sourceDeviceID: UUID(), sourceBuild: "timeline-date-fixture", sourceKind: .fixture,
            targetFrames: frames, wallClockAnchor: date, timezoneOffset: offset)
        let chunk = try XCTUnwrap(writer.append([Int16](repeating: 0, count: frames)).first)
        _ = try await archive.commitReceivedChunk(archive.inbox.preserve(fileURL: chunk.audioURL, envelope: chunk.envelope))
    }
}

@MainActor @Observable private final class TimelineLayoutTabSelection {
    var value = 1
}

private struct TimelineLayoutTabs<Content: View>: View {
    @Bindable var selection: TimelineLayoutTabSelection
    @ViewBuilder let content: () -> Content
    var body: some View {
        TabView(selection: $selection.value) {
            Tab("聊天", systemImage: "bubble.left.and.bubble.right", value: 0) { Text("聊天") }
            Tab("转录", systemImage: "doc.text", value: 1) { content() }
        }
    }
}

private extension ArchiveStore {
    func holdTimelineDateRead(entered: XCTestExpectation, release: DispatchSemaphore) throws {
        entered.fulfill()
        guard release.wait(timeout: .now() + 5) == .success else { throw CocoaError(.coderReadCorrupt) }
    }

    func hideTimelineDateTable() throws {
        try database.execute("ALTER TABLE epoch_closures RENAME TO timeline_date_test_epoch_closures")
    }

    func restoreTimelineDateTable() throws {
        try database.execute("ALTER TABLE timeline_date_test_epoch_closures RENAME TO epoch_closures")
    }
}
