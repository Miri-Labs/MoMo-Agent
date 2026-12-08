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

/// Isolated editing flag observed ONLY by `RemoteIdentityHeader` so pausing the Avatar WKWebView
/// while the keyboard is up never re-evaluates `RemoteConversationView`, `PhoneTranscriptHost`,
/// or `ClientComposer`.
@MainActor @Observable
final class ComposerEditingState {
    var isEditing = false
}

/// Direct UIKit responder handle for the iOS chat composer so tap-to-focus, blur, and IME commit
/// never stall behind SwiftUI `@FocusState` attribute-graph propagation.
@MainActor
final class NativeComposerController {
    weak var textView: ComposerUITextView?
    weak var editingState: ComposerEditingState?
    /// Non-`@Observable` focus mirror so `UITextViewDelegate.textViewDidBeginEditing` /
    /// `textViewDidEndEditing` never mutate SwiftUI `@State` synchronously inside
    /// `becomeFirstResponder()` / `resignFirstResponder()`.
    private(set) var isFocused = false
    private var pendingFocus: (active: Bool, moveCaretToEnd: Bool) = (false, false)
    private var focusGeneration: UInt64 = 0
    private var focusComposeTask: Task<Void, Never>?
    private var editingStateTask: Task<Void, Never>?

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
        cancelPendingComposeScroll()
        guard let textView, textView.isFirstResponder else { return }
        textView.resignFirstResponder()
    }

    func handleFocusChange(_ focused: Bool, onCompose: @escaping () -> Void) {
        isFocused = focused
        cancelPendingComposeScroll()
        editingStateTask?.cancel()
        editingStateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if !focused {
                // Brief settle delay before resuming the Avatar WKWebView on keyboard dismiss so
                // rapid collapse/expand cycles never wake WebKit DisplayLink mid-transition.
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, !self.isFocused else { return }
            }
            if self.editingState?.isEditing != focused {
                self.editingState?.isEditing = focused
            }
        }
        guard focused else { return }
        // Wait until the iOS keyboard presentation settles before asking WKWebView to scroll,
        // without mutating SwiftUI @State inside textViewDidBeginEditing / textViewDidEndEditing.
        focusComposeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled, let self, self.isFocused, self.textView?.isFirstResponder == true else { return }
            onCompose()
        }
    }

    func cancelPendingComposeScroll() {
        focusComposeTask?.cancel()
        focusComposeTask = nil
    }

    func resetEditingState() {
        editingStateTask?.cancel()
        editingStateTask = nil
        if editingState?.isEditing == true {
            editingState?.isEditing = false
        }
    }

    /// Commits any in-flight IME marked text (e.g. Chinese Pinyin) right before sending so the
    /// final uncommitted syllable is never dropped when tapping Send.
    func commitPendingText() -> String {
        guard let textView else { return "" }
        if textView.markedTextRange != nil {
            textView.unmarkText()
        }
        textView.updatePlaceholderVisibility()
        textView.setNeedsLayout()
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
        let wasFirstResponder = textView.isFirstResponder
        // Only move the caret to the end on a fresh focus entry (e.g. voice merge or Todo dispatch);
        // never override user-placed selection or active IME composition while already editing.
        // Position the caret BEFORE `becomeFirstResponder()` so UIKit starts the keyboard /
        // IME session once with the final selection rather than issuing a mid-handshake
        // selection-change IPC to `UIKeyboardTaskQueue`.
        let endRange: NSRange? = (moveCaretToEnd && !wasFirstResponder && textView.markedTextRange == nil)
            ? NSRange(location: ((textView.text ?? "") as NSString).length, length: 0)
            : nil
        if let endRange, textView.selectedRange != endRange {
            textView.selectedRange = endRange
        }
        if !wasFirstResponder {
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
        // Keep `isScrollEnabled = true` permanently so TextKit keeps updating `contentSize`
        // without flipping between non-scrolling and scrolling container modes right before
        // `becomeFirstResponder()`. With bouncing disabled, only overflow scrolls.
        isScrollEnabled = true
        bounces = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = true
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
        let verticalSpace = max(0, minBoxHeight - lineHeight)
        let topInset = max(8, floor(verticalSpace / 2))
        let bottomInset = max(8, verticalSpace - topInset)
        textContainerInset = UIEdgeInsets(top: topInset, left: leadingInset, bottom: bottomInset, right: 4)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onWindowAttached?()
        }
    }

    private func clampedLinePoint(for point: CGPoint) -> CGPoint {
        guard textStorage.length > 0 else { return point }
        let firstCaret = caretRect(for: beginningOfDocument)
        let lastCaret = caretRect(for: endOfDocument)
        guard !firstCaret.isNull, !lastCaret.isNull,
              firstCaret.height > 0, lastCaret.height > 0 else {
            return point
        }
        // Keep taps inside top/bottom pill padding aligned horizontally with the first/last line
        // so tapping between Chinese characters in the lower third never snaps to the end.
        let minY = firstCaret.midY
        let maxY = max(minY, lastCaret.midY)
        return CGPoint(x: point.x, y: min(max(point.y, minY), maxY))
    }

    override func closestPosition(to point: CGPoint) -> UITextPosition? {
        super.closestPosition(to: clampedLinePoint(for: point))
    }

    override func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        super.closestPosition(to: clampedLinePoint(for: point), within: range)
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
        let maxHeight = ceil(lineHeight * CGFloat(maxVisibleLines) + inset.top + inset.bottom)
        let canScrollVertically = lastReportedHeight >= maxHeight - 0.5 && contentSize.height > bounds.height + 0.5
        if !canScrollVertically, contentOffset.y != 0 {
            contentOffset.y = 0
        }
        recalculateHeightIfNeeded()
    }

    func updatePlaceholderVisibility() {
        let shouldHide = textStorage.length > 0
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

    // Reuse TextKit's completed layout, including marked text and trailing newlines.
    private func recalculateHeightIfNeeded() {
        guard bounds.width > 1, contentSize.height > 0 else { return }
        let lineHeight = ceil((font ?? .systemFont(ofSize: PhoneTextStyle.body.size)).lineHeight)
        let maxHeight = ceil(lineHeight * CGFloat(maxVisibleLines) + textContainerInset.top + textContainerInset.bottom)
        let fitting = contentSize.height
        let clamped = min(maxHeight, max(minBoxHeight, ceil(fitting)))
        guard abs(clamped - lastReportedHeight) > 0.5 else { return }
        lastReportedHeight = clamped
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastReportedHeight == clamped else { return }
            self.onHeightChange?(clamped)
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
    var draftScopeID: ObjectIdentifier? = nil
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
        context.coordinator.lastDraftScopeID = draftScopeID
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
        if abs(view.leadingInset - leadingPadding) > 0.5 {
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

        let scopeChanged = draftScopeID != context.coordinator.lastDraftScopeID
        let revisionChanged = externalRevision != context.coordinator.lastExternalRevision
        guard scopeChanged || revisionChanged else { return }
        context.coordinator.lastDraftScopeID = draftScopeID
        context.coordinator.lastExternalRevision = externalRevision

        let external = readExternalText()
        if scopeChanged && !revisionChanged {
            let current = view.text ?? ""
            if current.isEmpty && !external.isEmpty {
                applyExternalText(external, to: view, coordinator: context.coordinator)
            } else if view.markedTextRange == nil && !current.isEmpty && external.isEmpty {
                context.coordinator.lastSyncedText = current
                onCommitText(current)
            }
            return
        }

        // Preserve active Chinese Pinyin composition if the external revision was triggered without
        // actually changing the committed draft text (e.g. attaching a file mid-syllable).
        if view.markedTextRange != nil, !external.isEmpty, external == context.coordinator.lastSyncedText {
            return
        }
        if view.text != external {
            applyExternalText(external, to: view, coordinator: context.coordinator)
        }
    }

    private func applyExternalText(_ external: String, to view: ComposerUITextView, coordinator: Coordinator) {
        if view.markedTextRange != nil {
            view.unmarkText()
        }
        view.text = external
        coordinator.lastSyncedText = external
        view.updatePlaceholderVisibility()
        view.setNeedsLayout()
        let hasText = !external.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasText != coordinator.lastHasText {
            coordinator.lastHasText = hasText
            DispatchQueue.main.async { [onHasTextChange] in
                onHasTextChange(hasText)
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
        var lastDraftScopeID: ObjectIdentifier?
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
            if textView.markedTextRange != nil {
                textView.unmarkText()
            }
            let current = textView.text ?? ""
            if current != lastSyncedText {
                lastSyncedText = current
                onCommitText(current)
            }
            (textView as? ComposerUITextView)?.updatePlaceholderVisibility()
            updateHasText(hasContent(current))
            onFocusChange(false)
        }

        func textViewDidChange(_ textView: UITextView) {
            guard let composer = textView as? ComposerUITextView else { return }
            composer.updatePlaceholderVisibility()
            composer.setNeedsLayout()
            // A nonblank marked range already enables Send. Avoid bridging the entire
            // draft to String for each intermediate syllable in a long message.
            if let marked = composer.markedTextRange,
               let composing = composer.text(in: marked), hasContent(composing) {
                updateHasText(true)
                return
            }
            let current = composer.text ?? ""
            updateHasText(hasContent(current))
            guard composer.markedTextRange == nil else { return }
            if current != lastSyncedText {
                lastSyncedText = current
                onCommitText(current)
            }
        }

        private func hasContent(_ text: String) -> Bool {
            text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
        }

        private func updateHasText(_ hasText: Bool) {
            if hasText != lastHasText {
                lastHasText = hasText
                onHasTextChange(hasText)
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
