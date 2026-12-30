import AppKit
import CoreGraphics
import SwiftUI

private struct LayoutProbe: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Mirrors the production 44pt top chrome bar: window drag region + right-aligned trailing controls,
/// with no compact chat identity crowding the chrome bar.
private struct TopChromeHarnessView: View {
    let barWidth: CGFloat
    let trailingWidth: CGFloat
    let trailingProbe: NSView

    var body: some View {
        ZStack {
            DesktopWindowDragRegion()

            LayoutProbe(view: trailingProbe)
                .frame(width: trailingWidth, height: 30)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .padding(.trailing, DesktopTopChromeLayout.trailingInset)
        }
        .frame(width: barWidth, height: DesktopTopChromeLayout.barHeight)
    }
}

/// Mirrors the production non-empty desktop chat transcript stage with the centered floating badge overlay.
private struct FloatingBadgeHarnessView: View {
    let paneWidth: CGFloat
    let paneHeight: CGFloat
    let showsStatusLine: Bool
    let transcriptProbe: NSView
    let avatarProbe: NSView
    let nameplateProbe: NSView

    var body: some View {
        LayoutProbe(view: transcriptProbe)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                VStack(spacing: -DesktopChatFloatingHeaderLayout.nameplateOverlap) {
                    LayoutProbe(view: avatarProbe)
                        .frame(
                            width: DesktopChatFloatingHeaderLayout.avatarDiscSize,
                            height: DesktopChatFloatingHeaderLayout.avatarDiscSize
                        )
                        .zIndex(2)

                    VStack(spacing: 2) {
                        Text("MoMo")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                        if showsStatusLine {
                            HStack(spacing: 3) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text("正在思考")
                                    .font(.system(size: 10, weight: .medium))
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.top, DesktopChatFloatingHeaderLayout.nameplateOverlap + 2)
                    .padding(.bottom, 5)
                    .padding(.horizontal, 11)
                    .frame(minWidth: DesktopChatFloatingHeaderLayout.nameplateMinWidth)
                    .background { LayoutProbe(view: nameplateProbe) }
                    .allowsHitTesting(false)
                    .zIndex(1)
                }
                .fixedSize()
                .padding(.top, DesktopChatFloatingHeaderLayout.topOffset)
            }
            .frame(width: paneWidth, height: paneHeight)
    }
}

@main
enum DesktopTopChromeLayoutChecks {
    @MainActor static func main() {
        checkShellMetricsAndInspectorClamping()
        checkFloatingHeaderGeometryInvariants()
        checkTopChromeDragAndTrailingHitTesting()
        checkFloatingBadgeCenteringAndNonOccludingHitTesting()
        print("DesktopTopChromeLayout checks passed")
    }

    private static func checkShellMetricsAndInspectorClamping() {
        precondition(DesktopTopChromeLayout.barHeight == 44)
        precondition(DesktopTopChromeLayout.leadingRailWidth == 74)
        precondition(DesktopTopChromeLayout.clampedInspectorWidth(100) == DesktopTopChromeLayout.minInspectorWidth)
        precondition(DesktopTopChromeLayout.clampedInspectorWidth(360) == 360)
        precondition(DesktopTopChromeLayout.clampedInspectorWidth(900) == DesktopTopChromeLayout.maxInspectorWidth)
    }

    private static func checkFloatingHeaderGeometryInvariants() {
        precondition(DesktopChatFloatingHeaderLayout.avatarSize < DesktopChatFloatingHeaderLayout.avatarDiscSize,
                     "Avatar disc must softly frame the mascot without clipping it")
        let jumpTopOverflow = DesktopChatFloatingHeaderLayout.avatarSize * 0.25
        let discTopMargin = DesktopChatFloatingHeaderLayout.topOffset
            + (DesktopChatFloatingHeaderLayout.avatarDiscSize - DesktopChatFloatingHeaderLayout.avatarSize) / 2
        precondition(discTopMargin >= jumpTopOverflow,
                     "Avatar jump viewport (size * 1.5) must have headroom inside the top of the chat stage")
    }

    @MainActor private static func checkTopChromeDragAndTrailingHitTesting() {
        _ = NSApplication.shared
        let trailingProbe = NSView()
        let barWidth: CGFloat = 1020
        let trailingWidth: CGFloat = 240
        let host = NSHostingView(rootView: TopChromeHarnessView(
            barWidth: barWidth,
            trailingWidth: trailingWidth,
            trailingProbe: trailingProbe
        ))
        host.frame = CGRect(x: 0, y: 0, width: barWidth, height: DesktopTopChromeLayout.barHeight)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.isReleasedWhenClosed = false
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))

        let trailingFrame = trailingProbe.convert(trailingProbe.bounds, to: host)
        let expectedMaxX = barWidth - DesktopTopChromeLayout.trailingInset
        precondition(abs(trailingFrame.maxX - expectedMaxX) < 1.0,
                     "Trailing controls must stay flush right with inset, got \(trailingFrame.maxX)")

        // Center and left regions of the 44pt chrome bar remain unobstructed window drag surfaces.
        let centerDragHit = host.hitTest(NSPoint(x: barWidth / 2, y: 22))
        let leftDragHit = host.hitTest(NSPoint(x: 160, y: 22))
        let trailingHit = host.hitTest(NSPoint(x: trailingFrame.midX, y: 22))
        precondition(centerDragHit?.mouseDownCanMoveWindow == true, "Center top chrome strip must remain draggable")
        precondition(leftDragHit?.mouseDownCanMoveWindow == true, "Left top chrome strip must remain draggable")
        precondition(trailingHit === trailingProbe, "Trailing controls must receive pointer events unobstructed")
        window.close()
    }

    @MainActor private static func checkFloatingBadgeCenteringAndNonOccludingHitTesting() {
        _ = NSApplication.shared
        let transcriptProbe = NSView()
        let avatarProbe = NSView()
        let nameplateProbe = NSView()
        let host = NSHostingView(rootView: FloatingBadgeHarnessView(
            paneWidth: 940,
            paneHeight: 620,
            showsStatusLine: false,
            transcriptProbe: transcriptProbe,
            avatarProbe: avatarProbe,
            nameplateProbe: nameplateProbe
        ))
        host.frame = CGRect(x: 0, y: 0, width: 940, height: 620)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.isReleasedWhenClosed = false

        for showsStatusLine in [false, true] {
            for width: CGFloat in [940, 572, 420] {
                window.setContentSize(NSSize(width: width, height: 620))
                host.rootView = FloatingBadgeHarnessView(
                    paneWidth: width,
                    paneHeight: 620,
                    showsStatusLine: showsStatusLine,
                    transcriptProbe: transcriptProbe,
                    avatarProbe: avatarProbe,
                    nameplateProbe: nameplateProbe
                )
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))

                let transcriptFrame = transcriptProbe.convert(transcriptProbe.bounds, to: host)
                let avatarFrame = avatarProbe.convert(avatarProbe.bounds, to: host)
                let nameplateFrame = nameplateProbe.convert(nameplateProbe.bounds, to: host)
                let avatarInSuper = avatarProbe.convert(avatarProbe.bounds, to: host.superview)
                let nameplateInSuper = nameplateProbe.convert(nameplateProbe.bounds, to: host.superview)
                let badgeMaxY = max(avatarFrame.maxY, nameplateFrame.maxY)
                let badgeWidth = max(avatarFrame.width, nameplateFrame.width)

                precondition(abs(transcriptFrame.width - width) < 1.0 && abs(transcriptFrame.height - 620) < 1.0,
                             "Transcript must occupy the full chat card height without a dedicated top banner row")
                precondition(abs(avatarFrame.midX - width / 2) < 1.0 && abs(nameplateFrame.midX - width / 2) < 1.0,
                             "Floating badge must stay horizontally centered in pane width \(width)")
                precondition(abs(avatarFrame.minY - DesktopChatFloatingHeaderLayout.topOffset) < 1.0,
                             "Avatar disc must stay anchored at topOffset=\(DesktopChatFloatingHeaderLayout.topOffset) across status states, got \(avatarFrame.minY)")
                precondition(badgeWidth < width * 0.25,
                             "Floating badge must stay compact rather than spanning the row: \(badgeWidth) in \(width)")
                precondition(badgeMaxY <= DesktopChatFloatingHeaderLayout.transcriptHeaderInset + 8.0,
                             "transcriptHeaderInset (\(DesktopChatFloatingHeaderLayout.transcriptHeaderInset)) + 8 must clear badge bottom (\(badgeMaxY)) for showsStatusLine=\(showsStatusLine)")

                let leftHit = host.hitTest(NSPoint(x: max(16, nameplateInSuper.minX - 24), y: avatarInSuper.midY))
                let avatarHit = host.hitTest(NSPoint(x: avatarInSuper.midX, y: avatarInSuper.midY))
                let rightHit = host.hitTest(NSPoint(x: min(width - 16, nameplateInSuper.maxX + 24), y: avatarInSuper.midY))
                let nameplateHit = host.hitTest(NSPoint(x: nameplateInSuper.midX, y: nameplateInSuper.minY + 4))

                precondition(leftHit === transcriptProbe,
                             "Left side beside floating badge must pass pointer events through to transcript at width \(width)")
                precondition(avatarHit === avatarProbe,
                             "Avatar disc must receive pointer events at width \(width)")
                precondition(rightHit === transcriptProbe,
                             "Right side beside floating badge must pass pointer events through to transcript at width \(width)")
                precondition(nameplateHit === transcriptProbe,
                             "Non-interactive nameplate area must pass pointer events through to transcript at width \(width)")
            }
        }
        window.close()
    }
}
