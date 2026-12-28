import AppKit
import SwiftUI

private struct HeaderProbe: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor @Observable
private final class ClickRaceState {
    var expanded = false
}

private struct ClickRaceSurface: View {
    let state: ClickRaceState
    let onToggle: () -> Void
    var body: some View {
        DesktopNotchSurface(expanded: state.expanded) {
            Button(action: onToggle) {
                Color.clear
                    .frame(width: state.expanded ? 360 : 274, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if state.expanded {
                Color.black.frame(width: 360, height: 150)
            }
        }
    }
}

@main
enum NotchSurfaceChecks {
    @MainActor static func main() {
        _ = NSApplication.shared
        let probe = NSView()
        let host = NSHostingView(rootView: surface(expanded: true, probe: probe))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 360, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.displayIfNeeded()

        // Switch to compact content while its AppKit window is still expanded,
        // then sample intermediate native resize frames in both directions.
        host.rootView = surface(expanded: false, probe: probe)
        for height: CGFloat in [400, 320, 220, 100, 38, 100, 220, 320, 400] {
            window.setFrame(CGRect(x: 100, y: 700 - height, width: 360, height: height), display: true)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            let frame = probe.convert(probe.bounds, to: host)
            precondition(abs(frame.minY) < 1, "Compact content moved away from the top: \(frame) at height \(height)")
            precondition(abs(frame.height - 38) < 1)
            precondition(window.frame.maxY == 700)
        }
        window.close()
        checkNotchPanelLevelAndClick()
        checkTransparentCanvasAnchoringAndScrollFitting()
        print("Notch surface checks passed: compact header remains at top, transparent canvas centers morphing island, and scrollable todo list hugs short content")
    }

    @MainActor private static func checkNotchPanelLevelAndClick() {
        let compactRect = CGRect(x: -5000, y: -5000, width: 274, height: 32)
        let panel = DesktopNotchPanel(contentRect: compactRect)
        precondition(
            panel.level == DesktopNotchPanel.notchLevel && panel.level.rawValue > NSWindow.Level.statusBar.rawValue,
            "Notch panel level must be statusBar+1 (\(DesktopNotchPanel.notchLevel.rawValue)), got \(panel.level.rawValue)"
        )
        precondition(
            panel.isFloatingPanel && panel.styleMask.contains(.nonactivatingPanel) && !panel.hidesOnDeactivate && !panel.canHide
        )
        if let screen = NSScreen.screens.first {
            let topRect = CGRect(x: screen.frame.midX - 137, y: screen.frame.maxY - 32, width: 274, height: 32)
            precondition(
                panel.constrainFrameRect(topRect, to: screen) == topRect,
                "Notch panel must not be clamped below the menu bar"
            )
        }

        var toggled = 0
        let raceState = ClickRaceState()
        let host = NSHostingView(rootView: ClickRaceSurface(state: raceState) { toggled += 1 })
        host.sizingOptions = []
        panel.contentView = host
        panel.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        precondition(panel.level == DesktopNotchPanel.notchLevel, "Level changed after orderFrontRegardless")

        let now = ProcessInfo.processInfo.systemUptime
        let mouseEvent: (NSEvent.EventType, NSPoint, TimeInterval, Int, Float) -> NSEvent = { type, loc, dt, num, pressure in
            NSEvent.mouseEvent(
                with: type, location: loc, modifierFlags: [],
                timestamp: now + dt, windowNumber: panel.windowNumber, context: nil,
                eventNumber: num, clickCount: 1, pressure: pressure
            )!
        }
        panel.sendEvent(mouseEvent(.leftMouseDown, NSPoint(x: 20, y: 16), 0, 1, 1))
        panel.sendEvent(mouseEvent(.leftMouseUp, NSPoint(x: 20, y: 16), 0.02, 2, 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        precondition(toggled == 1, "Expected click on compact notch panel to invoke toggle once, got \(toggled)")

        // Simulate hover expanding the panel between mouseDown and mouseUp;
        // keeping topControl outside `if expanded` preserves the button identity so the click still pins.
        panel.sendEvent(mouseEvent(.leftMouseDown, NSPoint(x: 20, y: 16), 0.05, 3, 1))
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        raceState.expanded = true
        panel.setFrame(CGRect(x: -5043, y: -5150, width: 360, height: 182), display: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        panel.sendEvent(mouseEvent(.leftMouseUp, NSPoint(x: 63, y: 166), 0.12, 4, 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        precondition(toggled == 2, "Expected click straddling hover-expand to still invoke toggle, got \(toggled)")

        // Clicking the expanded header's outer margin (outside the compact wing width) should also toggle.
        panel.sendEvent(mouseEvent(.leftMouseDown, NSPoint(x: 10, y: 166), 0.16, 5, 1))
        panel.sendEvent(mouseEvent(.leftMouseUp, NSPoint(x: 10, y: 166), 0.18, 6, 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        precondition(toggled == 3, "Expected click on expanded header margin to invoke toggle, got \(toggled)")

        panel.makeKey()
        panel.setFrame(CGRect(x: -5000, y: -5200, width: 360, height: 232), display: true)
        precondition(panel.level == DesktopNotchPanel.notchLevel, "Level changed after makeKey/setFrame")
        panel.close()
    }

    @MainActor private static func checkTransparentCanvasAnchoringAndScrollFitting() {
        let probe = NSView()
        let canvasSize = CGSize(width: 416, height: 380)
        var measuredCardHeight: CGFloat = 0

        let makeMorphView: (Bool, CGFloat, CGFloat, CGFloat) -> AnyView = { expanded, width, height, xOffset in
            AnyView(
                DesktopNotchSurface(
                    expanded: expanded,
                    hovered: !expanded,
                    targetWidth: width,
                    targetHeight: height,
                    horizontalOffset: xOffset,
                    showShadow: true
                ) {
                    HeaderProbe(view: probe)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                    Color.black
                        .frame(width: 360, height: 300)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredCardHeight = $0 }
                        .opacity(expanded ? 1 : 0)
                }
            )
        }

        let host = NSHostingView(rootView: makeMorphView(false, 288, 38, 0))
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -5000, y: -5000), size: canvasSize),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        let frameInHost = probe.convert(probe.bounds, to: host)
        precondition(abs(frameInHost.minY) < 1, "Compact island inside transparent canvas drifted from top: \(frameInHost)")
        precondition(abs(frameInHost.midX - canvasSize.width / 2) < 1, "Compact island not horizontally centered in canvas: \(frameInHost)")
        precondition(abs(frameInHost.width - 288) < 1 && abs(frameInHost.height - 38) < 1, "Compact header size mismatch: \(frameInHost)")
        precondition(abs(measuredCardHeight - 300) < 1, "Mounted hidden card must still measure full height (300pt), got \(measuredCardHeight)")

        // Render-pixel check: while compact (288x38) with a 360x300 card mounted, the area below y=38
        // must remain clipped & transparent (proving the island morphs from 288x38 rather than snapping to 360x338).
        let sampleAlpha: (CGFloat, CGFloat) -> CGFloat = { x, yFromTop in
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                preconditionFailure("Failed to allocate bitmap rep for host")
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            let py = Int(max(0, min(CGFloat(rep.pixelsHigh - 1), yFromTop * CGFloat(rep.pixelsHigh) / host.bounds.height)))
            let px = Int(max(0, min(CGFloat(rep.pixelsWide - 1), x * CGFloat(rep.pixelsWide) / host.bounds.width)))
            return rep.colorAt(x: px, y: py)?.alphaComponent ?? 0
        }
        let compactHeaderAlpha = sampleAlpha(canvasSize.width / 2, 18)
        let compactBelowAlpha = sampleAlpha(canvasSize.width / 2, 120)
        precondition(compactHeaderAlpha > 0.9, "Compact island top bar should be opaque, got alpha \(compactHeaderAlpha)")
        precondition(compactBelowAlpha < 0.05, "Mounted card leaked below compact island height (38pt); alpha at y=120 was \(compactBelowAlpha)")

        // Expand to 360x338 and verify card region is now opaque while outer shadow margin stays clear.
        host.rootView = makeMorphView(true, 360, 338, 0)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        let expandedBodyAlpha = sampleAlpha(canvasSize.width / 2, 120)
        precondition(expandedBodyAlpha > 0.9, "Expanded island body should be opaque, got alpha \(expandedBodyAlpha)")

        // Verify off-center horizontalOffset shifts header anchor accurately.
        host.rootView = makeMorphView(false, 288, 38, -10)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        let shiftedFrame = probe.convert(probe.bounds, to: host)
        precondition(abs(shiftedFrame.midX - (canvasSize.width / 2 - 10)) < 1, "Expected horizontalOffset -10 to shift midX, got \(shiftedFrame.midX)")
        window.close()

        // Verify ViewThatFits + ScrollView + fixedSize(vertical: true) hugs short lists and caps tall lists
        // even inside a smaller host window (matching both DesktopNotchView and DesktopCompanionMenuBar).
        struct FittingList: View {
            let count: Int
            let maxHeight: CGFloat = 264
            var body: some View {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 60)
                    ViewThatFits(in: .vertical) {
                        rows
                        ScrollView(.vertical) { rows }
                            .frame(height: maxHeight)
                    }
                    .frame(maxHeight: maxHeight)
                    Color.clear.frame(height: 30)
                }
                .frame(width: 360)
                .fixedSize(horizontal: false, vertical: true)
            }
            var rows: some View {
                VStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { _ in
                        Color.clear.frame(height: 36)
                    }
                }
            }
        }

        for (count, expected): (Int, CGFloat) in [(2, 60 + 72 + 30), (3, 60 + 108 + 30), (14, 60 + 264 + 30)] {
            var reported: CGFloat = 0
            let host = NSHostingView(
                rootView: FittingList(count: count)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { reported = $0 }
            )
            let w = NSWindow(
                contentRect: CGRect(x: -5000, y: -5000, width: 360, height: 140),
                styleMask: .borderless, backing: .buffered, defer: false
            )
            w.contentView = host
            w.isReleasedWhenClosed = false
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            let fitHeight = host.fittingSize.height
            precondition(abs(fitHeight - expected) < 2, "count=\(count): expected fittingSize ~\(expected), got \(fitHeight)")
            precondition(abs(reported - expected) < 2, "count=\(count): expected onGeometryChange ~\(expected), got \(reported)")
            w.close()
        }
    }

    @MainActor private static func surface(expanded: Bool, probe: NSView) -> some View {
        DesktopNotchSurface(expanded: expanded) {
            HeaderProbe(view: probe).frame(width: 288, height: 38)
            if expanded { Color.black.frame(width: 360, height: 362) }
        }
    }
}
