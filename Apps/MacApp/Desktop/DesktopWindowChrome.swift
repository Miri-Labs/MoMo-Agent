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

/// Pure horizontal placement solver for the compact chat identity in the 44pt top chrome bar.
/// Centers over the active white chat card (accounting for the left rail and collapsible right
/// inspector) while clamping cleanly clear of macOS traffic lights and right-aligned toolbar controls.
enum DesktopTopChromeLayout {
    static let barHeight: CGFloat = 44
    static let leadingRailWidth: CGFloat = 74
    static let stageTrailingMargin: CGFloat = 8
    static let inspectorGutterWidth: CGFloat = 8
    static let minInspectorWidth: CGFloat = 320
    static let maxInspectorWidth: CGFloat = 520
    static let trailingInset: CGFloat = 12
    static let leadingGap: CGFloat = 10
    static let trailingGap: CGFloat = 12
    static let defaultTrailingControlsWidth: CGFloat = 260
    static let defaultFullIdentityWidth: CGFloat = 78
    static let defaultCompactIdentityWidth: CGFloat = 34

    enum IdentityPresentation: Equatable, Sendable {
        case full
        case mascotOnly
        case hidden
    }

    struct Placement: Equatable, Sendable {
        let presentation: IdentityPresentation
        /// Leading X coordinate of the compact identity in the top chrome bar (`0...barWidth`).
        let minX: CGFloat
        /// Active rendered width used to compute `minX` and `maxX` (0 when `.hidden`).
        let width: CGFloat
        /// Horizontal center X of the compact identity.
        var centerX: CGFloat { minX + width / 2 }
        /// Trailing X coordinate of the compact identity.
        var maxX: CGFloat { minX + width }
        /// Horizontal center X of the chat pane below the chrome bar.
        let chatPaneCenterX: CGFloat
        /// Safe horizontal width available between traffic-lights clearance and trailing controls.
        let availableWidth: CGFloat
    }

    static func clampedInspectorWidth(_ width: CGFloat) -> CGFloat {
        min(maxInspectorWidth, max(minInspectorWidth, width))
    }

    static func resolve(
        barWidth: CGFloat,
        inspectorOpen: Bool,
        inspectorWidth: CGFloat,
        trailingControlsWidth: CGFloat,
        fullIdentityWidth: CGFloat = defaultFullIdentityWidth,
        compactIdentityWidth: CGFloat = defaultCompactIdentityWidth
    ) -> Placement {
        let inspectorOccupied: CGFloat = inspectorOpen
            ? clampedInspectorWidth(inspectorWidth) + inspectorGutterWidth
            : 0
        let chatPaneMinX = leadingRailWidth
        let chatPaneMaxX = max(chatPaneMinX, barWidth - stageTrailingMargin - inspectorOccupied)
        let desiredCenterX = (chatPaneMinX + chatPaneMaxX) / 2

        let safeMinX = leadingRailWidth + leadingGap
        let safeMaxX = barWidth - max(0, trailingControlsWidth) - trailingGap
        let availableWidth = max(0, safeMaxX - safeMinX)

        let fullW = max(1, fullIdentityWidth)
        let compactW = max(1, min(compactIdentityWidth, fullW))

        let presentation: IdentityPresentation
        let activeWidth: CGFloat
        if availableWidth >= fullW {
            presentation = .full
            activeWidth = fullW
        } else if availableWidth >= compactW {
            presentation = .mascotOnly
            activeWidth = compactW
        } else {
            return Placement(
                presentation: .hidden,
                minX: safeMinX,
                width: 0,
                chatPaneCenterX: desiredCenterX,
                availableWidth: availableWidth
            )
        }

        let maxBound = max(safeMinX, safeMaxX - activeWidth)
        let snappedMinX = ((desiredCenterX - activeWidth / 2) * 2).rounded() / 2
        let minX = min(maxBound, max(safeMinX, snappedMinX))

        return Placement(
            presentation: presentation,
            minX: minX,
            width: activeWidth,
            chatPaneCenterX: desiredCenterX,
            availableWidth: availableWidth
        )
    }
}

