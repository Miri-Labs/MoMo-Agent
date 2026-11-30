import AppKit
import Foundation
import MoMoAgentClient
@testable import MoMo_Agent
import SwiftUI

@main
enum DesktopTranscriptSelectionChecks {
    private static func makeSource(id: String, recordedAt: Double, preview: String) throws -> ContextSource {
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
                    "end_at": recordedAt + 300,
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
        let s1 = try makeSource(id: "src-1", recordedAt: 1_764_470_400, preview: "上午产品评审\n讨论转录页面选中高亮细节")
        let s2 = try makeSource(id: "src-2", recordedAt: 1_764_474_000, preview: "下午客户端联调\n验证输入框连续打字焦点")
        let snapshot = DesktopTranscriptSnapshot.build(sources: [s1, s2], dayStartHour: 8, version: 1)
        precondition(snapshot.ordered.count == 2)
        let w1 = snapshot.ordered[0]
        let w2 = snapshot.ordered[1]

        func buildEntries(activeID: String?) -> [MacTranscriptListEntry] {
            snapshot.ordered.map { item in
                let (headline, excerpt) = MacTranscriptListEntry.splitDigest(item.displayPreview)
                return .window(
                    item: item,
                    timeLabel: item.rangeTimeLabel,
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

        print("PASS: Mac transcript timeline row selection highlight, in-place cell update, and accessibility state")
    }
}
