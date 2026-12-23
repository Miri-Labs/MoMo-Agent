#if os(iOS)
import UIKit
import MoMoAgentClient
import MoMoContracts

// MARK: - Cell Action Protocol & Shared Helpers

@MainActor
protocol NativeChatActionDelegate: AnyObject {
    func chatOpenURL(_ url: URL)
    func chatCopyText(_ text: String)
    func chatRegenerate(messageID: String)
    func chatRetryMessage(turnID: UUID)
    func chatOpenAttachment(id: UUID)
    func chatPerformAttachmentAction(id: UUID, action: ChatAttachmentAction)
    func chatOpenSystemAction(id: UUID)
    func chatSendQuickReply(_ text: String)
    func chatSetMessageFeedback(messageID: String, reaction: String?)
    func chatSubmitChoiceDecision(_ request: ChatChoiceDecisionRequest)
    func chatLoadOlder()
    func chatDidBeginTextSelection(in textView: SelectableChatTextView)
    func chatRequestLayoutUpdate(for cell: UICollectionViewCell)
    func chatIsProcessExpanded(id: String, defaultOpen: Bool) -> Bool
    func chatToggleProcessExpanded(id: String, currentOpen: Bool)
    func chatIsStepExpanded(id: String, defaultOpen: Bool) -> Bool
    func chatToggleStepExpanded(id: String, currentOpen: Bool)
    func chatLocalChoiceSelection(stateKey: String) -> Set<Int>
    func chatSetLocalChoiceSelection(stateKey: String, indices: Set<Int>)
    func chatLocalChoiceDeclined(stateKey: String) -> (declined: Bool, editingReason: Bool, draft: String, savedReason: String)
    func chatUpdateLocalChoiceDeclined(stateKey: String, declined: Bool?, editingReason: Bool?, draft: String?, savedReason: String?)
}

enum NativeChatReactionMeta {
    struct Option {
        let reaction: ChatMessageReaction
        let title: String
        let symbol: String
    }

    static func options() -> [Option] {
        let b = AppLanguage.resourceBundle
        return [
            .init(reaction: .thumbsUp, title: String(localized: "赞成", bundle: b), symbol: "hand.thumbsup"),
            .init(reaction: .heart, title: String(localized: "喜欢", bundle: b), symbol: "heart"),
            .init(reaction: .thumbsDown, title: String(localized: "不太对", bundle: b), symbol: "hand.thumbsdown"),
            .init(reaction: .spark, title: String(localized: "有启发", bundle: b), symbol: "sparkles"),
            .init(reaction: .smile, title: String(localized: "开心", bundle: b), symbol: "face.smiling"),
        ]
    }

    static func symbol(for raw: String) -> String {
        switch raw {
        case "thumbs_up": "hand.thumbsup.fill"
        case "heart": "heart.fill"
        case "thumbs_down": "hand.thumbsdown.fill"
        case "spark": "sparkles"
        case "smile": "face.smiling.fill"
        default: "hand.thumbsup.fill"
        }
    }
}

@MainActor
private enum DataURLImageCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 64
        return c
    }()

    static func image(for dataURL: String) -> UIImage? {
        let key = dataURL as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let comma = dataURL.firstIndex(of: ",") else { return nil }
        let base64 = String(dataURL[dataURL.index(after: comma)...])
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              let img = UIImage(data: data) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }
}

// MARK: - SelectableChatTextView (Zero-Reflow In-Place Selection + Link Tap)

@MainActor
final class SelectableChatTextView: UITextView {
    var onOpenURL: ((URL) -> Void)?
    private var selectionActive = false

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        backgroundColor = .clear
        isOpaque = false
        isEditable = false
        isSelectable = false
        isScrollEnabled = false
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        textContainerInset = .zero
        self.textContainer.lineFragmentPadding = 0
        adjustsFontForContentSizeCategory = false
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .horizontal)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleLinkTap(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var canBecomeFirstResponder: Bool { selectionActive }

    func activateInPlaceSelection(around pointInSelf: CGPoint?) {
        guard attributedText.length > 0 else { return }
        selectionActive = true
        isSelectable = true
        let targetIndex: Int = {
            if let pt = pointInSelf, let pos = closestPosition(to: pt) {
                return offset(from: beginningOfDocument, to: pos)
            }
            return 0
        }()
        let ns = attributedText.string as NSString
        var range = NSRange(location: 0, length: ns.length)
        if targetIndex >= 0, targetIndex < ns.length {
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byWords) { _, subRange, _, stop in
                if NSLocationInRange(targetIndex, subRange) {
                    range = subRange
                    stop.pointee = true
                }
            }
        }
        becomeFirstResponder()
        selectedRange = range
    }

    func deactivateInPlaceSelection() {
        guard selectionActive || isSelectable else { return }
        selectionActive = false
        selectedRange = NSRange(location: 0, length: 0)
        if isFirstResponder { resignFirstResponder() }
        isSelectable = false
    }

    @objc private func handleLinkTap(_ gesture: UITapGestureRecognizer) {
        guard !selectionActive, gesture.state == .ended, attributedText.length > 0 else { return }
        let pt = gesture.location(in: self)
        guard let pos = closestPosition(to: pt) else { return }
        let idx = offset(from: beginningOfDocument, to: pos)
        guard idx >= 0, idx < attributedText.length else { return }
        if let url = attributedText.attribute(.link, at: idx, effectiveRange: nil) as? URL {
            onOpenURL?(url)
        } else if idx > 0, let url = attributedText.attribute(.link, at: idx - 1, effectiveRange: nil) as? URL {
            onOpenURL?(url)
        }
    }
}

// MARK: - MuseBubbleView (Spine Corners + Native UIContextMenuInteraction)

@MainActor
final class MuseBubbleView: UIView, UIContextMenuInteractionDelegate {
    private let bgLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()

    var isUserBubble = false
    var spinePosition: NativeBubblePosition = .single { didSet { if oldValue != spinePosition { setNeedsLayout() } } }
    var dark = false { didSet { if oldValue != dark { applyColors() } } }

    var contextMessageID = ""
    var contextCopyText = ""
    var contextCanFeedback = false
    var contextCurrentReaction: String?
    var contextCanRegenerate = false
    var codeTextAtPoint: ((CGPoint) -> String?)?
    var primaryTextView: (() -> SelectableChatTextView?)?
    weak var actionDelegate: (any NativeChatActionDelegate)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.insertSublayer(bgLayer, at: 0)
        borderLayer.fillColor = UIColor.clear.cgColor
        borderLayer.lineWidth = 0.5
        layer.addSublayer(borderLayer)
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func applyColors() {
        bgLayer.fillColor = isUserBubble
            ? NativeChatPalette.userBubbleBg(dark: dark).cgColor
            : NativeChatPalette.assistantBubbleBg(dark: dark).cgColor
        borderLayer.strokeColor = isUserBubble
            ? (dark ? UIColor(white: 1, alpha: 0.11).cgColor : UIColor(white: 1, alpha: 0.08).cgColor)
            : NativeChatPalette.assistantBubbleRing(dark: dark).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let path = Self.musePath(in: bounds, isUser: isUserBubble, position: spinePosition)
        bgLayer.frame = bounds
        bgLayer.path = path.cgPath
        borderLayer.frame = bounds
        borderLayer.path = Self.musePath(in: bounds.insetBy(dx: 0.25, dy: 0.25), isUser: isUserBubble, position: spinePosition).cgPath
    }

    static func musePath(in rect: CGRect, isUser: Bool, position: NativeBubblePosition) -> UIBezierPath {
        guard rect.width > 1, rect.height > 1 else { return UIBezierPath(rect: rect) }
        let outer: CGFloat = 21
        let spine: CGFloat = 6
        let singleAnchor: CGFloat = 7
        let (tl, tr, br, bl): (CGFloat, CGFloat, CGFloat, CGFloat) = if isUser {
            switch position {
            case .first: (outer, outer, spine, outer)
            case .middle: (outer, spine, spine, outer)
            case .last: (outer, spine, outer, outer)
            case .single: (outer, outer, singleAnchor, outer)
            }
        } else {
            switch position {
            case .first: (outer, outer, outer, spine)
            case .middle: (spine, outer, outer, spine)
            case .last: (spine, outer, outer, outer)
            case .single: (outer, outer, outer, singleAnchor)
            }
        }
        let maxR = min(rect.width, rect.height) * 0.5
        let rTL = min(tl, maxR), rTR = min(tr, maxR), rBR = min(br, maxR), rBL = min(bl, maxR)
        let p = UIBezierPath()
        p.move(to: CGPoint(x: rect.minX + rTL, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - rTR, y: rect.minY))
        p.addArc(withCenter: CGPoint(x: rect.maxX - rTR, y: rect.minY + rTR), radius: rTR, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - rBR))
        p.addArc(withCenter: CGPoint(x: rect.maxX - rBR, y: rect.maxY - rBR), radius: rBR, startAngle: 0, endAngle: .pi / 2, clockwise: true)
        p.addLine(to: CGPoint(x: rect.minX + rBL, y: rect.maxY))
        p.addArc(withCenter: CGPoint(x: rect.minX + rBL, y: rect.maxY - rBL), radius: rBL, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + rTL))
        p.addArc(withCenter: CGPoint(x: rect.minX + rTL, y: rect.minY + rTL), radius: rTL, startAngle: .pi, endAngle: 1.5 * .pi, clockwise: true)
        p.close()
        return p
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard !contextCopyText.isEmpty else { return nil }
        let copyText = contextCopyText
        let codeText = codeTextAtPoint?(location)
        let messageID = contextMessageID
        let canFeedback = contextCanFeedback
        let currentReaction = contextCurrentReaction
        let canRegenerate = contextCanRegenerate
        let b = AppLanguage.resourceBundle

        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            var elements: [UIMenuElement] = []
            if canFeedback {
                let reactionActions = NativeChatReactionMeta.options().map { opt -> UIAction in
                    let selected = currentReaction == opt.reaction.rawValue
                    return UIAction(title: opt.title, image: UIImage(systemName: opt.symbol), state: selected ? .on : .off) { [weak self] _ in
                        self?.actionDelegate?.chatSetMessageFeedback(messageID: messageID, reaction: selected ? nil : opt.reaction.rawValue)
                    }
                }
                if #available(iOS 17.0, *) {
                    elements.append(UIMenu(title: "", options: [.displayInline, .displayAsPalette], children: reactionActions))
                } else {
                    elements.append(UIMenu(title: "", options: .displayInline, children: reactionActions))
                }
            }
            elements.append(UIAction(title: String(localized: "拷贝", bundle: b), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                self?.actionDelegate?.chatCopyText(copyText)
            })
            if let codeText, !codeText.isEmpty {
                elements.append(UIAction(title: String(localized: "拷贝代码", bundle: b), image: UIImage(systemName: "chevron.left.forwardslash.chevron.right")) { [weak self] _ in
                    self?.actionDelegate?.chatCopyText(codeText)
                })
            }
            elements.append(UIAction(title: String(localized: "选择文本", bundle: b), image: UIImage(systemName: "selection.pin.in.out")) { [weak self] _ in
                guard let self, let tv = self.primaryTextView?() else { return }
                let pt = self.convert(location, to: tv)
                tv.activateInPlaceSelection(around: pt)
                self.actionDelegate?.chatDidBeginTextSelection(in: tv)
            })
            if canRegenerate {
                elements.append(UIAction(title: String(localized: "重新生成回复", bundle: b), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                    self?.actionDelegate?.chatRegenerate(messageID: messageID)
                })
            }
            return UIMenu(title: "", children: elements)
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        let params = UIPreviewParameters()
        params.backgroundColor = .clear
        let path = Self.musePath(in: bounds, isUser: isUserBubble, position: spinePosition)
        params.visiblePath = path
        params.shadowPath = path
        return UITargetedPreview(view: self, parameters: params)
    }
}

// MARK: - Block Subviews (Code, Table, Math, Choice Card, System Action Card)

@MainActor
final class NativeCodeBlockView: UIView {
    let code: String
    private let copyButton = UIButton(type: .system)
    private var onCopy: ((String) -> Void)?

    init(language: String, code: String, dark: Bool, scale: CGFloat, onCopy: @escaping (String) -> Void) {
        self.code = code
        self.onCopy = onCopy
        super.init(frame: .zero)
        backgroundColor = NativeChatPalette.assistantCodeBg(dark: dark)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = NativeChatPalette.line(dark: dark).cgColor
        clipsToBounds = true

        let langLabel = UILabel()
        langLabel.text = language
        langLabel.font = .systemFont(ofSize: 11.5 * scale, weight: .medium)
        langLabel.textColor = NativeChatPalette.muted(dark: dark)

        copyButton.setImage(UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)), for: .normal)
        copyButton.tintColor = NativeChatPalette.muted(dark: dark)
        copyButton.accessibilityLabel = String(localized: "拷贝代码", bundle: AppLanguage.resourceBundle)
        copyButton.addTarget(self, action: #selector(didTapCopy), for: .touchUpInside)

        let head = UIStackView(arrangedSubviews: [langLabel, UIView(), copyButton])
        head.axis = .horizontal
        head.alignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false

        let scroll = UIScrollView()
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.bouncesZoom = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let codeLabel = UILabel()
        codeLabel.numberOfLines = 0
        codeLabel.attributedText = NativeChatMarkdown.highlightCode(code, dark: dark, scale: scale)
        codeLabel.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(codeLabel)

        addSubview(head)
        addSubview(scroll)

        let heightConstraint = scroll.heightAnchor.constraint(equalTo: codeLabel.heightAnchor, constant: 18)
        heightConstraint.priority = .defaultHigh
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            head.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            head.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            copyButton.widthAnchor.constraint(equalToConstant: 28),
            copyButton.heightAnchor.constraint(equalToConstant: 28),

            scroll.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightConstraint,

            codeLabel.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4),
            codeLabel.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 12),
            codeLabel.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),
            codeLabel.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -14),
            codeLabel.widthAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -24)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func didTapCopy() {
        onCopy?(code)
        copyButton.setImage(UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)), for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyButton.setImage(UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)), for: .normal)
        }
    }
}

@MainActor
final class NativeTableView: UIView {
    init(headers: [NSAttributedString], rows: [[NSAttributedString]], dark: Bool) {
        super.init(frame: .zero)
        let scroll = UIScrollView()
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.bouncesZoom = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let grid = UIStackView()
        grid.axis = .vertical
        grid.spacing = 0
        grid.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(grid)

        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        var colWidths = Array(repeating: CGFloat(64), count: colCount)
        func measure(_ attr: NSAttributedString) -> CGFloat {
            let rect = attr.boundingRect(with: CGSize(width: 220, height: CGFloat.greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            return min(220, max(56, ceil(rect.width) + 4))
        }
        for (c, h) in headers.enumerated() where c < colCount { colWidths[c] = max(colWidths[c], measure(h)) }
        for row in rows {
            for (c, cell) in row.enumerated() where c < colCount { colWidths[c] = max(colWidths[c], measure(cell)) }
        }

        func makeRow(_ cells: [NSAttributedString], dividerColor: UIColor?, dividerHeight: CGFloat) -> UIView {
            let wrap = UIView()
            let rowStack = UIStackView()
            rowStack.axis = .horizontal
            rowStack.alignment = .top
            rowStack.spacing = 12
            rowStack.translatesAutoresizingMaskIntoConstraints = false
            for c in 0..<colCount {
                let lbl = UILabel()
                lbl.numberOfLines = 0
                lbl.attributedText = c < cells.count ? cells[c] : NSAttributedString()
                lbl.widthAnchor.constraint(equalToConstant: colWidths[c]).isActive = true
                rowStack.addArrangedSubview(lbl)
            }
            wrap.addSubview(rowStack)
            NSLayoutConstraint.activate([
                rowStack.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 7),
                rowStack.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
                rowStack.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
                rowStack.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -7)
            ])
            if let dividerColor {
                let div = UIView()
                div.backgroundColor = dividerColor
                div.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(div)
                NSLayoutConstraint.activate([
                    div.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
                    div.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
                    div.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                    div.heightAnchor.constraint(equalToConstant: dividerHeight)
                ])
            }
            return wrap
        }

        if !headers.isEmpty {
            grid.addArrangedSubview(makeRow(headers, dividerColor: NativeChatPalette.lineStrong(dark: dark), dividerHeight: 1))
        }
        for (idx, row) in rows.enumerated() {
            let isLast = idx == rows.count - 1
            grid.addArrangedSubview(makeRow(row, dividerColor: isLast ? nil : NativeChatPalette.line(dark: dark), dividerHeight: 0.5))
        }

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            scroll.heightAnchor.constraint(equalTo: grid.heightAnchor),
            grid.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            grid.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor
final class NativeChoiceCardView: UIView, UITextFieldDelegate {
    private let spec: NativeChoiceSpec
    private let cardIndex: Int
    private let messageID: String
    private let stateKey: String
    private let serverState: ChatChoiceState?
    private let supportsFeedback: Bool
    private let dark: Bool
    private let scale: CGFloat
    private weak var delegate: (any NativeChatActionDelegate)?
    private weak var hostCell: UICollectionViewCell?
    private let stack = UIStackView()
    private var reasonField: UITextField?
    private var saveReasonButton: UIButton?

    init(
        spec: NativeChoiceSpec,
        cardIndex: Int,
        messageID: String,
        serverState: ChatChoiceState?,
        supportsFeedback: Bool,
        dark: Bool,
        scale: CGFloat,
        delegate: (any NativeChatActionDelegate)?,
        hostCell: UICollectionViewCell?
    ) {
        self.spec = spec
        self.cardIndex = cardIndex
        self.messageID = messageID
        self.stateKey = spec.stateKey(messageID: messageID, index: cardIndex)
        self.serverState = serverState
        self.supportsFeedback = supportsFeedback
        self.dark = dark
        self.scale = scale
        self.delegate = delegate
        self.hostCell = hostCell
        super.init(frame: .zero)

        backgroundColor = NativeChatPalette.elevated(dark: dark)
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = NativeChatPalette.line(dark: dark).cgColor

        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        reasonField = nil
        saveReasonButton = nil

        let ink = NativeChatPalette.ink(dark: dark)
        let muted = NativeChatPalette.muted(dark: dark)
        let b = AppLanguage.resourceBundle

        if !spec.title.isEmpty {
            let lbl = UILabel()
            lbl.numberOfLines = 0
            lbl.text = spec.title
            lbl.font = .systemFont(ofSize: 15 * scale, weight: .semibold)
            lbl.textColor = ink
            stack.addArrangedSubview(lbl)
        }

        let localDecline = delegate?.chatLocalChoiceDeclined(stateKey: stateKey) ?? (declined: false, editingReason: false, draft: "", savedReason: "")
        let isSubmitted = serverState?.disposition == "proceed" || serverState?.status == "submitted"
        let isDeclined = (!isSubmitted && (serverState?.disposition == "decline" || serverState?.disposition == "defer" || localDecline.declined))

        if isSubmitted {
            let badge = makeBadge(spec.doneSubmitBadge, mutedStyle: false)
            let summaryText = (serverState?.selectedLabels ?? []).joined(separator: " · ")
            let row = UIStackView(arrangedSubviews: [badge])
            row.axis = .horizontal
            row.spacing = 8
            row.alignment = .center
            if !summaryText.isEmpty && !(spec.mode == .binary && summaryText == spec.title) {
                let lbl = UILabel()
                lbl.numberOfLines = 2
                lbl.text = summaryText
                lbl.font = .systemFont(ofSize: 13.5 * scale)
                lbl.textColor = muted
                row.addArrangedSubview(lbl)
            }
            row.addArrangedSubview(UIView())
            stack.addArrangedSubview(row)
            return
        }

        if isDeclined {
            let savedReason = !localDecline.savedReason.isEmpty ? localDecline.savedReason : (serverState?.reason ?? "")
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 8
            row.alignment = .center
            row.addArrangedSubview(makeBadge(spec.doneDismissBadge, mutedStyle: true))

            if localDecline.editingReason {
                let pill = UIView()
                pill.backgroundColor = NativeChatPalette.surface(dark: dark)
                pill.layer.cornerRadius = 17
                pill.layer.borderWidth = 0.5
                pill.layer.borderColor = NativeChatPalette.lineStrong(dark: dark).cgColor

                let tf = UITextField()
                tf.placeholder = String(localized: "补充原因…", bundle: b)
                tf.text = localDecline.draft
                tf.font = .systemFont(ofSize: 14 * scale)
                tf.textColor = ink
                tf.returnKeyType = .done
                tf.delegate = self
                tf.addTarget(self, action: #selector(reasonChanged), for: .editingChanged)
                tf.translatesAutoresizingMaskIntoConstraints = false
                reasonField = tf

                let save = UIButton(type: .system)
                save.setImage(UIImage(systemName: "checkmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20)), for: .normal)
                save.tintColor = ink
                save.isEnabled = !localDecline.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                save.addTarget(self, action: #selector(saveReasonTapped), for: .touchUpInside)
                save.translatesAutoresizingMaskIntoConstraints = false
                saveReasonButton = save

                pill.addSubview(tf)
                pill.addSubview(save)
                NSLayoutConstraint.activate([
                    pill.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
                    tf.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 12),
                    tf.topAnchor.constraint(equalTo: pill.topAnchor, constant: 6),
                    tf.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -6),
                    save.leadingAnchor.constraint(equalTo: tf.trailingAnchor, constant: 6),
                    save.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
                    save.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                    save.widthAnchor.constraint(equalToConstant: 26),
                    save.heightAnchor.constraint(equalToConstant: 26)
                ])
                row.addArrangedSubview(pill)
            } else if !savedReason.isEmpty {
                let lbl = UILabel()
                lbl.numberOfLines = 2
                lbl.text = savedReason
                lbl.font = .systemFont(ofSize: 13.5 * scale)
                lbl.textColor = muted
                row.addArrangedSubview(lbl)
                if supportsFeedback {
                    let editBtn = UIButton(type: .system)
                    editBtn.setImage(UIImage(systemName: "pencil", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13)), for: .normal)
                    editBtn.tintColor = muted
                    editBtn.addTarget(self, action: #selector(openReasonEditor), for: .touchUpInside)
                    row.addArrangedSubview(editBtn)
                }
            } else if supportsFeedback {
                let btn = UIButton(type: .system)
                btn.setImage(UIImage(systemName: "pencil", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12)), for: .normal)
                btn.setTitle(" \(String(localized: "原因", bundle: b))", for: .normal)
                btn.titleLabel?.font = .systemFont(ofSize: 13 * scale)
                btn.tintColor = muted
                btn.addTarget(self, action: #selector(openReasonEditor), for: .touchUpInside)
                row.addArrangedSubview(btn)
                row.addArrangedSubview(UIView())
            } else {
                row.addArrangedSubview(UIView())
            }
            stack.addArrangedSubview(row)
            return
        }

        if spec.mode == .binary {
            if !spec.detail.isEmpty {
                let lbl = UILabel()
                lbl.numberOfLines = 0
                lbl.text = spec.detail
                lbl.font = .systemFont(ofSize: 14 * scale)
                lbl.textColor = muted
                stack.addArrangedSubview(lbl)
            }
            stack.addArrangedSubview(makeActionBar(submitEnabled: true, submitTitle: spec.submitLabel, outlinedDismiss: true))
            return
        }

        let selected = delegate?.chatLocalChoiceSelection(stateKey: stateKey) ?? []
        for (idx, opt) in spec.options.enumerated() {
            let picked = selected.contains(idx)
            let rowBtn = UIButton(type: .custom)
            rowBtn.tag = idx
            rowBtn.backgroundColor = picked ? NativeChatPalette.surface(dark: dark) : .clear
            rowBtn.layer.cornerRadius = 10
            rowBtn.layer.borderWidth = picked ? 1 : 0
            rowBtn.layer.borderColor = NativeChatPalette.lineStrong(dark: dark).cgColor
            rowBtn.addTarget(self, action: #selector(optionTapped(_:)), for: .touchUpInside)

            let iconName = spec.multi ? (picked ? "checkmark.square.fill" : "square") : (picked ? "largecircle.fill.circle" : "circle")
            let icon = UIImageView(image: UIImage(systemName: iconName))
            icon.tintColor = picked ? ink : muted
            icon.contentMode = .scaleAspectFit
            icon.translatesAutoresizingMaskIntoConstraints = false

            let textStack = UIStackView()
            textStack.axis = .vertical
            textStack.spacing = 2
            textStack.isUserInteractionEnabled = false
            textStack.translatesAutoresizingMaskIntoConstraints = false
            let titleLbl = UILabel()
            titleLbl.numberOfLines = 0
            titleLbl.text = opt.label
            titleLbl.font = .systemFont(ofSize: 14.5 * scale)
            titleLbl.textColor = ink
            textStack.addArrangedSubview(titleLbl)
            if !opt.detail.isEmpty {
                let detLbl = UILabel()
                detLbl.numberOfLines = 0
                detLbl.text = opt.detail
                detLbl.font = .systemFont(ofSize: 12.5 * scale)
                detLbl.textColor = muted
                textStack.addArrangedSubview(detLbl)
            }

            rowBtn.addSubview(icon)
            rowBtn.addSubview(textStack)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: rowBtn.leadingAnchor, constant: 10),
                icon.topAnchor.constraint(equalTo: rowBtn.topAnchor, constant: 10),
                icon.widthAnchor.constraint(equalToConstant: 18),
                icon.heightAnchor.constraint(equalToConstant: 18),
                textStack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
                textStack.trailingAnchor.constraint(equalTo: rowBtn.trailingAnchor, constant: -10),
                textStack.topAnchor.constraint(equalTo: rowBtn.topAnchor, constant: 8),
                textStack.bottomAnchor.constraint(equalTo: rowBtn.bottomAnchor, constant: -8)
            ])
            stack.addArrangedSubview(rowBtn)
        }

        let submitTitle = (spec.multi && !selected.isEmpty) ? "\(spec.submitLabel) (\(selected.count))" : spec.submitLabel
        stack.addArrangedSubview(makeActionBar(submitEnabled: !selected.isEmpty, submitTitle: submitTitle, outlinedDismiss: false))
    }

    private func makeBadge(_ text: String, mutedStyle: Bool) -> UILabel {
        let lbl = UILabel()
        lbl.text = "  \(text)  "
        lbl.font = .systemFont(ofSize: 11.5 * scale, weight: .medium)
        lbl.textColor = mutedStyle ? NativeChatPalette.muted(dark: dark) : NativeChatPalette.ink(dark: dark)
        lbl.backgroundColor = NativeChatPalette.surface(dark: dark)
        lbl.layer.cornerRadius = 9
        lbl.clipsToBounds = true
        lbl.setContentHuggingPriority(.required, for: .horizontal)
        lbl.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return lbl
    }

    private func makeActionBar(submitEnabled: Bool, submitTitle: String, outlinedDismiss: Bool) -> UIStackView {
        let ink = NativeChatPalette.ink(dark: dark)
        let paper = NativeChatPalette.canvas(dark: dark)

        let submit = UIButton(type: .system)
        var sCfg = UIButton.Configuration.filled()
        sCfg.title = submitTitle
        sCfg.baseBackgroundColor = ink
        sCfg.baseForegroundColor = paper
        sCfg.cornerStyle = .capsule
        sCfg.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 14)
        submit.configuration = sCfg
        submit.isEnabled = submitEnabled
        submit.alpha = submitEnabled ? 1 : 0.35
        submit.addTarget(self, action: #selector(submitTapped), for: .touchUpInside)

        let dismiss = UIButton(type: .system)
        var dCfg = outlinedDismiss ? UIButton.Configuration.bordered() : UIButton.Configuration.plain()
        dCfg.title = spec.dismissLabel
        dCfg.baseForegroundColor = NativeChatPalette.muted(dark: dark)
        dCfg.cornerStyle = .capsule
        dCfg.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12)
        dismiss.configuration = dCfg
        dismiss.addTarget(self, action: #selector(dismissTapped), for: .touchUpInside)

        let bar = UIStackView(arrangedSubviews: [submit, dismiss, UIView()])
        bar.axis = .horizontal
        bar.spacing = 8
        bar.alignment = .center
        return bar
    }

    @objc private func optionTapped(_ sender: UIButton) {
        var current = delegate?.chatLocalChoiceSelection(stateKey: stateKey) ?? []
        if spec.multi {
            if current.contains(sender.tag) { current.remove(sender.tag) } else { current.insert(sender.tag) }
        } else {
            current = [sender.tag]
        }
        delegate?.chatSetLocalChoiceSelection(stateKey: stateKey, indices: current)
        rebuild()
        if let cell = hostCell { delegate?.chatRequestLayoutUpdate(for: cell) }
    }

    @objc private func submitTapped() {
        let selected = delegate?.chatLocalChoiceSelection(stateKey: stateKey) ?? []
        let decision = spec.buildDecision(messageID: messageID, cardIndex: cardIndex, disposition: "proceed", selectedIndices: selected)
        guard !decision.replyText.isEmpty else { return }
        if supportsFeedback {
            delegate?.chatSubmitChoiceDecision(decision)
        } else {
            delegate?.chatSendQuickReply(decision.replyText)
        }
    }

    @objc private func dismissTapped() {
        delegate?.chatUpdateLocalChoiceDeclined(stateKey: stateKey, declined: true, editingReason: false, draft: nil, savedReason: nil)
        if supportsFeedback {
            let decision = spec.buildDecision(messageID: messageID, cardIndex: cardIndex, disposition: "decline", sendReply: false)
            delegate?.chatSubmitChoiceDecision(decision)
        }
        rebuild()
        if let cell = hostCell { delegate?.chatRequestLayoutUpdate(for: cell) }
    }

    @objc private func openReasonEditor() {
        let cur = delegate?.chatLocalChoiceDeclined(stateKey: stateKey)
        let seed = (cur?.savedReason.isEmpty == false ? cur?.savedReason : serverState?.reason) ?? ""
        delegate?.chatUpdateLocalChoiceDeclined(stateKey: stateKey, declined: true, editingReason: true, draft: seed, savedReason: nil)
        rebuild()
        if let cell = hostCell { delegate?.chatRequestLayoutUpdate(for: cell) }
        reasonField?.becomeFirstResponder()
    }

    @objc private func reasonChanged() {
        let text = reasonField?.text ?? ""
        delegate?.chatUpdateLocalChoiceDeclined(stateKey: stateKey, declined: nil, editingReason: nil, draft: text, savedReason: nil)
        saveReasonButton?.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc private func saveReasonTapped() {
        let text = (reasonField?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        reasonField?.resignFirstResponder()
        delegate?.chatUpdateLocalChoiceDeclined(stateKey: stateKey, declined: true, editingReason: false, draft: text, savedReason: text)
        if supportsFeedback {
            let decision = spec.buildDecision(messageID: messageID, cardIndex: cardIndex, disposition: "decline", reason: text, sendReply: false, updateReason: true)
            delegate?.chatSubmitChoiceDecision(decision)
        }
        rebuild()
        if let cell = hostCell { delegate?.chatRequestLayoutUpdate(for: cell) }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        saveReasonTapped()
        return true
    }
}

// MARK: - Collection View Cells

@MainActor
final class NativeTimestampCell: UICollectionViewCell {
    static let reuseID = "NativeTimestampCell"
    private let label = UILabel()
    private var topConstraint: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(label)
        topConstraint = label.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10)
        NSLayoutConstraint.activate([
            topConstraint,
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            label.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: NativeChatItem.TimestampRow, dark: Bool, scale: CGFloat) {
        label.text = row.text
        label.font = .monospacedDigitSystemFont(ofSize: 12 * scale, weight: .regular)
        label.textColor = NativeChatPalette.muted(dark: dark)
        topConstraint.constant = row.isFirst ? 2 : 12
    }
}

@MainActor
final class NativeSystemNoticeCell: UICollectionViewCell {
    static let reuseID = "NativeSystemNoticeCell"
    private let bar = UIView()
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        bar.translatesAutoresizingMaskIntoConstraints = false
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bar)
        contentView.addSubview(label)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            bar.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            bar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            bar.widthAnchor.constraint(equalToConstant: 2),

            label.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            label.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: NativeChatItem.SystemNoticeRow, dark: Bool, scale: CGFloat) {
        bar.backgroundColor = NativeChatPalette.lineStrong(dark: dark)
        label.text = row.text
        label.font = .systemFont(ofSize: 13 * scale)
        label.textColor = NativeChatPalette.muted(dark: dark)
    }
}

@MainActor
final class NativeHistoryLoaderCell: UICollectionViewCell {
    static let reuseID = "NativeHistoryLoaderCell"
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let retryButton = UIButton(type: .system)
    private var onRetry: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.addTarget(self, action: #selector(tappedRetry), for: .touchUpInside)
        contentView.addSubview(spinner)
        contentView.addSubview(retryButton)
        NSLayoutConstraint.activate([
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            spinner.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            retryButton.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            retryButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: NativeChatItem.HistoryLoaderRow, dark: Bool, onRetry: @escaping () -> Void) {
        self.onRetry = onRetry
        let b = AppLanguage.resourceBundle
        if row.loading {
            spinner.isHidden = false
            spinner.startAnimating()
            retryButton.isHidden = true
        } else if row.error != nil {
            spinner.stopAnimating()
            spinner.isHidden = true
            retryButton.isHidden = false
            retryButton.setTitle(String(localized: "加载更早消息失败 · 点击重试", bundle: b), for: .normal)
            retryButton.tintColor = NativeChatPalette.ink(dark: dark)
        } else {
            spinner.stopAnimating()
            spinner.isHidden = true
            retryButton.isHidden = false
            retryButton.setTitle(String(localized: "加载更早消息", bundle: b), for: .normal)
            retryButton.tintColor = NativeChatPalette.muted(dark: dark)
        }
    }

    @objc private func tappedRetry() { onRetry?() }
}

@MainActor
final class NativeUserTurnCell: UICollectionViewCell {
    static let reuseID = "NativeUserTurnCell"
    private let outerStack = UIStackView()
    private let attachmentsStack = UIStackView()
    private let bubble = MuseBubbleView()
    private let textView = SelectableChatTextView()
    private let receiptLabel = UILabel()
    private let failureRow = UIStackView()
    private let failureLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private var bottomConstraint: NSLayoutConstraint!
    private var retryTurnUUID: UUID?
    private weak var delegate: (any NativeChatActionDelegate)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        outerStack.axis = .vertical
        outerStack.alignment = .trailing
        outerStack.spacing = 6
        outerStack.translatesAutoresizingMaskIntoConstraints = false

        attachmentsStack.axis = .horizontal
        attachmentsStack.spacing = 8
        attachmentsStack.alignment = .center

        bubble.isUserBubble = true
        bubble.translatesAutoresizingMaskIntoConstraints = false
        textView.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 10.5),
            textView.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -10.5),
            textView.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 16),
            textView.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -16)
        ])
        bubble.primaryTextView = { [weak self] in self?.textView }

        receiptLabel.textAlignment = .right
        failureLabel.numberOfLines = 0
        failureLabel.textAlignment = .right
        retryButton.addTarget(self, action: #selector(didTapRetry), for: .touchUpInside)
        failureRow.axis = .horizontal
        failureRow.spacing = 8
        failureRow.alignment = .center
        failureRow.addArrangedSubview(failureLabel)
        failureRow.addArrangedSubview(retryButton)

        outerStack.addArrangedSubview(attachmentsStack)
        outerStack.addArrangedSubview(bubble)
        outerStack.addArrangedSubview(receiptLabel)
        outerStack.addArrangedSubview(failureRow)

        contentView.addSubview(outerStack)
        bottomConstraint = outerStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16)
        let maxW = bubble.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.84)
        let maxAbs = bubble.widthAnchor.constraint(lessThanOrEqualToConstant: 620)
        NSLayoutConstraint.activate([
            outerStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            outerStack.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: 20),
            outerStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            bottomConstraint,
            maxW, maxAbs
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        textView.deactivateInPlaceSelection()
    }

    func configure(_ row: NativeChatItem.UserTurnRow, dark: Bool, scale: CGFloat, delegate: (any NativeChatActionDelegate)?) {
        self.delegate = delegate
        retryTurnUUID = UUID(uuidString: row.turnID)
        bottomConstraint.constant = row.continuesToNext ? -4 : -16

        // Attachments
        attachmentsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        attachmentsStack.isHidden = row.attachments.isEmpty
        for item in row.attachments {
            attachmentsStack.addArrangedSubview(makeUserAttachmentTile(item, dark: dark))
        }

        // Bubble text
        let hasText = !row.text.isEmpty
        bubble.isHidden = !hasText
        if hasText {
            bubble.dark = dark
            bubble.spinePosition = row.spinePosition
            bubble.applyColors()
            bubble.contextMessageID = row.messageID
            bubble.contextCopyText = row.text
            bubble.contextCanFeedback = false
            bubble.contextCanRegenerate = false
            bubble.actionDelegate = delegate
            textView.attributedText = NativeChatMarkdown.userAttributedText(row.text, dark: dark, scale: scale)
            textView.onOpenURL = { [weak delegate] url in delegate?.chatOpenURL(url) }
        }

        // Delivery receipt
        let b = AppLanguage.resourceBundle
        receiptLabel.isHidden = !row.showReceipt
        if row.showReceipt {
            receiptLabel.text = row.delivery == "read"
                ? String(localized: "已读", bundle: b)
                : String(localized: "已送达", bundle: b)
            receiptLabel.font = .systemFont(ofSize: 11.5 * scale)
            receiptLabel.textColor = NativeChatPalette.muted(dark: dark)
        }

        // Delivery failure
        let failed = row.delivery == "failed"
        failureRow.isHidden = !failed
        if failed {
            let errColor = NativeChatPalette.failure(dark: dark)
            failureLabel.text = row.deliveryError ?? String(localized: "发送失败", bundle: b)
            failureLabel.font = .systemFont(ofSize: 13 * scale)
            failureLabel.textColor = errColor
            let actionTitle = row.deliveryAction ?? String(localized: "重试", bundle: b)
            retryButton.setTitle(actionTitle, for: .normal)
            retryButton.titleLabel?.font = .systemFont(ofSize: 13 * scale, weight: .medium)
            retryButton.tintColor = errColor
            retryButton.accessibilityLabel = row.deliveryAction ?? String(localized: "发送失败，点击重试", bundle: b)
        }
    }

    private func makeUserAttachmentTile(_ item: NativeChatItem.AttachmentItem, dark: Bool) -> UIView {
        let btn = UIButton(type: .custom)
        btn.backgroundColor = NativeChatPalette.elevated(dark: dark)
        btn.layer.cornerRadius = 14
        btn.layer.cornerCurve = .continuous
        btn.layer.borderWidth = 0.5
        btn.layer.borderColor = NativeChatPalette.line(dark: dark).cgColor
        btn.clipsToBounds = true
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 112),
            btn.heightAnchor.constraint(equalToConstant: 112)
        ])
        if let id = item.attachmentID {
            btn.addAction(UIAction { [weak self] _ in self?.delegate?.chatOpenAttachment(id: id) }, for: .touchUpInside)
        }
        if item.kind == "image", let dataURL = item.previewDataURL, let img = DataURLImageCache.image(for: dataURL) {
            let iv = UIImageView(image: img)
            iv.contentMode = .scaleAspectFill
            iv.isUserInteractionEnabled = false
            iv.translatesAutoresizingMaskIntoConstraints = false
            btn.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.topAnchor.constraint(equalTo: btn.topAnchor),
                iv.bottomAnchor.constraint(equalTo: btn.bottomAnchor),
                iv.leadingAnchor.constraint(equalTo: btn.leadingAnchor),
                iv.trailingAnchor.constraint(equalTo: btn.trailingAnchor)
            ])
        } else {
            let name = UILabel()
            name.text = item.name
            name.numberOfLines = 3
            name.font = .systemFont(ofSize: 12.5, weight: .regular)
            name.textColor = NativeChatPalette.ink(dark: dark)
            name.isUserInteractionEnabled = false
            let meta = UILabel()
            meta.text = [item.format, item.size].filter { !$0.isEmpty }.joined(separator: " · ")
            meta.font = .systemFont(ofSize: 10.5, weight: .medium)
            meta.textColor = NativeChatPalette.muted(dark: dark)
            meta.isUserInteractionEnabled = false
            let st = UIStackView(arrangedSubviews: [name, UIView(), meta])
            st.axis = .vertical
            st.spacing = 4
            st.isUserInteractionEnabled = false
            st.translatesAutoresizingMaskIntoConstraints = false
            btn.addSubview(st)
            NSLayoutConstraint.activate([
                st.topAnchor.constraint(equalTo: btn.topAnchor, constant: 10),
                st.bottomAnchor.constraint(equalTo: btn.bottomAnchor, constant: -10),
                st.leadingAnchor.constraint(equalTo: btn.leadingAnchor, constant: 10),
                st.trailingAnchor.constraint(equalTo: btn.trailingAnchor, constant: -10)
            ])
        }
        return btn
    }

    @objc private func didTapRetry() {
        if let id = retryTurnUUID { delegate?.chatRetryMessage(turnID: id) }
    }
}

@MainActor
final class NativeAssistantBubbleCell: UICollectionViewCell {
    static let reuseID = "NativeAssistantBubbleCell"
    private let bubble = MuseBubbleView()
    private let contentStack = UIStackView()
    private let tapbackButton = UIButton(type: .system)
    private var bottomConstraint: NSLayoutConstraint!
    private var primaryText: SelectableChatTextView?
    private var codeBlocks: [NativeCodeBlockView] = []
    private var currentRow: NativeChatItem.AssistantBubbleRow?
    private weak var delegate: (any NativeChatActionDelegate)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        bubble.isUserBubble = false
        bubble.translatesAutoresizingMaskIntoConstraints = false

        contentStack.axis = .vertical
        contentStack.spacing = 8
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(contentStack)

        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 11),
            contentStack.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -11),
            contentStack.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 16),
            contentStack.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -16)
        ])

        bubble.primaryTextView = { [weak self] in self?.primaryText }
        bubble.codeTextAtPoint = { [weak self] pt in
            guard let self else { return nil }
            for cb in self.codeBlocks {
                let rect = cb.convert(cb.bounds, to: self.bubble)
                if rect.contains(pt) { return cb.code }
            }
            return nil
        }

        tapbackButton.layer.cornerRadius = 13
        tapbackButton.layer.borderWidth = 0.5
        tapbackButton.translatesAutoresizingMaskIntoConstraints = false
        tapbackButton.isHidden = true
        tapbackButton.addTarget(self, action: #selector(didTapReactionChip), for: .touchUpInside)

        contentView.addSubview(bubble)
        contentView.addSubview(tapbackButton)

        bottomConstraint = bubble.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16)
        let maxW = bubble.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.86)
        let maxAbs = bubble.widthAnchor.constraint(lessThanOrEqualToConstant: 620)
        NSLayoutConstraint.activate([
            bubble.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            bubble.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            bubble.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -20),
            bottomConstraint,
            maxW, maxAbs,

            tapbackButton.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: 6),
            tapbackButton.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: 8),
            tapbackButton.widthAnchor.constraint(equalToConstant: 26),
            tapbackButton.heightAnchor.constraint(equalToConstant: 26)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        primaryText?.deactivateInPlaceSelection()
    }

    func configure(_ row: NativeChatItem.AssistantBubbleRow, dark: Bool, scale: CGFloat, delegate: (any NativeChatActionDelegate)?) {
        let prevReaction = currentRow?.reaction
        self.currentRow = row
        self.delegate = delegate

        bubble.dark = dark
        bubble.spinePosition = row.spinePosition
        bubble.applyColors()
        bubble.contextMessageID = row.messageID
        bubble.contextCopyText = row.markdown
        bubble.contextCanFeedback = row.canFeedback
        bubble.contextCurrentReaction = row.reaction
        bubble.contextCanRegenerate = row.canRegenerate
        bubble.actionDelegate = delegate

        let hasChip = row.reaction != nil
        bottomConstraint.constant = hasChip ? -20 : (row.continuesToNext ? -4 : -16)

        // Rebuild block stack cleanly (fast path: single richText updates in place without removing view!)
        let blocks = NativeChatMarkdown.blocks(for: row.markdown, streaming: row.streaming, dark: dark, scale: scale)
        if blocks.count == 1, case .richText(let attr) = blocks[0],
           contentStack.arrangedSubviews.count == 1, let tv = contentStack.arrangedSubviews[0] as? SelectableChatTextView {
            tv.attributedText = attr
            tv.onOpenURL = { [weak delegate] url in delegate?.chatOpenURL(url) }
            primaryText = tv
            codeBlocks = []
        } else {
            contentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            primaryText = nil
            codeBlocks = []
            for block in blocks {
                switch block {
                case .richText(let attr):
                    let tv = SelectableChatTextView()
                    tv.attributedText = attr
                    tv.onOpenURL = { [weak delegate] url in delegate?.chatOpenURL(url) }
                    if primaryText == nil { primaryText = tv }
                    contentStack.addArrangedSubview(tv)
                case .codeBlock(let lang, let code):
                    let cb = NativeCodeBlockView(language: lang, code: code, dark: dark, scale: scale) { [weak delegate] c in
                        delegate?.chatCopyText(c)
                    }
                    codeBlocks.append(cb)
                    contentStack.addArrangedSubview(cb)
                case .table(let headers, let rows):
                    contentStack.addArrangedSubview(NativeTableView(headers: headers, rows: rows, dark: dark))
                case .mathBlock(let text):
                    let scroll = UIScrollView()
                    scroll.showsVerticalScrollIndicator = false
                    scroll.bouncesZoom = false
                    let lbl = UILabel()
                    lbl.text = text
                    lbl.font = .monospacedSystemFont(ofSize: 15 * scale, weight: .regular)
                    lbl.textColor = NativeChatPalette.ink(dark: dark)
                    lbl.translatesAutoresizingMaskIntoConstraints = false
                    scroll.addSubview(lbl)
                    NSLayoutConstraint.activate([
                        lbl.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 6),
                        lbl.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -6),
                        lbl.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 4),
                        lbl.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -4),
                        scroll.heightAnchor.constraint(equalTo: lbl.heightAnchor, constant: 12)
                    ])
                    contentStack.addArrangedSubview(scroll)
                case .choiceCard(let spec, let idx):
                    let key = spec.stateKey(messageID: row.messageID, index: idx)
                    let server = row.choiceStates[key] ?? row.choiceStates.values.first(where: { $0.cardKey == spec.cardKey(index: idx) })
                    let card = NativeChoiceCardView(
                        spec: spec, cardIndex: idx, messageID: row.messageID,
                        serverState: server, supportsFeedback: row.chatFeedbackSupported,
                        dark: dark, scale: scale, delegate: delegate, hostCell: self
                    )
                    contentStack.addArrangedSubview(card)
                }
            }
        }

        // Tapback reaction chip
        if let reaction = row.reaction {
            tapbackButton.isHidden = false
            tapbackButton.backgroundColor = dark ? UIColor(red: 43 / 255, green: 43 / 255, blue: 48 / 255, alpha: 1) : .white
            tapbackButton.layer.borderColor = NativeChatPalette.lineStrong(dark: dark).cgColor
            tapbackButton.tintColor = NativeChatPalette.reactionTint(reaction, dark: dark)
            tapbackButton.setImage(UIImage(systemName: NativeChatReactionMeta.symbol(for: reaction), withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)), for: .normal)
            if prevReaction != reaction {
                tapbackButton.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
                UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.65, initialSpringVelocity: 0.4) {
                    self.tapbackButton.transform = .identity
                }
            }
        } else {
            tapbackButton.isHidden = true
        }
    }

    @objc private func didTapReactionChip() {
        guard let row = currentRow, row.canFeedback else { return }
        delegate?.chatSetMessageFeedback(messageID: row.messageID, reaction: nil)
    }
}

@MainActor
final class NativeProcessCell: UICollectionViewCell {
    static let reuseID = "NativeProcessCell"
    private let stack = UIStackView()
    private var row: NativeChatItem.ProcessPartRow?
    private var dark = false
    private var scale: CGFloat = 1
    private weak var delegate: (any NativeChatActionDelegate)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.axis = .vertical
        stack.spacing = 6
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: NativeChatItem.ProcessPartRow, dark: Bool, scale: CGFloat, delegate: (any NativeChatActionDelegate)?) {
        self.row = row
        self.dark = dark
        self.scale = scale
        self.delegate = delegate
        rebuild()
    }

    private func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let row else { return }
        let muted = NativeChatPalette.muted(dark: dark)
        let ink = NativeChatPalette.ink(dark: dark)
        let defaultOpen = !row.completed
        let isOpen = delegate?.chatIsProcessExpanded(id: row.id, defaultOpen: defaultOpen) ?? defaultOpen

        if !row.steps.isEmpty {
            let toggleBtn = UIButton(type: .system)
            var cfg = UIButton.Configuration.plain()
            cfg.title = row.summary
            cfg.image = UIImage(systemName: isOpen ? "chevron.down" : "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold))
            cfg.imagePlacement = .trailing
            cfg.imagePadding = 6
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
            cfg.baseForegroundColor = muted
            toggleBtn.configuration = cfg
            toggleBtn.addAction(UIAction { [weak self] _ in
                guard let self, let r = self.row else { return }
                self.delegate?.chatToggleProcessExpanded(id: r.id, currentOpen: isOpen)
                self.rebuild()
                self.delegate?.chatRequestLayoutUpdate(for: self)
            }, for: .touchUpInside)
            stack.addArrangedSubview(toggleBtn)

            if isOpen {
                for step in row.steps {
                    stack.addArrangedSubview(makeStepView(step, ink: ink, muted: muted))
                }
            }
        }

        for card in row.actionCards {
            stack.addArrangedSubview(makeActionCard(card))
        }
    }

    private func makeStepView(_ step: NativeChatItem.ProcessStep, ink: UIColor, muted: UIColor) -> UIView {
        let container = UIStackView()
        container.axis = .vertical
        container.spacing = 4
        container.layoutMargins = UIEdgeInsets(top: 4, left: 10, bottom: 4, right: 8)
        container.isLayoutMarginsRelativeArrangement = true

        let stepDefaultOpen = step.isReasoning && step.isActive
        let stepOpen = delegate?.chatIsStepExpanded(id: step.id, defaultOpen: stepDefaultOpen) ?? stepDefaultOpen
        let header = UIButton(type: .system)
        var cfg = UIButton.Configuration.plain()
        cfg.title = step.toolPreview.isEmpty ? step.toolLabel : "\(step.toolLabel) · \(step.toolPreview)"
        cfg.image = UIImage(systemName: step.isReasoning ? "sparkles" : (step.toolState == "failed" ? "exclamationmark.triangle" : "wrench.and.screwdriver"), withConfiguration: UIImage.SymbolConfiguration(pointSize: 12))
        cfg.imagePadding = 6
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 4)
        cfg.baseForegroundColor = step.toolState == "failed" ? NativeChatPalette.failure(dark: dark) : muted
        header.configuration = cfg
        header.contentHorizontalAlignment = .leading
        header.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.delegate?.chatToggleStepExpanded(id: step.id, currentOpen: stepOpen)
            self.rebuild()
            self.delegate?.chatRequestLayoutUpdate(for: self)
        }, for: .touchUpInside)
        container.addArrangedSubview(header)

        if stepOpen {
            let detail = UILabel()
            detail.numberOfLines = 0
            detail.font = step.isReasoning ? .systemFont(ofSize: 13 * scale) : .monospacedSystemFont(ofSize: 12 * scale, weight: .regular)
            detail.textColor = step.isReasoning ? muted : ink
            detail.text = step.isReasoning ? step.text : [step.toolOutcome, step.toolInputPretty].filter { !$0.isEmpty }.joined(separator: "\n")
            container.addArrangedSubview(detail)
        }
        return container
    }

    private func makeActionCard(_ card: NativeChatItem.ActionCardModel) -> UIView {
        let (paper, fg): (UIColor, UIColor) = switch card.kind {
        case "alarm":
            dark ? (UIColor(red: 48/255, green: 36/255, blue: 28/255, alpha: 1), UIColor(red: 240/255, green: 213/255, blue: 186/255, alpha: 1))
                 : (UIColor(red: 247/255, green: 236/255, blue: 225/255, alpha: 1), UIColor(red: 84/255, green: 52/255, blue: 34/255, alpha: 1))
        case "reminder":
            dark ? (UIColor(red: 34/255, green: 34/255, blue: 36/255, alpha: 1), UIColor(white: 237/255, alpha: 1))
                 : (UIColor(red: 242/255, green: 241/255, blue: 239/255, alpha: 1), UIColor(white: 36/255, alpha: 1))
        default:
            dark ? (UIColor(red: 36/255, green: 33/255, blue: 48/255, alpha: 1), UIColor(red: 230/255, green: 223/255, blue: 245/255, alpha: 1))
                 : (UIColor(red: 241/255, green: 239/255, blue: 249/255, alpha: 1), UIColor(red: 50/255, green: 47/255, blue: 69/255, alpha: 1))
        }
        let symbol = card.kind == "alarm" ? "alarm" : (card.kind == "reminder" ? "checklist" : (card.kind == "note" ? "note.text" : "calendar"))

        let btn = UIButton(type: .custom)
        btn.backgroundColor = paper
        btn.layer.cornerRadius = 20
        btn.layer.cornerCurve = .continuous
        btn.layer.borderWidth = 0.5
        btn.layer.borderColor = (dark ? UIColor(white: 1, alpha: 0.08) : UIColor(white: 0, alpha: 0.06)).cgColor
        btn.addAction(UIAction { [weak self] _ in self?.delegate?.chatOpenSystemAction(id: card.actionID) }, for: .touchUpInside)

        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = fg
        let statusLbl = UILabel()
        statusLbl.text = card.statusText
        statusLbl.font = .systemFont(ofSize: 12 * scale, weight: card.state == "succeeded" ? .regular : .semibold)
        statusLbl.textColor = fg
        let arrow = UIImageView(image: UIImage(systemName: "chevron.right"))
        arrow.tintColor = fg.withAlphaComponent(0.65)
        let head = UIStackView(arrangedSubviews: [icon, statusLbl, UIView(), arrow])
        head.axis = .horizontal
        head.spacing = 8
        head.alignment = .center
        head.isUserInteractionEnabled = false

        let body = UIStackView(arrangedSubviews: [head])
        body.axis = .vertical
        body.spacing = 6
        body.isUserInteractionEnabled = false
        body.translatesAutoresizingMaskIntoConstraints = false

        if let time = card.timeText {
            let tLbl = UILabel()
            tLbl.text = time
            tLbl.font = .monospacedDigitSystemFont(ofSize: 38 * scale, weight: .medium)
            tLbl.textColor = fg
            body.addArrangedSubview(tLbl)
        }
        let titleLbl = UILabel()
        titleLbl.text = card.title
        titleLbl.numberOfLines = 0
        titleLbl.font = .systemFont(ofSize: 18 * scale, weight: .semibold)
        titleLbl.textColor = fg
        body.addArrangedSubview(titleLbl)
        if let det = card.detailText {
            let dLbl = UILabel()
            dLbl.text = det
            dLbl.numberOfLines = 0
            dLbl.font = .systemFont(ofSize: 13 * scale)
            dLbl.textColor = fg.withAlphaComponent(0.82)
            body.addArrangedSubview(dLbl)
        }

        btn.addSubview(body)
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(lessThanOrEqualToConstant: 348),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
            body.topAnchor.constraint(equalTo: btn.topAnchor, constant: 16),
            body.bottomAnchor.constraint(equalTo: btn.bottomAnchor, constant: -16),
            body.leadingAnchor.constraint(equalTo: btn.leadingAnchor, constant: 18),
            body.trailingAnchor.constraint(equalTo: btn.trailingAnchor, constant: -18)
        ])
        return btn
    }
}

@MainActor
private final class MuseSpineCardContainerView: UIView {
    private let maskLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    var spinePosition: NativeBubblePosition = .single { didSet { if oldValue != spinePosition { setNeedsLayout() } } }
    var borderColor: UIColor = .clear { didSet { borderLayer.strokeColor = borderColor.cgColor } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.mask = maskLayer
        borderLayer.fillColor = UIColor.clear.cgColor
        borderLayer.lineWidth = 0.5
        layer.addSublayer(borderLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let path = MuseBubbleView.musePath(in: bounds, isUser: false, position: spinePosition)
        maskLayer.frame = bounds
        maskLayer.path = path.cgPath
        borderLayer.frame = bounds
        borderLayer.path = MuseBubbleView.musePath(in: bounds.insetBy(dx: 0.25, dy: 0.25), isUser: false, position: spinePosition).cgPath
        if borderLayer.superlayer === layer {
            borderLayer.zPosition = 20
        }
    }
}

@MainActor
private final class NativeGradientOverlayView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    var gradientLayer: CAGradientLayer { layer as! CAGradientLayer }
}

@MainActor
final class NativeAssistantAttachmentCell: UICollectionViewCell {
    static let reuseID = "NativeAssistantAttachmentCell"
    private let host = UIView()
    private var bottomConstraint: NSLayoutConstraint!
    private var currentRow: NativeChatItem.AssistantAttachmentRow?
    private weak var delegate: (any NativeChatActionDelegate)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        host.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(host)
        bottomConstraint = host.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -14)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            host.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            host.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -20),
            bottomConstraint
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        host.subviews.forEach { $0.removeFromSuperview() }
    }

    func configure(_ row: NativeChatItem.AssistantAttachmentRow, dark: Bool, scale: CGFloat, delegate: (any NativeChatActionDelegate)?) {
        self.currentRow = row
        self.delegate = delegate
        bottomConstraint.constant = row.continuesToNext ? -2 : -14
        host.subviews.forEach { $0.removeFromSuperview() }

        let cardView: UIView = switch row.item.cardKind {
        case "generating":
            makeGeneratingCard(row, dark: dark, scale: scale)
        case "image":
            makePhotoCard(row, dark: dark, scale: scale)
        case "video":
            makeVideoCard(row, dark: dark, scale: scale)
        case "html", "story":
            makeHtmlLiveCard(row, dark: dark, scale: scale)
        default:
            makeDocumentCard(row, dark: dark, scale: scale)
        }
        cardView.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(cardView)
        NSLayoutConstraint.activate([
            cardView.topAnchor.constraint(equalTo: host.topAnchor),
            cardView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            cardView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            cardView.trailingAnchor.constraint(equalTo: host.trailingAnchor)
        ])
    }

    private func clampedRatio(_ raw: Double?, fallback: CGFloat) -> CGFloat {
        guard let raw, raw.isFinite, raw > 0 else { return fallback }
        return CGFloat(min(1.85, max(0.62, raw)))
    }

    private func makePhotoCard(_ row: NativeChatItem.AssistantAttachmentRow, dark: Bool, scale: CGFloat) -> UIView {
        let item = row.item
        let card = MuseSpineCardContainerView()
        card.spinePosition = row.spinePosition
        card.backgroundColor = NativeChatPalette.surface(dark: dark)
        card.borderColor = NativeChatPalette.line(dark: dark)
        card.accessibilityIdentifier = "assistant.card.image"

        let targetWidth: CGFloat = 276
        let ratio = clampedRatio(item.aspectRatio, fallback: 4.0 / 3.0)
        let targetHeight = min(340, max(140, (targetWidth / ratio).rounded()))

        let tapBtn = UIButton(type: .custom)
        tapBtn.translatesAutoresizingMaskIntoConstraints = false
        tapBtn.accessibilityLabel = String(localized: "预览\(item.name)", bundle: AppLanguage.resourceBundle)
        if let id = item.attachmentID {
            tapBtn.addAction(UIAction { [weak self] _ in self?.delegate?.chatPerformAttachmentAction(id: id, action: .preview) }, for: .touchUpInside)
        }
        card.addSubview(tapBtn)

        if let dataURL = item.previewDataURL, let img = DataURLImageCache.image(for: dataURL) {
            let iv = UIImageView(image: img)
            iv.contentMode = .scaleAspectFill
            iv.clipsToBounds = true
            iv.isUserInteractionEnabled = false
            iv.translatesAutoresizingMaskIntoConstraints = false
            tapBtn.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.topAnchor.constraint(equalTo: tapBtn.topAnchor),
                iv.bottomAnchor.constraint(equalTo: tapBtn.bottomAnchor),
                iv.leadingAnchor.constraint(equalTo: tapBtn.leadingAnchor),
                iv.trailingAnchor.constraint(equalTo: tapBtn.trailingAnchor)
            ])
        } else {
            let icon = UIImageView(image: UIImage(systemName: "photo", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)))
            icon.tintColor = NativeChatPalette.muted(dark: dark)
            let lbl = UILabel()
            lbl.text = item.title
            lbl.font = .systemFont(ofSize: 12.5 * scale, weight: .medium)
            lbl.textColor = NativeChatPalette.muted(dark: dark)
            let ph = UIStackView(arrangedSubviews: [icon, lbl])
            ph.axis = .vertical
            ph.spacing = 6
            ph.alignment = .center
            ph.isUserInteractionEnabled = false
            ph.translatesAutoresizingMaskIntoConstraints = false
            tapBtn.addSubview(ph)
            NSLayoutConstraint.activate([
                ph.centerXAnchor.constraint(equalTo: tapBtn.centerXAnchor),
                ph.centerYAnchor.constraint(equalTo: tapBtn.centerYAnchor)
            ])
        }

        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: targetWidth),
            card.heightAnchor.constraint(equalToConstant: targetHeight),
            tapBtn.topAnchor.constraint(equalTo: card.topAnchor),
            tapBtn.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            tapBtn.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            tapBtn.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        ])
        return card
    }

    private func makeVideoCard(_ row: NativeChatItem.AssistantAttachmentRow, dark: Bool, scale: CGFloat) -> UIView {
        let item = row.item
        let card = MuseSpineCardContainerView()
        card.spinePosition = row.spinePosition
        card.backgroundColor = UIColor(red: 16 / 255, green: 17 / 255, blue: 22 / 255, alpha: 1)
        card.borderColor = NativeChatPalette.line(dark: dark)
        card.accessibilityIdentifier = "assistant.card.video"

        let targetWidth: CGFloat = 296
        let ratio = clampedRatio(item.aspectRatio, fallback: 1.6)
        let targetHeight = min(300, max(160, (targetWidth / ratio).rounded()))

        let tapBtn = UIButton(type: .custom)
        tapBtn.translatesAutoresizingMaskIntoConstraints = false
        tapBtn.accessibilityLabel = "\(String(localized: "播放视频", bundle: AppLanguage.resourceBundle)) \(item.title)"
        if let id = item.attachmentID {
            tapBtn.addAction(UIAction { [weak self] _ in self?.delegate?.chatPerformAttachmentAction(id: id, action: .preview) }, for: .touchUpInside)
        }
        card.addSubview(tapBtn)

        if let dataURL = item.previewDataURL, let poster = DataURLImageCache.image(for: dataURL) {
            let iv = UIImageView(image: poster)
            iv.contentMode = .scaleAspectFill
            iv.clipsToBounds = true
            iv.isUserInteractionEnabled = false
            iv.translatesAutoresizingMaskIntoConstraints = false
            tapBtn.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.topAnchor.constraint(equalTo: tapBtn.topAnchor),
                iv.bottomAnchor.constraint(equalTo: tapBtn.bottomAnchor),
                iv.leadingAnchor.constraint(equalTo: tapBtn.leadingAnchor),
                iv.trailingAnchor.constraint(equalTo: tapBtn.trailingAnchor)
            ])
        } else {
            let bg = NativeGradientOverlayView()
            bg.isUserInteractionEnabled = false
            bg.gradientLayer.colors = [
                UIColor(red: 36 / 255, green: 46 / 255, blue: 78 / 255, alpha: 1).cgColor,
                UIColor(red: 14 / 255, green: 16 / 255, blue: 23 / 255, alpha: 1).cgColor
            ]
            bg.gradientLayer.startPoint = CGPoint(x: 0.2, y: 0)
            bg.gradientLayer.endPoint = CGPoint(x: 0.8, y: 1)
            bg.translatesAutoresizingMaskIntoConstraints = false
            tapBtn.addSubview(bg)
            NSLayoutConstraint.activate([
                bg.topAnchor.constraint(equalTo: tapBtn.topAnchor),
                bg.bottomAnchor.constraint(equalTo: tapBtn.bottomAnchor),
                bg.leadingAnchor.constraint(equalTo: tapBtn.leadingAnchor),
                bg.trailingAnchor.constraint(equalTo: tapBtn.trailingAnchor)
            ])
        }

        // Bottom subtle scrim for pure-white duration legibility
        let scrim = NativeGradientOverlayView()
        scrim.isUserInteractionEnabled = false
        scrim.gradientLayer.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.44).cgColor]
        scrim.gradientLayer.locations = [0.58, 1.0]
        scrim.translatesAutoresizingMaskIntoConstraints = false
        tapBtn.addSubview(scrim)
        NSLayoutConstraint.activate([
            scrim.topAnchor.constraint(equalTo: tapBtn.topAnchor),
            scrim.bottomAnchor.constraint(equalTo: tapBtn.bottomAnchor),
            scrim.leadingAnchor.constraint(equalTo: tapBtn.leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: tapBtn.trailingAnchor)
        ])

        // Centered 50pt frosted circular play button
        let orb = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        orb.isUserInteractionEnabled = false
        orb.layer.cornerRadius = 25
        orb.clipsToBounds = true
        orb.layer.borderWidth = 0.75
        orb.layer.borderColor = UIColor.white.withAlphaComponent(0.34).cgColor
        orb.translatesAutoresizingMaskIntoConstraints = false
        let playGlyph = UIImageView(image: UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)))
        playGlyph.tintColor = .white
        playGlyph.translatesAutoresizingMaskIntoConstraints = false
        orb.contentView.addSubview(playGlyph)
        tapBtn.addSubview(orb)
        NSLayoutConstraint.activate([
            orb.widthAnchor.constraint(equalToConstant: 50),
            orb.heightAnchor.constraint(equalToConstant: 50),
            orb.centerXAnchor.constraint(equalTo: tapBtn.centerXAnchor),
            orb.centerYAnchor.constraint(equalTo: tapBtn.centerYAnchor),
            playGlyph.centerXAnchor.constraint(equalTo: orb.contentView.centerXAnchor, constant: 1.5),
            playGlyph.centerYAnchor.constraint(equalTo: orb.contentView.centerYAnchor)
        ])

        // Bottom-right pure white tabular-numeral duration watermark (no background pill)
        if let duration = item.duration, !duration.isEmpty {
            let durLbl = UILabel()
            durLbl.text = duration
            durLbl.font = .monospacedDigitSystemFont(ofSize: 13 * scale, weight: .semibold)
            durLbl.textColor = .white
            durLbl.layer.shadowColor = UIColor.black.cgColor
            durLbl.layer.shadowOpacity = 0.65
            durLbl.layer.shadowRadius = 3
            durLbl.layer.shadowOffset = CGSize(width: 0, height: 1)
            durLbl.isUserInteractionEnabled = false
            durLbl.translatesAutoresizingMaskIntoConstraints = false
            tapBtn.addSubview(durLbl)
            NSLayoutConstraint.activate([
                durLbl.trailingAnchor.constraint(equalTo: tapBtn.trailingAnchor, constant: -11),
                durLbl.bottomAnchor.constraint(equalTo: tapBtn.bottomAnchor, constant: -9)
            ])
        }

        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: targetWidth),
            card.heightAnchor.constraint(equalToConstant: targetHeight),
            tapBtn.topAnchor.constraint(equalTo: card.topAnchor),
            tapBtn.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            tapBtn.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            tapBtn.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        ])
        return card
    }

    private func makeHtmlLiveCard(_ row: NativeChatItem.AssistantAttachmentRow, dark: Bool, scale: CGFloat) -> UIView {
        let item = row.item
        let card = MuseSpineCardContainerView()
        card.spinePosition = row.spinePosition
        card.backgroundColor = NativeChatPalette.elevated(dark: dark)
        card.borderColor = NativeChatPalette.line(dark: dark)
        card.accessibilityIdentifier = "assistant.card.html"

        let vStack = UIStackView()
        vStack.axis = .vertical
        vStack.spacing = 0
        vStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(vStack)

        // Top Live Window Viewport (pure native UIKit — never embeds WKWebView in transcript)
        let stageBtn = UIButton(type: .custom)
        stageBtn.accessibilityLabel = String(localized: "预览\(item.name)", bundle: AppLanguage.resourceBundle)
        if let id = item.attachmentID {
            stageBtn.addAction(UIAction { [weak self] _ in self?.delegate?.chatPerformAttachmentAction(id: id, action: .preview) }, for: .touchUpInside)
        }
        let stageFrame = UIView()
        stageFrame.isUserInteractionEnabled = false
        stageFrame.backgroundColor = NativeChatPalette.stageFrame(dark: dark)
        stageFrame.layer.cornerRadius = 15
        stageFrame.layer.cornerCurve = .continuous
        stageFrame.layer.borderWidth = 0.5
        stageFrame.layer.borderColor = NativeChatPalette.line(dark: dark).cgColor
        stageFrame.clipsToBounds = true
        stageFrame.translatesAutoresizingMaskIntoConstraints = false
        stageBtn.addSubview(stageFrame)
        NSLayoutConstraint.activate([
            stageFrame.topAnchor.constraint(equalTo: stageBtn.topAnchor, constant: 6),
            stageFrame.leadingAnchor.constraint(equalTo: stageBtn.leadingAnchor, constant: 6),
            stageFrame.trailingAnchor.constraint(equalTo: stageBtn.trailingAnchor, constant: -6),
            stageFrame.bottomAnchor.constraint(equalTo: stageBtn.bottomAnchor)
        ])

        if let dataURL = item.previewDataURL, let snap = DataURLImageCache.image(for: dataURL) {
            let iv = UIImageView(image: snap)
            iv.contentMode = .scaleAspectFill
            iv.clipsToBounds = true
            iv.translatesAutoresizingMaskIntoConstraints = false
            stageFrame.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.topAnchor.constraint(equalTo: stageFrame.topAnchor),
                iv.bottomAnchor.constraint(equalTo: stageFrame.bottomAnchor),
                iv.leadingAnchor.constraint(equalTo: stageFrame.leadingAnchor),
                iv.trailingAnchor.constraint(equalTo: stageFrame.trailingAnchor),
                stageFrame.heightAnchor.constraint(equalToConstant: 158)
            ])
        } else {
            let stageStack = UIStackView()
            stageStack.axis = .vertical
            stageStack.spacing = 6
            stageStack.alignment = .leading
            stageStack.translatesAutoresizingMaskIntoConstraints = false

            let pill = UILabel()
            pill.text = "  \(item.htmlPreview?.badge ?? String(localized: "交互页面预览", bundle: AppLanguage.resourceBundle))  "
            pill.font = .systemFont(ofSize: 9.5 * scale, weight: .semibold)
            pill.textColor = NativeChatPalette.muted(dark: dark)
            pill.backgroundColor = NativeChatPalette.surface(dark: dark)
            pill.layer.cornerRadius = 9
            pill.clipsToBounds = true
            pill.heightAnchor.constraint(equalToConstant: 18).isActive = true
            stageStack.addArrangedSubview(pill)

            let heading = UILabel()
            heading.text = item.htmlPreview?.heading ?? item.title
            heading.font = .systemFont(ofSize: 15 * scale, weight: .semibold)
            heading.textColor = NativeChatPalette.ink(dark: dark)
            heading.numberOfLines = 2
            stageStack.addArrangedSubview(heading)

            if let summary = item.htmlPreview?.summary, !summary.isEmpty {
                let sumLbl = UILabel()
                sumLbl.text = summary
                sumLbl.font = .systemFont(ofSize: 10.5 * scale, weight: .regular)
                sumLbl.textColor = NativeChatPalette.muted(dark: dark)
                sumLbl.numberOfLines = 2
                stageStack.addArrangedSubview(sumLbl)
            }

            let actions = Array((item.htmlPreview?.actions ?? []).prefix(2))
            if !actions.isEmpty {
                let miniCard = UIView()
                miniCard.backgroundColor = NativeChatPalette.elevated(dark: dark)
                miniCard.layer.cornerRadius = 10
                miniCard.layer.borderWidth = 0.5
                miniCard.layer.borderColor = NativeChatPalette.line(dark: dark).cgColor
                let actRow = UIStackView()
                actRow.axis = .horizontal
                actRow.spacing = 6
                actRow.translatesAutoresizingMaskIntoConstraints = false
                for (idx, label) in actions.enumerated() {
                    let chip = UILabel()
                    chip.text = "  \(label)  "
                    chip.font = .systemFont(ofSize: 9.5 * scale, weight: idx == 0 ? .semibold : .medium)
                    chip.textColor = idx == 0 ? NativeChatPalette.canvas(dark: dark) : NativeChatPalette.ink(dark: dark)
                    chip.backgroundColor = idx == 0 ? NativeChatPalette.ink(dark: dark) : NativeChatPalette.surface(dark: dark)
                    chip.layer.cornerRadius = 10
                    chip.clipsToBounds = true
                    chip.heightAnchor.constraint(equalToConstant: 20).isActive = true
                    actRow.addArrangedSubview(chip)
                }
                miniCard.addSubview(actRow)
                NSLayoutConstraint.activate([
                    actRow.topAnchor.constraint(equalTo: miniCard.topAnchor, constant: 8),
                    actRow.bottomAnchor.constraint(equalTo: miniCard.bottomAnchor, constant: -8),
                    actRow.leadingAnchor.constraint(equalTo: miniCard.leadingAnchor, constant: 9),
                    actRow.trailingAnchor.constraint(lessThanOrEqualTo: miniCard.trailingAnchor, constant: -9)
                ])
                stageStack.addArrangedSubview(miniCard)
                miniCard.widthAnchor.constraint(equalTo: stageStack.widthAnchor).isActive = true
            }

            stageFrame.addSubview(stageStack)
            NSLayoutConstraint.activate([
                stageStack.topAnchor.constraint(equalTo: stageFrame.topAnchor, constant: 12),
                stageStack.leadingAnchor.constraint(equalTo: stageFrame.leadingAnchor, constant: 12),
                stageStack.trailingAnchor.constraint(equalTo: stageFrame.trailingAnchor, constant: -12),
                stageStack.bottomAnchor.constraint(equalTo: stageFrame.bottomAnchor, constant: -12)
            ])
        }

        // Bottom subtle fade on stage viewport
        let fade = NativeGradientOverlayView()
        fade.isUserInteractionEnabled = false
        let stageBg = NativeChatPalette.stageFrame(dark: dark)
        fade.gradientLayer.colors = [stageBg.withAlphaComponent(0).cgColor, stageBg.withAlphaComponent(0.9).cgColor]
        fade.translatesAutoresizingMaskIntoConstraints = false
        stageFrame.addSubview(fade)
        NSLayoutConstraint.activate([
            fade.leadingAnchor.constraint(equalTo: stageFrame.leadingAnchor),
            fade.trailingAnchor.constraint(equalTo: stageFrame.trailingAnchor),
            fade.bottomAnchor.constraint(equalTo: stageFrame.bottomAnchor),
            fade.heightAnchor.constraint(equalToConstant: 20)
        ])

        vStack.addArrangedSubview(stageBtn)
        vStack.addArrangedSubview(makeCardFooter(item, isHtml: true, dark: dark, scale: scale))

        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: 320),
            vStack.topAnchor.constraint(equalTo: card.topAnchor),
            vStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            vStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            vStack.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        ])
        return card
    }

    private func makeDocumentCard(_ row: NativeChatItem.AssistantAttachmentRow, dark: Bool, scale: CGFloat) -> UIView {
        let item = row.item
        let card = MuseSpineCardContainerView()
        card.spinePosition = row.spinePosition
        card.backgroundColor = NativeChatPalette.elevated(dark: dark)
        card.borderColor = NativeChatPalette.line(dark: dark)
        card.accessibilityIdentifier = item.cardKind == "markdown" ? "assistant.card.markdown" : "assistant.card.document"

        let vStack = UIStackView()
        vStack.axis = .vertical
        vStack.spacing = 0
        vStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(vStack)

        if let excerpt = item.excerpt, !excerpt.isEmpty {
            let exBtn = UIButton(type: .custom)
            exBtn.accessibilityLabel = String(localized: "预览\(item.name)", bundle: AppLanguage.resourceBundle)
            if let id = item.attachmentID {
                exBtn.addAction(UIAction { [weak self] _ in self?.delegate?.chatPerformAttachmentAction(id: id, action: .preview) }, for: .touchUpInside)
            }
            let box = UIView()
            box.isUserInteractionEnabled = false
            box.backgroundColor = NativeChatPalette.surface(dark: dark)
            box.layer.cornerRadius = 10
            box.translatesAutoresizingMaskIntoConstraints = false
            let exLbl = UILabel()
            exLbl.text = excerpt
            exLbl.font = .systemFont(ofSize: 11.5 * scale)
            exLbl.textColor = NativeChatPalette.muted(dark: dark)
            exLbl.numberOfLines = 2
            exLbl.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(exLbl)
            exBtn.addSubview(box)
            NSLayoutConstraint.activate([
                box.topAnchor.constraint(equalTo: exBtn.topAnchor, constant: 8),
                box.leadingAnchor.constraint(equalTo: exBtn.leadingAnchor, constant: 11),
                box.trailingAnchor.constraint(equalTo: exBtn.trailingAnchor, constant: -11),
                box.bottomAnchor.constraint(equalTo: exBtn.bottomAnchor),
                exLbl.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
                exLbl.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
                exLbl.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                exLbl.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10)
            ])
            vStack.addArrangedSubview(exBtn)
        }

        vStack.addArrangedSubview(makeCardFooter(item, isHtml: false, dark: dark, scale: scale))

        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: 320),
            vStack.topAnchor.constraint(equalTo: card.topAnchor),
            vStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            vStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            vStack.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        ])
        return card
    }

    private func makeGeneratingCard(_ row: NativeChatItem.AssistantAttachmentRow, dark: Bool, scale: CGFloat) -> UIView {
        let item = row.item
        let card = MuseSpineCardContainerView()
        card.spinePosition = row.spinePosition
        card.backgroundColor = NativeChatPalette.assistantBubbleBg(dark: dark)
        card.borderColor = NativeChatPalette.assistantBubbleRing(dark: dark)
        card.accessibilityIdentifier = "assistant.card.generating"

        let box = UIView()
        box.backgroundColor = NativeChatPalette.surface(dark: dark)
        box.layer.cornerRadius = 12
        box.heightAnchor.constraint(equalToConstant: 84).isActive = true
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = NativeChatPalette.muted(dark: dark)
        spinner.startAnimating()
        let titleLbl = UILabel()
        titleLbl.text = item.title.isEmpty ? String(localized: "正在生成文件…", bundle: AppLanguage.resourceBundle) : item.title
        titleLbl.font = .systemFont(ofSize: 12 * scale, weight: .medium)
        titleLbl.textColor = NativeChatPalette.muted(dark: dark)
        let inner = UIStackView(arrangedSubviews: [spinner, titleLbl])
        inner.axis = .vertical
        inner.spacing = 6
        inner.alignment = .center
        inner.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            inner.centerYAnchor.constraint(equalTo: box.centerYAnchor)
        ])

        let sub = UILabel()
        sub.text = [item.format, item.size].filter { !$0.isEmpty }.joined(separator: " · ")
        sub.font = .monospacedDigitSystemFont(ofSize: 11.5 * scale, weight: .regular)
        sub.textColor = NativeChatPalette.muted(dark: dark)

        let stack = UIStackView(arrangedSubviews: sub.text?.isEmpty == false ? [box, sub] : [box])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: 296),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 13),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -13)
        ])
        return card
    }

    private func makeCardFooter(_ item: NativeChatItem.AttachmentItem, isHtml: Bool, dark: Bool, scale: CGFloat) -> UIView {
        let foot = UIStackView()
        foot.axis = .horizontal
        foot.spacing = 8
        foot.alignment = .center
        foot.layoutMargins = UIEdgeInsets(top: 10, left: 11, bottom: 10, right: 10)
        foot.isLayoutMarginsRelativeArrangement = true

        let mainBtn = UIButton(type: .custom)
        mainBtn.accessibilityLabel = String(localized: "预览\(item.name)", bundle: AppLanguage.resourceBundle)
        if let id = item.attachmentID {
            mainBtn.addAction(UIAction { [weak self] _ in self?.delegate?.chatPerformAttachmentAction(id: id, action: .preview) }, for: .touchUpInside)
        }

        let iconView = UIImageView(image: Self.foldedDocumentIcon(isHtml: isHtml, dark: dark))
        iconView.contentMode = .scaleAspectFit
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([iconView.widthAnchor.constraint(equalToConstant: 32), iconView.heightAnchor.constraint(equalToConstant: 36)])

        let titleLbl = UILabel()
        titleLbl.text = item.title.isEmpty ? item.name : item.title
        titleLbl.font = .systemFont(ofSize: 13.5 * scale, weight: .semibold)
        titleLbl.textColor = NativeChatPalette.ink(dark: dark)
        titleLbl.lineBreakMode = .byTruncatingTail

        let fmt = item.format.isEmpty ? (isHtml ? "HTML" : "FILE") : item.format
        let metaLbl = UILabel()
        metaLbl.text = [fmt, item.size].filter { !$0.isEmpty }.joined(separator: " · ")
        metaLbl.font = .monospacedDigitSystemFont(ofSize: 11.5 * scale, weight: .regular)
        metaLbl.textColor = NativeChatPalette.muted(dark: dark)

        let metaStack = UIStackView(arrangedSubviews: [titleLbl, metaLbl])
        metaStack.axis = .vertical
        metaStack.spacing = 2
        metaStack.isUserInteractionEnabled = false

        let mainInner = UIStackView(arrangedSubviews: [iconView, metaStack])
        mainInner.axis = .horizontal
        mainInner.spacing = 10
        mainInner.alignment = .center
        mainInner.isUserInteractionEnabled = false
        mainInner.translatesAutoresizingMaskIntoConstraints = false
        mainBtn.addSubview(mainInner)
        NSLayoutConstraint.activate([
            mainInner.topAnchor.constraint(equalTo: mainBtn.topAnchor),
            mainInner.bottomAnchor.constraint(equalTo: mainBtn.bottomAnchor),
            mainInner.leadingAnchor.constraint(equalTo: mainBtn.leadingAnchor),
            mainInner.trailingAnchor.constraint(equalTo: mainBtn.trailingAnchor)
        ])

        let moreBtn = UIButton(type: .system)
        moreBtn.setImage(UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium)), for: .normal)
        moreBtn.tintColor = NativeChatPalette.muted(dark: dark)
        moreBtn.accessibilityLabel = String(localized: "更多操作", bundle: AppLanguage.resourceBundle)
        moreBtn.showsMenuAsPrimaryAction = true
        moreBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([moreBtn.widthAnchor.constraint(equalToConstant: 30), moreBtn.heightAnchor.constraint(equalToConstant: 30)])

        if let id = item.attachmentID {
            let b = AppLanguage.resourceBundle
            var actions: [UIAction] = [
                UIAction(
                    title: String(localized: isHtml ? "全屏交互预览" : "阅读全文", bundle: b),
                    image: UIImage(systemName: isHtml ? "arrow.up.left.and.arrow.down.right" : "doc.text")
                ) { [weak self] _ in
                    self?.delegate?.chatPerformAttachmentAction(id: id, action: .preview)
                }
            ]
            if isHtml || item.cardKind == "markdown" {
                actions.append(UIAction(
                    title: String(localized: "查看源码", bundle: b),
                    image: UIImage(systemName: "chevron.left.forwardslash.chevron.right")
                ) { [weak self] _ in
                    self?.delegate?.chatPerformAttachmentAction(id: id, action: .source)
                })
            }
            actions.append(UIAction(
                title: String(localized: "分享 / 导出", bundle: b),
                image: UIImage(systemName: "square.and.arrow.up")
            ) { [weak self] _ in
                self?.delegate?.chatPerformAttachmentAction(id: id, action: .export)
            })
            moreBtn.menu = UIMenu(title: "", children: actions)
        }

        foot.addArrangedSubview(mainBtn)
        foot.addArrangedSubview(moreBtn)
        return foot
    }

    private static func foldedDocumentIcon(isHtml: Bool, dark: Bool) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 36))
        return renderer.image { ctx in
            let cg = ctx.cgContext
            let bodyPath = UIBezierPath()
            bodyPath.move(to: CGPoint(x: 8, y: 1))
            bodyPath.addLine(to: CGPoint(x: 20, y: 1))
            bodyPath.addLine(to: CGPoint(x: 28, y: 9))
            bodyPath.addLine(to: CGPoint(x: 28, y: 31))
            bodyPath.addArc(withCenter: CGPoint(x: 24, y: 31), radius: 4, startAngle: 0, endAngle: .pi / 2, clockwise: true)
            bodyPath.addLine(to: CGPoint(x: 8, y: 35))
            bodyPath.addArc(withCenter: CGPoint(x: 8, y: 31), radius: 4, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
            bodyPath.addLine(to: CGPoint(x: 4, y: 5))
            bodyPath.addArc(withCenter: CGPoint(x: 8, y: 5), radius: 4, startAngle: .pi, endAngle: 1.5 * .pi, clockwise: true)
            bodyPath.close()

            NativeChatPalette.surface(dark: dark).setFill()
            bodyPath.fill()
            NativeChatPalette.lineStrong(dark: dark).setStroke()
            bodyPath.lineWidth = 0.75
            bodyPath.stroke()

            let fold = UIBezierPath()
            fold.move(to: CGPoint(x: 20, y: 1))
            fold.addLine(to: CGPoint(x: 20, y: 7))
            fold.addArc(withCenter: CGPoint(x: 22, y: 7), radius: 2, startAngle: .pi, endAngle: .pi / 2, clockwise: false)
            fold.addLine(to: CGPoint(x: 28, y: 9))
            fold.close()
            NativeChatPalette.lineStrong(dark: dark).setFill()
            fold.fill()

            let ink = NativeChatPalette.ink(dark: dark)
            if isHtml {
                let rects: [(CGRect, CGFloat)] = [
                    (CGRect(x: 9.5, y: 15.5, width: 5.5, height: 5.5), 0.78),
                    (CGRect(x: 17, y: 15.5, width: 5.5, height: 5.5), 0.45),
                    (CGRect(x: 9.5, y: 23, width: 5.5, height: 5.5), 0.45),
                    (CGRect(x: 17, y: 23, width: 5.5, height: 5.5), 0.78),
                ]
                for (r, alpha) in rects {
                    ink.withAlphaComponent(alpha).setFill()
                    UIBezierPath(roundedRect: r, cornerRadius: 1.4).fill()
                }
            } else {
                cg.setStrokeColor(ink.withAlphaComponent(0.72).cgColor)
                cg.setLineWidth(1.5)
                cg.setLineCap(.round)
                for (y, xEnd) in [(17.5, 22.5), (22.0, 22.5), (26.5, 18.0)] {
                    cg.move(to: CGPoint(x: 9.5, y: y))
                    cg.addLine(to: CGPoint(x: xEnd, y: y))
                }
                cg.strokePath()
            }
        }
    }
}

@MainActor
final class NativeTypingCell: UICollectionViewCell {
    static let reuseID = "NativeTypingCell"
    private let pill = UIView()
    private let dots: [UIView] = (0..<3).map { _ in UIView() }
    private let statusLabel = UILabel()
    private var animating = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        pill.layer.cornerRadius = 19
        pill.layer.borderWidth = 0.5
        pill.translatesAutoresizingMaskIntoConstraints = false
        let dotStack = UIStackView(arrangedSubviews: dots)
        dotStack.axis = .horizontal
        dotStack.spacing = 4.5
        dotStack.alignment = .center
        dotStack.translatesAutoresizingMaskIntoConstraints = false
        for dot in dots {
            dot.layer.cornerRadius = 3
            dot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 6), dot.heightAnchor.constraint(equalToConstant: 6)])
        }
        pill.addSubview(dotStack)
        NSLayoutConstraint.activate([
            pill.widthAnchor.constraint(equalToConstant: 56),
            pill.heightAnchor.constraint(equalToConstant: 38),
            dotStack.centerXAnchor.constraint(equalTo: pill.centerXAnchor),
            dotStack.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
        ])

        statusLabel.numberOfLines = 1
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let row = UIStackView(arrangedSubviews: [pill, statusLabel, UIView()])
        row.axis = .horizontal
        row.spacing = 10
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -14),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 52)
        ])
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "助理正在回复", bundle: AppLanguage.resourceBundle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        stopWave()
    }

    func configure(_ row: NativeChatItem.TypingRow, dark: Bool, reduceMotion: Bool, active: Bool, scale: CGFloat) {
        pill.backgroundColor = NativeChatPalette.assistantBubbleBg(dark: dark)
        pill.layer.borderColor = NativeChatPalette.assistantBubbleRing(dark: dark).cgColor
        let dotColor = NativeChatPalette.ink(dark: dark)
        for dot in dots { dot.backgroundColor = dotColor }

        pill.isHidden = !row.waiting && row.statusLabel != nil
        pill.alpha = row.waiting ? 1 : 0
        accessibilityElementsHidden = !row.waiting && row.statusLabel == nil

        statusLabel.isHidden = row.statusLabel == nil
        statusLabel.text = row.statusLabel
        statusLabel.font = .systemFont(ofSize: 13.5 * scale)
        statusLabel.textColor = row.isContextFailed ? NativeChatPalette.failure(dark: dark) : NativeChatPalette.muted(dark: dark)

        if row.waiting && active && !reduceMotion {
            startWave()
        } else {
            stopWave()
        }
    }

    private func startWave() {
        guard !animating else { return }
        animating = true
        let duration: CFTimeInterval = 1.28
        for (idx, dot) in dots.enumerated() {
            let offset = -duration + CFTimeInterval(idx) * 0.15
            let yAnim = CAKeyframeAnimation(keyPath: "transform.translation.y")
            yAnim.values = [0, -3.0, 3.0, 0, 0]
            yAnim.keyTimes = [0, 0.24, 0.48, 0.72, 1.0]
            let opAnim = CAKeyframeAnimation(keyPath: "opacity")
            opAnim.values = [0.36, 0.90, 0.44, 0.36, 0.36]
            opAnim.keyTimes = [0, 0.24, 0.48, 0.72, 1.0]
            let group = CAAnimationGroup()
            group.animations = [yAnim, opAnim]
            group.duration = duration
            group.repeatCount = .infinity
            group.beginTime = CACurrentMediaTime() + offset
            group.isRemovedOnCompletion = false
            dot.layer.add(group, forKey: "museWave")
        }
    }

    private func stopWave() {
        animating = false
        for dot in dots {
            dot.layer.removeAnimation(forKey: "museWave")
            dot.layer.opacity = 0.36
        }
    }
}
#endif
