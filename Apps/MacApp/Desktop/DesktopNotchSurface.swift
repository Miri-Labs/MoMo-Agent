import AppKit
import SwiftUI

final class DesktopNotchPanel: NSPanel {
    static let notchLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)

    var onEscape: (() -> Void)?
    var onUndo: (() -> Bool)?

    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        title = "MoMo"
        // Set isFloatingPanel before level: AppKit's setter resets level to .floating (3),
        // which drops the notch behind the menu bar (24) and blocks hover/click hit-testing.
        isFloatingPanel = true
        level = Self.notchLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        becomesKeyOnlyIfNeeded = true
        allowsToolTipsWhenApplicationIsInactive = true
        hidesOnDeactivate = false
        canHide = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command,
           event.charactersIgnoringModifiers?.lowercased() == "z",
           onUndo?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

enum DesktopNotchMotion {
    static let hoverSpring = Animation.spring(response: 0.24, dampingFraction: 0.58)
    static let pressSpring = Animation.spring(response: 0.14, dampingFraction: 0.78)
    static let expandSpring = Animation.spring(response: 0.36, dampingFraction: 0.78)
    static let collapseSpring = Animation.spring(response: 0.26, dampingFraction: 0.90)
    static let resizeSpring = Animation.spring(response: 0.28, dampingFraction: 0.84)
    static let contentAppearAnimation = Animation.easeOut(duration: 0.22)
    static let contentDisappearAnimation = Animation.easeOut(duration: 0.14)
    static let collapseSettleDuration: Duration = .milliseconds(340)
    static let shrinkCanvasSettleDuration: Duration = .milliseconds(380)

    static func avatarScale(expanded: Bool, hovered: Bool, pressed: Bool, reduced: Bool) -> CGFloat {
        if reduced { return 1.0 }
        if pressed { return 0.94 }
        if !expanded && hovered { return 1.12 }
        if expanded && hovered { return 1.06 }
        return 1.0
    }
}

struct DesktopNotchSurface<Content: View>: View {
    let expanded: Bool
    var targetWidth: CGFloat? = nil
    var targetHeight: CGFloat? = nil
    var horizontalOffset: CGFloat = 0
    var showShadow: Bool = false
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = UnevenRoundedRectangle(
            bottomLeadingRadius: expanded ? 24 : 12,
            bottomTrailingRadius: expanded ? 24 : 12,
            style: .continuous
        )
        VStack(spacing: 0) { content }
            .frame(width: targetWidth, height: targetHeight, alignment: .top)
            .frame(
                maxWidth: targetWidth == nil ? .infinity : nil,
                maxHeight: targetHeight == nil ? .infinity : nil,
                alignment: .top
            )
            .foregroundStyle(.white)
            .background {
                ZStack {
                    Color.black
                    if !reduceTransparency {
                        ZStack {
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0.0),
                                    .init(color: Color(red: 0.03, green: 0.03, blue: 0.04), location: 0.16),
                                    .init(color: Color(red: 0.075, green: 0.075, blue: 0.088), location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            RadialGradient(
                                colors: [.white.opacity(0.045), .clear],
                                center: .topLeading,
                                startRadius: 4,
                                endRadius: 220
                            )
                        }
                        .opacity(expanded ? 1 : 0)
                    }
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .white.opacity(0.08), location: 0.25),
                            .init(color: .white.opacity(0.16), location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
                .opacity(expanded ? 1 : 0)
                .allowsHitTesting(false)
            }
            .shadow(
                color: .black.opacity(showShadow && expanded ? 0.44 : 0),
                radius: showShadow && expanded ? 16 : 0,
                x: 0,
                y: showShadow && expanded ? 8 : 0
            )
            .offset(x: horizontalOffset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
    }
}
