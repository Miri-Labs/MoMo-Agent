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
#else
import UIKit

/// Direct UIKit responder handle for the iOS chat composer so tap-to-focus, blur, and IME commit
/// never stall behind SwiftUI `@FocusState` attribute-graph propagation.
@MainActor
final class NativeComposerController {
    weak var textView: ComposerUITextView?
    /// Non-`@Observable` focus mirror so `UITextViewDelegate.textViewDidBeginEditing` /
    /// `textViewDidEndEditing` never mutate SwiftUI `@State` synchronously inside
    /// `becomeFirstResponder()` / `resignFirstResponder()`.
    var isFocused: Bool = false
    private var pendingFocus: (active: Bool, moveCaretToEnd: Bool) = (false, false)
    private var focusGeneration: UInt64 = 0

    func attach(_ view: ComposerUITextView) {
        textView = view
        view.onWindowAttached = { [weak self, weak view] in
            guard let self, let view, self.pendingFocus.active else { return }
            let moveEnd = self.pendingFocus.moveCaretToEnd
            self.pendingFocus = (false, false)
            self.scheduleFocus(on: view, moveCaretToEnd: moveEnd)
        }
        if pendingFocus.active, view.window != nil {
            let moveEnd = pendingFocus.moveCaretToEnd
            pendingFocus = (false, false)
            scheduleFocus(on: view, moveCaretToEnd: moveEnd)
        }
    }

    func focus(moveCaretToEnd: Bool = false) {
        focusGeneration &+= 1
        guard let textView else {
            pendingFocus = (true, moveCaretToEnd)
            return
        }
        if textView.window == nil {
            pendingFocus = (true, moveCaretToEnd)
            return
        }
        pendingFocus = (false, false)
        scheduleFocus(on: textView, moveCaretToEnd: moveCaretToEnd)
    }

    func cancelPendingFocus() {
        focusGeneration &+= 1
        pendingFocus = (false, false)
    }

    func blur() {
        cancelPendingFocus()
        guard let textView, textView.isFirstResponder else { return }
        textView.resignFirstResponder()
    }

    /// Commits any in-flight IME marked text (e.g. Chinese Pinyin) right before sending so the
    /// final uncommitted syllable is never dropped when tapping Send.
    func commitPendingText() -> String {
        guard let textView else { return "" }
        if textView.markedTextRange != nil {
            textView.unmarkText()
        }
        textView.updatePlaceholderVisibility()
        textView.recalculateHeightIfNeeded(asyncDispatch: true)
        return textView.text ?? ""
    }

    /// Defers programmatic `becomeFirstResponder()` to the next RunLoop turn so it never runs
    /// synchronously inside SwiftUI's `.onChange` / `updateUIView` / `didMoveToWindow` commit
    /// transaction, preventing `UIKeyboardTaskQueue` contention during tab transitions.
    private func scheduleFocus(on textView: ComposerUITextView, moveCaretToEnd: Bool) {
        focusGeneration &+= 1
        let gen = focusGeneration
        DispatchQueue.main.async { [weak self, weak textView] in
            guard let self, let textView, self.focusGeneration == gen, textView.window != nil else { return }
            self.applyFocus(to: textView, moveCaretToEnd: moveCaretToEnd)
        }
    }

    private func applyFocus(to textView: ComposerUITextView, moveCaretToEnd: Bool) {
        // Position the caret BEFORE `becomeFirstResponder()` so UIKit starts the keyboard /
        // IME session once with the final selection rather than issuing a mid-handshake
        // selection-change IPC to `UIKeyboardTaskQueue`.
        let endRange: NSRange? = moveCaretToEnd
            ? NSRange(location: ((textView.text ?? "") as NSString).length, length: 0)
            : nil
        if let endRange, textView.selectedRange != endRange {
            textView.selectedRange = endRange
        }
        if !textView.isFirstResponder {
            _ = textView.becomeFirstResponder()
        }
        if let endRange {
            // Defer caret scrolling to the next turn after height / bounds settle.
            let gen = focusGeneration
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView, self.focusGeneration == gen, textView.window != nil else { return }
                let clampedEnd = min(endRange.location, ((textView.text ?? "") as NSString).length)
                textView.scrollRangeToVisible(NSRange(location: clampedEnd, length: 0))
            }
        }
    }
}

/// Native UIKit `UITextView` engineered for 120Hz chat typing and Chinese Pinyin IME composition:
/// - Owns full 44pt+ tap region directly (no SwiftUI padding dead zones);
/// - Constrains horizontal intrinsic/proposed width so long pasted or dispatched Today task drafts
///   always wrap vertically inside the composer pill instead of expanding the whole chat screen;
/// - Gates SwiftUI height notifications strictly on line-wrap deltas (`> 0.5pt`) so same-line
///   keystrokes trigger zero `.safeAreaInset` / `TabView` / `WKWebView` relayouts.
final class ComposerUITextView: UITextView {
    let placeholderLabel = UILabel()
    var onHeightChange: ((CGFloat) -> Void)?
    var onWindowAttached: (() -> Void)?
    var maxVisibleLines: Int = 5
    var minBoxHeight: CGFloat = 44
    var leadingInset: CGFloat = 4 {
        didSet {
            if abs(oldValue - leadingInset) > 0.5 {
                applyInsets()
                setNeedsLayout()
            }
        }
    }
    private(set) var lastReportedHeight: CGFloat = 44
    private var lastMeasuredWidth: CGFloat = 0

    override var intrinsicContentSize: CGSize {
        // Never advertise unwrapped single-line text width to UIKit / SwiftUI auto-sizing;
        // horizontal width is always owned by the SwiftUI composer HStack proposal.
        CGSize(width: UIView.noIntrinsicMetric, height: lastReportedHeight)
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        backgroundColor = .clear
        let baseFont = UIFont.systemFont(ofSize: PhoneTextStyle.body.size, weight: .regular)
        let scaledFont = UIFontMetrics(forTextStyle: .body).scaledFont(for: baseFont)
        font = scaledFont
        adjustsFontForContentSizeCategory = true
        let ink = UIColor(named: "PhoneInk") ?? .label
        textColor = ink
        tintColor = ink
        allowsEditingTextAttributes = false
        if #available(iOS 18.0, *) {
            supportsAdaptiveImageGlyph = false
        }
        // Keep `isScrollEnabled = true` permanently so importing a long (>5-line) Today draft
        // never flips TextKit 2 between non-scrolling and scrolling container modes right before
        // `becomeFirstResponder()`. Single-line drafts still cannot bounce or show scrollbars.
        isScrollEnabled = true
        bounces = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        contentInsetAdjustmentBehavior = .never
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        self.textContainer.lineFragmentPadding = 0
        self.textContainer.lineBreakMode = .byWordWrapping
        self.textContainer.widthTracksTextView = true
        applyInsets()

        placeholderLabel.font = scaledFont
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = (UIColor(named: "PhoneMuted") ?? .secondaryLabel).withAlphaComponent(0.75)
        placeholderLabel.numberOfLines = 1
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false
        addSubview(placeholderLabel)
    }

    private func applyInsets() {
        let lineHeight = ceil((font ?? .systemFont(ofSize: PhoneTextStyle.body.size)).lineHeight)
        let verticalInset = max(10, floor((minBoxHeight - lineHeight) / 2))
        textContainerInset = UIEdgeInsets(top: verticalInset, left: leadingInset, bottom: verticalInset, right: 4)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onWindowAttached?()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = textContainerInset
        let labelWidth = max(0, bounds.width - inset.left - inset.right)
        let lineHeight = ceil((font ?? .systemFont(ofSize: PhoneTextStyle.body.size)).lineHeight)
        placeholderLabel.frame = CGRect(x: inset.left, y: inset.top, width: labelWidth, height: lineHeight)
        if contentOffset.x != 0 {
            contentOffset.x = 0
        }
        if bounds.width > 1, abs(bounds.width - lastMeasuredWidth) > 0.5 {
            lastMeasuredWidth = bounds.width
            recalculateHeightIfNeeded(asyncDispatch: true)
        }
    }

    func updatePlaceholderVisibility() {
        let shouldHide = !(text ?? "").isEmpty
        if placeholderLabel.isHidden != shouldHide {
            placeholderLabel.isHidden = shouldHide
        }
    }

    func fittedBoxHeight(forWidth width: CGFloat) -> CGFloat {
        guard width > 1 else { return minBoxHeight }
        let lineHeight = ceil((font ?? .systemFont(ofSize: PhoneTextStyle.body.size)).lineHeight)
        let maxHeight = ceil(lineHeight * CGFloat(maxVisibleLines) + textContainerInset.top + textContainerInset.bottom)
        let fitting = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return min(maxHeight, max(minBoxHeight, ceil(fitting)))
    }

    func recalculateHeightIfNeeded(asyncDispatch: Bool = false) {
        let width = bounds.width > 1 ? bounds.width : lastMeasuredWidth
        guard width > 1 else { return }
        let lineHeight = ceil((font ?? .systemFont(ofSize: PhoneTextStyle.body.size)).lineHeight)
        let maxHeight = ceil(lineHeight * CGFloat(maxVisibleLines) + textContainerInset.top + textContainerInset.bottom)
        let fitting = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let clamped = min(maxHeight, max(minBoxHeight, ceil(fitting)))
        let shouldScroll = fitting > maxHeight + 1.0
        if showsVerticalScrollIndicator != shouldScroll {
            showsVerticalScrollIndicator = shouldScroll
        }
        if bounces != shouldScroll {
            bounces = shouldScroll
        }
        if contentOffset.x != 0 {
            contentOffset.x = 0
        }
        guard abs(clamped - lastReportedHeight) > 0.5 else { return }
        lastReportedHeight = clamped
        if asyncDispatch {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onHeightChange?(clamped)
            }
        } else {
            onHeightChange?(clamped)
        }
    }
}

/// Zero-SwiftUI-round-trip `UITextView` wrapper for iOS chat composition.
/// Only reads `externalRevision` during SwiftUI updates so normal user typing and Chinese Pinyin
/// `markedTextRange` composition trigger zero `updateUIView` loops.
struct NativeComposerTextView: UIViewRepresentable {
    let placeholder: String
    let inputID: String
    let leadingPadding: CGFloat
    let controller: NativeComposerController
    let externalRevision: UInt64
    let readExternalText: () -> String
    let onCommitText: (String) -> Void
    let onHasTextChange: (Bool) -> Void
    let onFocusChange: (Bool) -> Void
    let onHeightChange: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onCommitText: onCommitText,
            onHasTextChange: onHasTextChange,
            onFocusChange: onFocusChange
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ComposerUITextView, context: Context) -> CGSize? {
        // Strictly honor SwiftUI's finite proposed width (including 0pt min-width probes) so a
        // UITextView containing a long single-line draft never expands past screen width.
        let width: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            width = max(0, proposedWidth)
        } else {
            width = uiView.bounds.width > 1 ? uiView.bounds.width : 120
        }
        let height: CGFloat
        if let proposedHeight = proposal.height, proposedHeight.isFinite {
            height = max(uiView.minBoxHeight, proposedHeight)
        } else {
            height = uiView.fittedBoxHeight(forWidth: max(1, width))
        }
        return CGSize(width: width, height: height)
    }

    func makeUIView(context: Context) -> ComposerUITextView {
        let view = ComposerUITextView()
        view.leadingInset = leadingPadding
        view.accessibilityIdentifier = inputID
        view.accessibilityLabel = placeholder
        view.placeholderLabel.text = placeholder
        view.onHeightChange = onHeightChange
        view.delegate = context.coordinator

        let initial = readExternalText()
        view.text = initial
        context.coordinator.lastSyncedText = initial
        context.coordinator.lastExternalRevision = externalRevision
        let initialHasText = !initial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        context.coordinator.lastHasText = initialHasText
        view.updatePlaceholderVisibility()
        controller.attach(view)
        if initialHasText {
            DispatchQueue.main.async { [onHasTextChange] in
                onHasTextChange(true)
            }
        }
        return view
    }

    func updateUIView(_ view: ComposerUITextView, context: Context) {
        context.coordinator.onCommitText = onCommitText
        context.coordinator.onHasTextChange = onHasTextChange
        context.coordinator.onFocusChange = onFocusChange
        view.onHeightChange = onHeightChange
        if view.leadingInset != leadingPadding {
            view.leadingInset = leadingPadding
        }
        if view.accessibilityIdentifier != inputID {
            view.accessibilityIdentifier = inputID
        }
        if view.placeholderLabel.text != placeholder {
            view.placeholderLabel.text = placeholder
            view.accessibilityLabel = placeholder
        }
        controller.attach(view)

        guard externalRevision != context.coordinator.lastExternalRevision else { return }
        context.coordinator.lastExternalRevision = externalRevision
        let external = readExternalText()
        if view.text != external {
            if view.markedTextRange != nil, external.isEmpty {
                view.unmarkText()
            }
            view.text = external
            context.coordinator.lastSyncedText = external
            view.updatePlaceholderVisibility()
            view.recalculateHeightIfNeeded(asyncDispatch: true)
            let hasText = !external.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasText != context.coordinator.lastHasText {
                context.coordinator.lastHasText = hasText
                DispatchQueue.main.async { [onHasTextChange] in
                    onHasTextChange(hasText)
                }
            }
        }
    }

    static func dismantleUIView(_ uiView: ComposerUITextView, coordinator: Coordinator) {
        uiView.onWindowAttached = nil
        uiView.onHeightChange = nil
        uiView.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var onCommitText: (String) -> Void
        var onHasTextChange: (Bool) -> Void
        var onFocusChange: (Bool) -> Void
        var lastSyncedText: String = ""
        var lastExternalRevision: UInt64 = 0
        var lastHasText: Bool = false

        init(
            onCommitText: @escaping (String) -> Void,
            onHasTextChange: @escaping (Bool) -> Void,
            onFocusChange: @escaping (Bool) -> Void
        ) {
            self.onCommitText = onCommitText
            self.onHasTextChange = onHasTextChange
            self.onFocusChange = onFocusChange
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            onFocusChange(true)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            let current = textView.text ?? ""
            if current != lastSyncedText {
                lastSyncedText = current
                onCommitText(current)
            }
            onFocusChange(false)
        }

        func textViewDidChange(_ textView: UITextView) {
            guard let composer = textView as? ComposerUITextView else { return }
            let current = composer.text ?? ""
            composer.updatePlaceholderVisibility()
            composer.recalculateHeightIfNeeded(asyncDispatch: false)
            let hasText = !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasText != lastHasText {
                lastHasText = hasText
                onHasTextChange(hasText)
            }
            // Never push intermediate marked text (e.g. Chinese Pinyin syllables) into SwiftUI or store.
            guard composer.markedTextRange == nil else { return }
            if current != lastSyncedText {
                lastSyncedText = current
                onCommitText(current)
            }
        }
    }
}
#endif

extension View {
    @ViewBuilder func composerSurface() -> some View {
        momoElevatedCard(cornerRadius: 24, shadowStrength: 0.85)
    }
}
