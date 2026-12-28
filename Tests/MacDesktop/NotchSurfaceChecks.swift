import AppKit
import SwiftUI

private struct HeaderProbe: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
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
        print("Notch surface checks passed: compact header remains at top and notch panel stays above menu bar")
    }

    @MainActor private static func checkNotchPanelLevelAndClick() {
        let compactRect = CGRect(x: -5000, y: -5000, width: 274, height: 32)
        let panel = DesktopNotchPanel(contentRect: compactRect)
        precondition(
            panel.level == DesktopNotchPanel.notchLevel && panel.level.rawValue > NSWindow.Level.statusBar.rawValue,
            "Notch panel level must be statusBar+1 (\(DesktopNotchPanel.notchLevel.rawValue)), got \(panel.level.rawValue)"
        )
        precondition(panel.isFloatingPanel && panel.styleMask.contains(.nonactivatingPanel) && !panel.hidesOnDeactivate)
        if let screen = NSScreen.screens.first {
            let topRect = CGRect(x: screen.frame.midX - 137, y: screen.frame.maxY - 32, width: 274, height: 32)
            precondition(
                panel.constrainFrameRect(topRect, to: screen) == topRect,
                "Notch panel must not be clamped below the menu bar"
            )
        }

        var toggled = 0
        let host = NSHostingView(
            rootView: DesktopNotchSurface(expanded: false) {
                Button(action: { toggled += 1 }) {
                    Color.clear.frame(width: 274, height: 32).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        )
        host.sizingOptions = []
        panel.contentView = host
        panel.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        precondition(panel.level == DesktopNotchPanel.notchLevel, "Level changed after orderFrontRegardless")

        let now = ProcessInfo.processInfo.systemUptime
        let mouseEvent: (NSEvent.EventType, TimeInterval, Int, Float) -> NSEvent = { type, dt, num, pressure in
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 20, y: 16), modifierFlags: [],
                timestamp: now + dt, windowNumber: panel.windowNumber, context: nil,
                eventNumber: num, clickCount: 1, pressure: pressure
            )!
        }
        panel.sendEvent(mouseEvent(.leftMouseDown, 0, 1, 1))
        panel.sendEvent(mouseEvent(.leftMouseUp, 0.02, 2, 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        precondition(toggled == 1, "Expected click on compact notch panel to invoke toggle once, got \(toggled)")

        panel.makeKey()
        panel.setFrame(CGRect(x: -5000, y: -5200, width: 360, height: 232), display: true)
        precondition(panel.level == DesktopNotchPanel.notchLevel, "Level changed after makeKey/setFrame")
        panel.close()
    }

    @MainActor private static func surface(expanded: Bool, probe: NSView) -> some View {
        DesktopNotchSurface(expanded: expanded) {
            HeaderProbe(view: probe).frame(width: 288, height: 38)
            if expanded { Color.black.frame(width: 360, height: 362) }
        }
    }
}
