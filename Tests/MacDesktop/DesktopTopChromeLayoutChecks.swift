import AppKit
import CoreGraphics
import SwiftUI

private struct LayoutProbe: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Mirrors the production layered `DesktopTopChromeBar` structure:
/// drag region -> independent compact-identity `GeometryReader` layer -> right-aligned trailing controls layer.
private struct TopChromeHarnessView: View {
    let barWidth: CGFloat
    let inspectorOpen: Bool
    let inspectorWidth: CGFloat
    let trailingWidth: CGFloat
    let identityProbe: NSView
    let trailingProbe: NSView

    var body: some View {
        ZStack {
            DesktopWindowDragRegion()

            ZStack(alignment: .leading) {
                GeometryReader { proxy in
                    let placement = DesktopTopChromeLayout.resolve(
                        barWidth: proxy.size.width,
                        inspectorOpen: inspectorOpen,
                        inspectorWidth: inspectorWidth,
                        trailingControlsWidth: trailingWidth
                    )
                    if placement.presentation != .hidden {
                        LayoutProbe(view: identityProbe)
                            .frame(width: placement.width, height: 32)
                            .frame(maxHeight: .infinity, alignment: .center)
                            .padding(.leading, placement.minX)
                    }
                }
            }

            LayoutProbe(view: trailingProbe)
                .frame(width: trailingWidth, height: 30)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
        .frame(width: barWidth, height: DesktopTopChromeLayout.barHeight)
    }
}

@main
enum DesktopTopChromeLayoutChecks {
    @MainActor static func main() {
        checkStandardWideCentering()
        checkInspectorOpenAndResizeCentering()
        checkNarrowClampingAvoidsTrailingControls()
        checkWordmarkDropAndHiddenFallback()
        checkDegenerateZeroAndNegativeBarWidth()
        checkInvariantSweepAcrossWidthsAndInspectorStates()
        checkAppKitHostedGeometryAndHitTesting()
        print("DesktopTopChromeLayout checks passed")
    }

    private static func checkStandardWideCentering() {
        // 1020pt window, closed inspector: white chat card spans [74, 1012], center = 543.
        let p = DesktopTopChromeLayout.resolve(
            barWidth: 1020,
            inspectorOpen: false,
            inspectorWidth: 360,
            trailingControlsWidth: 240,
            fullIdentityWidth: 78,
            compactIdentityWidth: 34
        )
        precondition(p.presentation == .full, "Expected full presentation on 1020pt window")
        precondition(abs(p.chatPaneCenterX - 543) < 0.01, "Expected chat pane center 543, got \(p.chatPaneCenterX)")
        precondition(abs(p.centerX - 543) < 0.5, "Expected centered identity at 543, got \(p.centerX)")
        precondition(p.minX >= DesktopTopChromeLayout.leadingRailWidth + DesktopTopChromeLayout.leadingGap)
        precondition(p.maxX <= 1020 - 240 - DesktopTopChromeLayout.trailingGap)
    }

    private static func checkInspectorOpenAndResizeCentering() {
        // Opening 360pt inspector (+8pt gutter = 368pt) shifts chat card to [74, 644], center = 359.
        let p360 = DesktopTopChromeLayout.resolve(
            barWidth: 1020,
            inspectorOpen: true,
            inspectorWidth: 360,
            trailingControlsWidth: 240,
            fullIdentityWidth: 78,
            compactIdentityWidth: 34
        )
        precondition(p360.presentation == .full)
        precondition(abs(p360.chatPaneCenterX - 359) < 0.01, "Expected chat pane center 359, got \(p360.chatPaneCenterX)")
        precondition(abs(p360.centerX - 359) < 0.5, "Expected identity to re-center at 359, got \(p360.centerX)")

        // Out-of-range inspector widths clamp identically to DesktopRightInspectorContainer (320...520).
        let pClampedHigh = DesktopTopChromeLayout.resolve(
            barWidth: 1020,
            inspectorOpen: true,
            inspectorWidth: 900,
            trailingControlsWidth: 240,
            fullIdentityWidth: 78,
            compactIdentityWidth: 34
        )
        let pMax = DesktopTopChromeLayout.resolve(
            barWidth: 1020,
            inspectorOpen: true,
            inspectorWidth: 520,
            trailingControlsWidth: 240,
            fullIdentityWidth: 78,
            compactIdentityWidth: 34
        )
        precondition(pClampedHigh == pMax, "Inspector width above max must clamp to 520")

        let pClampedLow = DesktopTopChromeLayout.resolve(
            barWidth: 1020,
            inspectorOpen: true,
            inspectorWidth: 100,
            trailingControlsWidth: 240,
            fullIdentityWidth: 78,
            compactIdentityWidth: 34
        )
        let pMin = DesktopTopChromeLayout.resolve(
            barWidth: 1020,
            inspectorOpen: true,
            inspectorWidth: 320,
            trailingControlsWidth: 240,
            fullIdentityWidth: 78,
            compactIdentityWidth: 34
        )
        precondition(pClampedLow == pMin, "Inspector width below min must clamp to 320")
    }

    private static func checkNarrowClampingAvoidsTrailingControls() {
        // 740pt narrow window with wide English controls (310pt):
        // chatPaneCenterX = (74 + 732)/2 = 403, safeMaxX = 740 - 310 - 12 = 418.
        // Centered full pill (78pt) would end at 442 > 418, so it must clamp left so maxX <= 418.
        let p = DesktopTopChromeLayout.resolve(
            barWidth: 740,
            inspectorOpen: false,
            inspectorWidth: 360,
            trailingControlsWidth: 310,
            fullIdentityWidth: 78,
            compactIdentityWidth: 34
        )
        precondition(p.presentation == .full)
        precondition(p.maxX <= 740 - 310 - DesktopTopChromeLayout.trailingGap, "Identity overlapped trailing controls: maxX=\(p.maxX)")
        precondition(p.minX >= DesktopTopChromeLayout.leadingRailWidth + DesktopTopChromeLayout.leadingGap)
        precondition(p.centerX < p.chatPaneCenterX, "Expected clamped centerX to shift left clear of trailing controls")
    }

    private static func checkWordmarkDropAndHiddenFallback() {
        // Tight bar: safeMinX = 84, trailing = 310, trailingGap = 12 => safeMaxX = barWidth - 322.
        // For barWidth = 466: availableWidth = 466 - 322 - 84 = 60 => fits mascotOnly (34), not full (78).
        let compact = DesktopTopChromeLayout.resolve(
            barWidth: 466,
            inspectorOpen: false,
            inspectorWidth: 360,
            trailingControlsWidth: 310,
            fullIdentityWidth: 78,
            compactIdentityWidth: 34
        )
        precondition(compact.presentation == .mascotOnly, "Expected mascotOnly when availableWidth=60, got \(compact.presentation)")
        precondition(compact.width == 34)
        precondition(compact.minX >= 84 && compact.maxX <= 144)

        // Extremely tight bar: barWidth = 420 => availableWidth = 14 < 34 => hidden cleanly.
        let hidden = DesktopTopChromeLayout.resolve(
            barWidth: 420,
            inspectorOpen: false,
            inspectorWidth: 360,
            trailingControlsWidth: 310,
            fullIdentityWidth: 78,
            compactIdentityWidth: 34
        )
        precondition(hidden.presentation == .hidden, "Expected hidden when availableWidth=14, got \(hidden.presentation)")
        precondition(hidden.width == 0)
    }

    private static func checkDegenerateZeroAndNegativeBarWidth() {
        for barWidth: CGFloat in [0, -100] {
            let p = DesktopTopChromeLayout.resolve(
                barWidth: barWidth,
                inspectorOpen: false,
                inspectorWidth: 360,
                trailingControlsWidth: 260
            )
            precondition(p.presentation == .hidden && p.width == 0, "Non-positive barWidth \(barWidth) must hide identity")
        }
    }

    private static func checkInvariantSweepAcrossWidthsAndInspectorStates() {
        let safeMinX = DesktopTopChromeLayout.leadingRailWidth + DesktopTopChromeLayout.leadingGap
        for barWidth: CGFloat in stride(from: 360, through: 1600, by: 17) {
            for trailing: CGFloat in [180, 240, 310, 360] {
                for open in [false, true] {
                    for inspectorW: CGFloat in [320, 360, 520] {
                        let p = DesktopTopChromeLayout.resolve(
                            barWidth: barWidth,
                            inspectorOpen: open,
                            inspectorWidth: inspectorW,
                            trailingControlsWidth: trailing,
                            fullIdentityWidth: 78,
                            compactIdentityWidth: 34
                        )
                        let safeMaxX = barWidth - trailing - DesktopTopChromeLayout.trailingGap
                        switch p.presentation {
                        case .full:
                            precondition(p.width == 78)
                            precondition(p.minX >= safeMinX - 0.001, "Left overlap at W=\(barWidth): minX=\(p.minX)")
                            precondition(p.maxX <= safeMaxX + 0.001, "Right overlap at W=\(barWidth): maxX=\(p.maxX) > \(safeMaxX)")
                        case .mascotOnly:
                            precondition(p.width == 34)
                            precondition(p.minX >= safeMinX - 0.001, "Left overlap (compact) at W=\(barWidth)")
                            precondition(p.maxX <= safeMaxX + 0.001, "Right overlap (compact) at W=\(barWidth)")
                        case .hidden:
                            precondition(p.width == 0)
                            precondition(p.availableWidth < 34)
                        }
                    }
                }
            }
        }
    }

    @MainActor private static func checkAppKitHostedGeometryAndHitTesting() {
        _ = NSApplication.shared
        let identityProbe = NSView()
        let trailingProbe = NSView()
        let host = NSHostingView(
            rootView: TopChromeHarnessView(
                barWidth: 1020,
                inspectorOpen: false,
                inspectorWidth: 360,
                trailingWidth: 240,
                identityProbe: identityProbe,
                trailingProbe: trailingProbe
            )
        )
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: CGRect(x: 100, y: 100, width: 1020, height: 44),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.isReleasedWhenClosed = false
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))

        let idFrame = identityProbe.convert(identityProbe.bounds, to: host)
        let trailingFrame = trailingProbe.convert(trailingProbe.bounds, to: host)
        precondition(abs(idFrame.midX - 543) < 1.0, "Hosted identity midX expected ~543, got \(idFrame.midX)")
        precondition(abs(trailingFrame.maxX - 1020) < 1.0, "Trailing controls must stay flush right, got \(trailingFrame.maxX)")
        precondition(idFrame.maxX + DesktopTopChromeLayout.trailingGap <= trailingFrame.minX + 0.5,
                     "Hosted identity collided with trailing controls: \(idFrame) vs \(trailingFrame)")

        // All four hit-test zones must route cleanly without layer occlusion.
        let leftDragHit = host.hitTest(NSPoint(x: 200, y: 22))
        let identityHit = host.hitTest(NSPoint(x: idFrame.midX, y: 22))
        let rightDragHit = host.hitTest(NSPoint(x: idFrame.maxX + 40, y: 22))
        let trailingHit = host.hitTest(NSPoint(x: trailingFrame.midX, y: 22))
        precondition(leftDragHit?.mouseDownCanMoveWindow == true, "Left chrome strip must remain window-draggable")
        precondition(identityHit === identityProbe, "Compact identity must receive pointer events unobstructed")
        precondition(rightDragHit?.mouseDownCanMoveWindow == true, "Right chrome strip must remain window-draggable")
        precondition(trailingHit === trailingProbe, "Trailing controls must receive pointer events unobstructed")

        // Switch to inspector-open narrow 820pt window and verify re-centering without overlap or trailing shift.
        window.setContentSize(NSSize(width: 820, height: 44))
        host.rootView = TopChromeHarnessView(
            barWidth: 820,
            inspectorOpen: true,
            inspectorWidth: 360,
            trailingWidth: 300,
            identityProbe: identityProbe,
            trailingProbe: trailingProbe
        )
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        let narrowIdFrame = identityProbe.convert(identityProbe.bounds, to: host)
        let narrowTrailingFrame = trailingProbe.convert(trailingProbe.bounds, to: host)
        // Chat pane: [74, 820 - 8 - 368] = [74, 444], center = 259.
        precondition(abs(narrowIdFrame.midX - 259) < 1.0, "Expected inspector-open center ~259, got \(narrowIdFrame.midX)")
        precondition(abs(narrowTrailingFrame.maxX - 820) < 1.0, "Trailing controls must stay flush right on narrow resize")
        precondition(narrowIdFrame.maxX + DesktopTopChromeLayout.trailingGap <= narrowTrailingFrame.minX + 0.5,
                     "Inspector-open identity collided with trailing controls")

        // Extreme narrow width hides identity cleanly while keeping trailing controls flush right & bar draggable.
        window.setContentSize(NSSize(width: 400, height: 44))
        host.rootView = TopChromeHarnessView(
            barWidth: 400,
            inspectorOpen: false,
            inspectorWidth: 360,
            trailingWidth: 300,
            identityProbe: identityProbe,
            trailingProbe: trailingProbe
        )
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        let hiddenTrailingFrame = trailingProbe.convert(trailingProbe.bounds, to: host)
        precondition(identityProbe.window == nil && !identityProbe.isDescendant(of: host),
                     "Extreme narrow bar must unmount compact identity from the host window")
        precondition(abs(hiddenTrailingFrame.maxX - 400) < 1.0, "Trailing controls must stay flush right when identity hides")
        precondition(host.hitTest(NSPoint(x: 50, y: 22))?.mouseDownCanMoveWindow == true, "Chrome strip must stay draggable when identity hides")

        window.close()
    }
}
