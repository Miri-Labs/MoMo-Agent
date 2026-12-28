import Foundation
import CoreGraphics

/// Global screen coordinates; the physical camera housing is never a content area.
struct DesktopNotchLayout: Equatable {
    static let expandedShadowHorizontalPadding: CGFloat = 28
    static let expandedShadowBottomPadding: CGFloat = 36

    let screen: CGRect
    let notch: CGRect
    init?(screen: CGRect, safeTop: CGFloat, left: CGRect?, right: CGRect?) {
        guard safeTop > 0, let left, let right, right.minX > left.maxX,
              left.maxX > screen.minX, right.minX < screen.maxX else { return nil }
        self.screen = screen
        notch = CGRect(x: left.maxX, y: screen.maxY - safeTop, width: right.minX - left.maxX, height: safeTop)
    }
    var topPadding: CGFloat { notch.height }
    var compactWidth: CGFloat { notch.width + 88 }
    var expandedWidth: CGFloat { min(screen.width - 24, max(360, notch.width + 100)) }
    var compactFrame: CGRect {
        frame(width: compactWidth, height: notch.height)
    }
    func expandedFrame(contentHeight: CGFloat) -> CGRect {
        frame(width: expandedWidth, height: min(contentHeight + topPadding, screen.height - 32))
    }
    /// Transparent canvas frame holding both compact and expanded islands plus their soft shadow
    /// without clipping during SwiftUI spring transitions. Always flush with `screen.maxY`.
    func expandedCanvasFrame(contentHeight: CGFloat) -> CGRect {
        let visible = expandedFrame(contentHeight: contentHeight)
        let minX = max(screen.minX, min(visible.minX, compactFrame.minX) - Self.expandedShadowHorizontalPadding)
        let maxX = min(screen.maxX, max(visible.maxX, compactFrame.maxX) + Self.expandedShadowHorizontalPadding)
        let height = min(visible.height + Self.expandedShadowBottomPadding, screen.height)
        return CGRect(x: minX, y: screen.maxY - height, width: maxX - minX, height: height)
    }
    /// Visible island rect in the panel's AppKit window coordinates (`y = 0` at bottom of `panelFrame`).
    func visibleFrame(inPanelFrame panelFrame: CGRect, expanded: Bool, contentHeight: CGFloat) -> CGRect {
        let target = expanded ? expandedFrame(contentHeight: contentHeight) : compactFrame
        return CGRect(
            x: target.minX - panelFrame.minX,
            y: target.minY - panelFrame.minY,
            width: target.width,
            height: target.height
        )
    }
    /// Horizontal offset from the panel's center to the target island's center (`0` on centered displays).
    func islandHorizontalOffset(expanded: Bool, inExpandedCanvas: Bool) -> CGFloat {
        guard inExpandedCanvas else { return 0 }
        let target = expanded ? expandedFrame(contentHeight: 0) : compactFrame
        return target.midX - expandedCanvasFrame(contentHeight: 0).midX
    }
    private func frame(width: CGFloat, height: CGFloat) -> CGRect {
        let center = notch.midX
        let x = min(max(center - width / 2, screen.minX + 12), screen.maxX - width - 12)
        return CGRect(x: x, y: screen.maxY - height, width: width, height: height)
    }
}
