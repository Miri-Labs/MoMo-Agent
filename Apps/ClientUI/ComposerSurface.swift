import SwiftUI
#if os(macOS)
import AppKit

/// Zero-overhead Return / Shift+Return key interceptor that attaches an invisible NSView probe
/// instead of wrapping SwiftUI's TextField inside a nested NSHostingController (eliminating double layout on every keystroke).
struct ComposerReturnKeyHandler<Content: View>: View {
    var send: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .background(ComposerReturnKeyProbe(send: send))
    }
}

struct ComposerReturnKeyProbe: NSViewRepresentable {
    var send: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let probe = NSView(frame: .zero)
        context.coordinator.probe = probe
        context.coordinator.send = send
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator = context.coordinator] event in
            let handled = MainActor.assumeIsolated {
                guard let coordinator else { return false }
                return coordinator.handle(event) == nil
            }
            return handled ? nil : event
        }
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.probe = nsView
        context.coordinator.send = send
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor {
            NSEvent.removeMonitor(monitor)
        }
        coordinator.monitor = nil
        coordinator.probe = nil
        coordinator.send = {}
    }

    @MainActor final class Coordinator {
        weak var probe: NSView?
        var send: () -> Void = {}
        var monitor: Any?

        func handle(_ event: NSEvent) -> NSEvent? {
            guard event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76,
                  let probe, !probe.isHiddenOrHasHiddenAncestor,
                  let window = probe.window, window.isKeyWindow, event.window === window,
                  let editor = window.firstResponder as? NSTextView,
                  let field = editor.delegate as? NSTextField,
                  field.isEnabled, editor.isEditable,
                  field.currentEditor() === editor else { return event }
            let probeRect = probe.convert(probe.bounds, to: nil).insetBy(dx: -12, dy: -12)
            let fieldRect = field.convert(field.bounds, to: nil)
            guard probeRect.intersects(fieldRect) else { return event }
            let modifiers = event.modifierFlags.intersection([.shift, .command, .option, .control])
            if modifiers == .command {
                return editor.hasMarkedText() || event.isARepeat ? nil : event
            }
            guard !editor.hasMarkedText() else { return event }
            if modifiers == .shift {
                editor.insertNewlineIgnoringFieldEditor(nil)
                return nil
            }
            guard modifiers.isEmpty else { return event }
            if !event.isARepeat { send() }
            return nil
        }
    }
}

/// Preserves a single structural identity for the Mac composer `TextField` across compact/expanded transitions
/// so AppKit never tears down the active `NSTextField` or its field editor while the user is typing.
struct MacComposerAdaptiveLayout: Layout {
    var expanded: Bool
    var hasAttachmentControl: Bool
    var hasTopAccessories: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = (proposal.width?.isFinite == true) ? max(180, proposal.width!) : 480
        let offset = hasAttachmentControl ? 1 : 0
        guard subviews.count >= offset + 3 else { return CGSize(width: width, height: 44) }
        let attachSize = hasAttachmentControl ? subviews[0].sizeThatFits(.unspecified) : .zero
        let hintSize = subviews[offset + 1].sizeThatFits(.unspecified)
        let sendSize = subviews[offset + 2].sizeThatFits(.unspecified)

        if expanded {
            let topPad: CGFloat = hasTopAccessories ? 8 : 13
            let inputWidth = max(60, width - 30)
            let inputSize = subviews[offset].sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
            let toolbarHeight = max(attachSize.height, sendSize.height, hintSize.height)
            return CGSize(width: width, height: topPad + inputSize.height + 8 + toolbarHeight + 7)
        } else {
            let leading: CGFloat = hasAttachmentControl ? (7 + attachSize.width + 7 + 2) : 17
            let trailing: CGFloat = 7 + sendSize.width + 7
            let inputWidth = max(60, width - leading - trailing)
            let inputSize = subviews[offset].sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
            let height = max(44, inputSize.height + 16, attachSize.height + 14, sendSize.height + 14)
            return CGSize(width: width, height: height)
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let offset = hasAttachmentControl ? 1 : 0
        guard subviews.count >= offset + 3 else { return }
        let attachSize = hasAttachmentControl ? subviews[0].sizeThatFits(.unspecified) : .zero
        let hintSize = subviews[offset + 1].sizeThatFits(.unspecified)
        let sendSize = subviews[offset + 2].sizeThatFits(.unspecified)

        if expanded {
            let topPad: CGFloat = hasTopAccessories ? 8 : 13
            let inputWidth = max(60, bounds.width - 30)
            let inputSize = subviews[offset].sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
            subviews[offset].place(
                at: CGPoint(x: bounds.minX + 15, y: bounds.minY + topPad),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: inputWidth, height: inputSize.height)
            )
            let toolbarHeight = max(attachSize.height, sendSize.height, hintSize.height)
            let toolbarCenterY = bounds.minY + topPad + inputSize.height + 8 + toolbarHeight * 0.5
            if hasAttachmentControl {
                subviews[0].place(
                    at: CGPoint(x: bounds.minX + 8, y: toolbarCenterY),
                    anchor: .leading,
                    proposal: ProposedViewSize(attachSize)
                )
            }
            subviews[offset + 2].place(
                at: CGPoint(x: bounds.maxX - 8, y: toolbarCenterY),
                anchor: .trailing,
                proposal: ProposedViewSize(sendSize)
            )
            subviews[offset + 1].place(
                at: CGPoint(x: bounds.maxX - 8 - sendSize.width - 8, y: toolbarCenterY),
                anchor: .trailing,
                proposal: ProposedViewSize(hintSize)
            )
        } else {
            let leading: CGFloat = hasAttachmentControl ? (7 + attachSize.width + 7 + 2) : 17
            let trailing: CGFloat = 7 + sendSize.width + 7
            let inputWidth = max(60, bounds.width - leading - trailing)
            let inputSize = subviews[offset].sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
            let midY = bounds.midY
            if hasAttachmentControl {
                subviews[0].place(
                    at: CGPoint(x: bounds.minX + 7, y: midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(attachSize)
                )
            }
            subviews[offset].place(
                at: CGPoint(x: bounds.minX + leading, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: inputWidth, height: inputSize.height)
            )
            subviews[offset + 2].place(
                at: CGPoint(x: bounds.maxX - 7, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(sendSize)
            )
            subviews[offset + 1].place(
                at: CGPoint(x: bounds.maxX - 7 - sendSize.width - 8, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(hintSize)
            )
        }
    }
}
#endif

extension View {
    @ViewBuilder func composerSurface() -> some View {
        momoElevatedCard(cornerRadius: 24, shadowStrength: 0.85)
    }
}
