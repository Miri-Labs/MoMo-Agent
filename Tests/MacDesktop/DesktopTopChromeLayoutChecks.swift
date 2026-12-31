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

/// Mirrors the production non-empty desktop chat transcript stage with the borderless floating badge overlay.
private struct FloatingBadgeHarnessView: View {
    let paneWidth: CGFloat
    let paneHeight: CGFloat
    let transcriptProbe: NSView
    let avatarProbe: NSView
    let wordmarkProbe: NSView

    var body: some View {
        LayoutProbe(view: transcriptProbe)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                VStack(spacing: DesktopChatFloatingHeaderLayout.wordmarkSpacing) {
                    LayoutProbe(view: avatarProbe)
                        .frame(
                            width: DesktopChatFloatingHeaderLayout.avatarSize,
                            height: DesktopChatFloatingHeaderLayout.avatarSize
                        )

                    Text("MoMo")
                        .font(.system(size: DesktopChatFloatingHeaderLayout.wordmarkSize, weight: .medium))
                        .lineLimit(1)
                        .background { LayoutProbe(view: wordmarkProbe) }
                        .allowsHitTesting(false)
                }
                .fixedSize()
                .background { DesktopChatFloatingHeaderLayout.featherHalo }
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
        let jumpTopOverflow = DesktopChatFloatingHeaderLayout.avatarSize * 0.25
        precondition(DesktopChatFloatingHeaderLayout.topOffset >= jumpTopOverflow,
                     "Avatar jump viewport (size * 1.5) must have headroom inside the top of the chat stage")
        precondition(DesktopChatFloatingHeaderLayout.haloWidth > DesktopChatFloatingHeaderLayout.avatarSize,
                     "Soft feather halo must smoothly exceed the mascot width so scrolled text never hard-clips")
        precondition(DesktopChatFloatingHeaderLayout.haloHeight > DesktopChatFloatingHeaderLayout.avatarSize,
                     "Soft feather halo must smoothly cover both mascot and wordmark")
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
        let wordmarkProbe = NSView()
        let host = NSHostingView(rootView: FloatingBadgeHarnessView(
            paneWidth: 940,
            paneHeight: 620,
            transcriptProbe: transcriptProbe,
            avatarProbe: avatarProbe,
            wordmarkProbe: wordmarkProbe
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

        for width: CGFloat in [940, 572, 420] {
            window.setContentSize(NSSize(width: width, height: 620))
            host.rootView = FloatingBadgeHarnessView(
                paneWidth: width,
                paneHeight: 620,
                transcriptProbe: transcriptProbe,
                avatarProbe: avatarProbe,
                wordmarkProbe: wordmarkProbe
            )
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))

            let transcriptFrame = transcriptProbe.convert(transcriptProbe.bounds, to: host)
            let avatarFrame = avatarProbe.convert(avatarProbe.bounds, to: host)
            let wordmarkFrame = wordmarkProbe.convert(wordmarkProbe.bounds, to: host)
            let avatarInSuper = avatarProbe.convert(avatarProbe.bounds, to: host.superview)
            let wordmarkInSuper = wordmarkProbe.convert(wordmarkProbe.bounds, to: host.superview)
            let badgeMaxY = max(avatarFrame.maxY, wordmarkFrame.maxY)
            let badgeWidth = max(avatarFrame.width, wordmarkFrame.width)

            precondition(abs(transcriptFrame.width - width) < 1.0 && abs(transcriptFrame.height - 620) < 1.0,
                         "Transcript must occupy the full chat card height without a dedicated top banner row")
            precondition(abs(avatarFrame.midX - width / 2) < 1.0 && abs(wordmarkFrame.midX - width / 2) < 1.0,
                         "Floating badge must stay horizontally centered in pane width \(width)")
            precondition(abs(avatarFrame.minY - DesktopChatFloatingHeaderLayout.topOffset) < 1.0,
                         "Avatar must stay anchored at topOffset=\(DesktopChatFloatingHeaderLayout.topOffset), got \(avatarFrame.minY)")
            precondition(badgeWidth < width * 0.20,
                         "Borderless floating badge must stay compact rather than spanning the row: \(badgeWidth) in \(width)")
            precondition(badgeMaxY <= DesktopChatFloatingHeaderLayout.transcriptHeaderInset,
                         "transcriptHeaderInset (\(DesktopChatFloatingHeaderLayout.transcriptHeaderInset)) must clear badge bottom (\(badgeMaxY))")

            // Points just outside the mascot (even inside the soft feather halo) must pass through to transcript.
            let nearLeftHaloHit = host.hitTest(NSPoint(x: avatarInSuper.minX - 10, y: avatarInSuper.midY))
            let leftHit = host.hitTest(NSPoint(x: max(16, avatarInSuper.minX - 40), y: avatarInSuper.midY))
            let avatarHit = host.hitTest(NSPoint(x: avatarInSuper.midX, y: avatarInSuper.midY))
            let nearRightHaloHit = host.hitTest(NSPoint(x: avatarInSuper.maxX + 10, y: avatarInSuper.midY))
            let rightHit = host.hitTest(NSPoint(x: min(width - 16, avatarInSuper.maxX + 40), y: avatarInSuper.midY))
            let wordmarkHit = host.hitTest(NSPoint(x: wordmarkInSuper.midX, y: wordmarkInSuper.midY))

            precondition(nearLeftHaloHit === transcriptProbe && leftHit === transcriptProbe,
                         "Left side (including soft halo) must pass pointer events through to transcript at width \(width)")
            precondition(avatarHit === avatarProbe,
                         "Avatar must receive pointer events at width \(width)")
            precondition(nearRightHaloHit === transcriptProbe && rightHit === transcriptProbe,
                         "Right side (including soft halo) must pass pointer events through to transcript at width \(width)")
            precondition(wordmarkHit === transcriptProbe,
                         "Non-interactive wordmark area must pass pointer events through to transcript at width \(width)")
        }
        window.close()
    }
}
