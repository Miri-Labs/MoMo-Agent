import AppKit
import SwiftUI

/// Content extends behind the native controls without a separate titlebar surface.
/// Deliberately avoids `isMovableByWindowBackground = true` on the whole window so AppKit never
/// intercepts hit-testing/drag gestures inside WKWebView, NSTableView, NSTextView, or buttons.
struct DesktopWindowChrome: NSViewRepresentable {
    final class Host: NSView {
        private weak var configuredWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyChrome(force: true)
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyChrome(force: true)
        }

        func applyChrome(force: Bool = false) {
            guard let window else { return }
            guard force || configuredWindow !== window else { return }
            configuredWindow = window
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            if window.toolbar != nil { window.toolbar = nil }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
            if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
            window.backgroundColor = NSColor(MoMoPalette.sidebar)
        }
    }

    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ nsView: Host, context: Context) { nsView.applyChrome() }
}

/// Explicit window-drag region (equivalent to Grok Bot's `--sand-app-region: drag`) placed only in header chrome.
struct DesktopWindowDragRegion: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

/// Shared layout metrics for the desktop window shell (44pt top chrome bar, leading rail, and right inspector).
enum DesktopTopChromeLayout {
    static let barHeight: CGFloat = 44
    static let leadingRailWidth: CGFloat = 74
    static let stageTrailingMargin: CGFloat = 8
    static let inspectorGutterWidth: CGFloat = 8
    static let minInspectorWidth: CGFloat = 320
    static let maxInspectorWidth: CGFloat = 520
    static let trailingInset: CGFloat = 12

    static func clampedInspectorWidth(_ width: CGFloat) -> CGFloat {
        min(maxInspectorWidth, max(minInspectorWidth, width))
    }
}

/// Geometry constants and shared feather halo for the borderless floating MoMo identity badge
/// overlaid at the top center of the desktop chat transcript card.
enum DesktopChatFloatingHeaderLayout {
    static let topOffset: CGFloat = 14
    static let avatarSize: CGFloat = 50
    static let wordmarkSize: CGFloat = 12
    static let wordmarkSpacing: CGFloat = 4
    static let haloWidth: CGFloat = 126
    static let haloHeight: CGFloat = 122
    static let haloOffsetY: CGFloat = 3
    /// Top scroll clearance so the very first message and anchor jumps start cleanly below
    /// the floating mascot + wordmark, while scrolled messages flow past both sides.
    static let transcriptHeaderInset: CGFloat = 84

    /// Pane-colored elliptical feather backdrop centered inside its frame so all four edges reach
    /// alpha 0 without clipping, shifted slightly down via `haloOffsetY` to cradle the wordmark.
    static var featherHalo: some View {
        EllipticalGradient(
            stops: [
                .init(color: MoMoPalette.pane, location: 0.0),
                .init(color: MoMoPalette.pane.opacity(0.96), location: 0.52),
                .init(color: MoMoPalette.pane.opacity(0.52), location: 0.76),
                .init(color: MoMoPalette.pane.opacity(0.0), location: 1.0),
            ],
            center: .center,
            startRadiusFraction: 0.0,
            endRadiusFraction: 0.5
        )
        .frame(width: haloWidth, height: haloHeight)
        .offset(y: haloOffsetY)
        .allowsHitTesting(false)
    }
}

