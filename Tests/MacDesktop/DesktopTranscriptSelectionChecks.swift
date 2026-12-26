import AppKit
import Foundation
import MoMoAgentClient
@testable import MoMo_Agent
import SwiftUI

@main
enum DesktopTranscriptSelectionChecks {
    private static func makeSource(id: String, recordedAt: Double, spanSeconds: Double = 300, preview: String) throws -> ContextSource {
        let payload: [String: Any] = [
            "id": id,
            "kind": "recording",
            "revision": "1",
            "recorded_at": recordedAt,
            "total_characters": preview.count,
            "preview": preview,
            "windows": [
                [
                    "id": "\(id)#w0",
                    "source_id": id,
                    "source_revision": "1",
                    "recorded_at": recordedAt,
                    "end_at": recordedAt + spanSeconds,
                    "offset": 0,
                    "end": preview.count,
                    "total_characters": preview.count,
                    "summary": preview,
                    "preview": preview,
                ]
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ContextSource.self, from: data)
    }

    @MainActor
    private static func findTableView(in root: NSView) -> NSTableView? {
        if let tv = root as? NSTableView { return tv }
        for sub in root.subviews {
            if let found = findTableView(in: sub) { return found }
        }
        return nil
    }

    @MainActor
    static func main() throws {
        _ = NSApplication.shared
        let s1 = try makeSource(id: "src-1", recordedAt: 1_764_470_400, spanSeconds: 18, preview: "上午产品评审\n讨论转录页面选中高亮细节")
        let s2 = try makeSource(id: "src-2", recordedAt: 1_764_474_000, spanSeconds: 2_220, preview: "下午客户端联调\n验证输入框连续打字焦点")
        let snapshot = DesktopTranscriptSnapshot.build(sources: [s1, s2], dayStartHour: 8, version: 1)
        precondition(snapshot.ordered.count == 2)
        let w1 = snapshot.ordered[0]
        let w2 = snapshot.ordered[1]
        precondition(w1.endTimeLabel == nil, "Short recording (<5m) must stay single-timestamp on macOS")
        precondition(w2.endTimeLabel != nil && w2.endTimeLabel != w2.startTimeLabel, "Long recording (>=5m) must carry V2 endTimeLabel on macOS")

        func buildEntries(activeID: String?) -> [MacTranscriptListEntry] {
            snapshot.ordered.map { item in
                let (headline, excerpt) = MacTranscriptListEntry.splitDigest(item.displayPreview)
                return .window(
                    item: item,
                    timeLabel: item.startTimeLabel,
                    endTimeLabel: item.endTimeLabel,
                    headline: headline,
                    excerpt: excerpt,
                    isSelected: activeID == item.id
                )
            }
        }

        let host = NSHostingView(
            rootView: MacTranscriptTimelineListView(
                entries: buildEntries(activeID: nil),
                onToggleEarly: {},
                onSelectWindow: { _ in }
            )
        )
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 620, height: 420),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func pump() {
            window.displayIfNeeded()
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        pump()
        guard let tableView = findTableView(in: host) else {
            fatalError("Expected MacTranscriptNSTableView inside NSHostingView")
        }
        precondition(tableView.numberOfRows == 2)
        let cell0 = tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as! MacTranscriptRowCellView
        let cell1 = tableView.view(atColumn: 0, row: 1, makeIfNecessary: true) as! MacTranscriptRowCellView
        precondition(!cell0.isSelectedState && !cell0.showsSelectionIndicator && !cell0.isAccessibilitySelected())
        precondition(!cell1.isSelectedState && !cell1.showsSelectionIndicator && !cell1.isAccessibilitySelected())

        // Opening right reader for w1 highlights row 0 in-place without recreating row cells.
        host.rootView = MacTranscriptTimelineListView(
            entries: buildEntries(activeID: w1.id),
            onToggleEarly: {},
            onSelectWindow: { _ in }
        )
        pump()
        let cell0AfterSelect = tableView.view(atColumn: 0, row: 0, makeIfNecessary: false) as! MacTranscriptRowCellView
        let cell1AfterSelect = tableView.view(atColumn: 0, row: 1, makeIfNecessary: false) as! MacTranscriptRowCellView
        precondition(cell0AfterSelect === cell0, "Selection toggle must update cell in-place without full reload")
        precondition(cell0AfterSelect.isSelectedState && cell0AfterSelect.showsSelectionIndicator && cell0AfterSelect.isAccessibilitySelected())
        precondition(!cell1AfterSelect.isSelectedState && !cell1AfterSelect.showsSelectionIndicator)

        // Switching selection from w1 -> w2 moves highlight cleanly to row 1.
        host.rootView = MacTranscriptTimelineListView(
            entries: buildEntries(activeID: w2.id),
            onToggleEarly: {},
            onSelectWindow: { _ in }
        )
        pump()
        precondition(!cell0.isSelectedState && !cell0.showsSelectionIndicator && !cell0.isAccessibilitySelected())
        precondition(cell1.isSelectedState && cell1.showsSelectionIndicator && cell1.isAccessibilitySelected())

        // Closing right reader clears selection highlight.
        host.rootView = MacTranscriptTimelineListView(
            entries: buildEntries(activeID: nil),
            onToggleEarly: {},
            onSelectWindow: { _ in }
        )
        pump()
        precondition(!cell0.isSelectedState && !cell0.showsSelectionIndicator)
        precondition(!cell1.isSelectedState && !cell1.showsSelectionIndicator)

        // Real DesktopSources.buildTimelineEntries places sunrise & sunset chronologically, suppresses them during search,
        // and preserves them when an early-only day is collapsed.
        var shanghaiCal = Calendar(identifier: .gregorian)
        let shanghaiTZ = TimeZone(secondsFromGMT: 8 * 3600)!
        shanghaiCal.timeZone = shanghaiTZ
        let tSunrise = shanghaiCal.date(from: DateComponents(year: 2025, month: 11, day: 30, hour: 6, minute: 35))!
        let tSunset = shanghaiCal.date(from: DateComponents(year: 2025, month: 11, day: 30, hour: 16, minute: 53))!
        let tNow = shanghaiCal.date(from: DateComponents(year: 2025, month: 11, day: 30, hour: 21, minute: 0))!
        let dayContext = TimelineDayContext(
            dayKey: "2025-11-30",
            weather: nil,
            sun: DaySunSummary(sunrise: tSunrise, sunset: tSunset, timezoneOffsetSeconds: 28_800, source: "local_noaa"),
            exercise: nil,
            updatedAt: tNow,
            isFinalized: false
        )
        let builtEntries = DesktopSources.buildTimelineEntries(
            currentVisible: [w1, w2],
            early: [],
            daytime: [w1, w2],
            expanded: true,
            activeWindowID: nil,
            dayContext: dayContext,
            query: "",
            dayStartHour: 8,
            calendar: shanghaiCal,
            now: tNow
        )
        precondition(builtEntries.count == 4, "Expected sunrise + 2 windows + sunset")
        guard case let .ambient(srID, srTime, srSym, srTone, _, _) = builtEntries[0],
              srID.hasPrefix("ambient|sunrise|"), srTime == "06:35", srSym == "sunrise.fill", srTone == .amber else {
            fatalError("Expected sunrise ambient entry at index 0")
        }
        guard case let .ambient(ssID, ssTime, ssSym, ssTone, _, _) = builtEntries[3],
              ssID.hasPrefix("ambient|sunset|"), ssTime == "16:53", ssSym == "sunset.fill", ssTone == .orange else {
            fatalError("Expected sunset ambient entry at index 3")
        }
        precondition(!builtEntries[0].isInteractive && !builtEntries[3].isInteractive)
        precondition(MacTranscriptAmbientTone.amber.nsColor != MacTranscriptAmbientTone.orange.nsColor)

        // Search mode suppresses ambient solar anchors and clears V2 endTimeLabel.
        let searchEntries = DesktopSources.buildTimelineEntries(
            currentVisible: [w2],
            early: [],
            daytime: [w2],
            expanded: true,
            activeWindowID: nil,
            dayContext: dayContext,
            query: "联调",
            dayStartHour: 8,
            calendar: shanghaiCal,
            now: tNow
        )
        precondition(searchEntries.count == 1)
        if case let .window(_, _, searchEndLabel, _, _, _, _) = searchEntries[0] {
            precondition(searchEndLabel == nil, "Search results use datedTimeLabel and must not attach V2 endTimeLabel")
        } else {
            fatalError("Expected window entry in search results")
        }

        // Early-only collapsed day (daytime empty, currentVisible non-empty) preserves occurred sunrise & sunset.
        let collapsedEarlyEntries = DesktopSources.buildTimelineEntries(
            currentVisible: [w1],
            early: [w1],
            daytime: [],
            expanded: false,
            activeWindowID: nil,
            dayContext: dayContext,
            query: "",
            dayStartHour: 8,
            calendar: shanghaiCal,
            now: tNow
        )
        precondition(collapsedEarlyEntries.count == 3, "Expected early header + sunrise + sunset when early-only day is collapsed")

        // DesktopModel.resolvedDayContext preserves single-sided polar WeatherKit sun and computes NOAA sunrise+sunset when nil.
        let polarSynced = TimelineDayContext(
            dayKey: "2026-06-21",
            weather: nil,
            sun: DaySunSummary(sunrise: tSunrise, sunset: nil, timezoneOffsetSeconds: 0, source: "weatherkit"),
            exercise: nil,
            updatedAt: tNow,
            isFinalized: true
        )
        let preservedPolar = DesktopModel.resolvedDayContext(
            forDayKey: "2026-06-21",
            synced: polarSynced,
            coordinate: (31.23, 121.47),
            timeZone: shanghaiTZ
        )
        precondition(preservedPolar?.sun == polarSynced.sun, "Must not overwrite WeatherKit single-sided sun with NOAA")

        let noaaFallback = DesktopModel.resolvedDayContext(
            forDayKey: "2026-12-21",
            synced: nil,
            coordinate: (31.23, 121.47),
            timeZone: shanghaiTZ
        )
        precondition(noaaFallback?.sun?.sunrise != nil && noaaFallback?.sun?.sunset != nil && noaaFallback?.sun?.source == "local_noaa")

        // Render real built entries in NSTableView and verify accessibility IDs.
        host.rootView = MacTranscriptTimelineListView(
            entries: builtEntries,
            onToggleEarly: {},
            onSelectWindow: { _ in }
        )
        pump()
        precondition(tableView.numberOfRows == 4)
        let sunriseCell = tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as! MacTranscriptRowCellView
        let sunsetCell = tableView.view(atColumn: 0, row: 3, makeIfNecessary: true) as! MacTranscriptRowCellView
        precondition(sunriseCell.accessibilityIdentifier() == "desktop.\(srID)")
        precondition(sunsetCell.accessibilityIdentifier() == "desktop.\(ssID)")

        print("PASS: Mac transcript timeline selection, sunrise/sunset assembly, polar preservation, and accessibility state")
    }
}
