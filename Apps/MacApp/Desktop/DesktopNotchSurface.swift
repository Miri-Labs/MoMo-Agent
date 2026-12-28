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

struct DesktopNotchSurface<Content: View>: View {
    let expanded: Bool
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = UnevenRoundedRectangle(
            bottomLeadingRadius: expanded ? 24 : 12,
            bottomTrailingRadius: expanded ? 24 : 12,
            style: .continuous
        )
        VStack(spacing: 0) { content }
            // AppKit owns the resize animation. The compact content must remain
            // at the top of the still-large window throughout its collapse.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .foregroundStyle(.white)
            .background {
                if expanded && !reduceTransparency {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.0),
                            .init(color: Color(red: 0.03, green: 0.03, blue: 0.04), location: 0.16),
                            .init(color: Color(red: 0.075, green: 0.075, blue: 0.088), location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    Color.black
                }
            }
            .clipShape(shape)
            .overlay {
                if expanded {
                    shape.strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .white.opacity(0.08), location: 0.25),
                                .init(color: .white.opacity(0.15), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
                }
            }
            .ignoresSafeArea()
    }
}
