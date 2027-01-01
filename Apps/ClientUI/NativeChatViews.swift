#if os(iOS)
import SwiftUI
import UIKit
import MoMoAgentClient
import MoMoContracts

private func VL(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: AppLanguage.resourceBundle)
}

@MainActor @Observable
final class NativeChatUIState {
    struct ChoiceDecline { var declined = false; var editing = false; var draft = ""; var saved = "" }
    var processExpanded: [String: Bool] = [:]
    var stepExpanded: [String: Bool] = [:]
    var choiceSelections: [String: Set<Int>] = [:]
    var choiceDeclines: [String: ChoiceDecline] = [:]
    func reset() { processExpanded.removeAll(); stepExpanded.removeAll(); choiceSelections.removeAll(); choiceDeclines.removeAll() }
}

@MainActor
private enum DataURLImageCache {
    private static let cache: NSCache<NSString, UIImage> = { let c = NSCache<NSString, UIImage>(); c.countLimit = 64; return c }()
    static func image(for dataURL: String) -> UIImage? {
        if let hit = cache.object(forKey: dataURL as NSString) { return hit }
        guard let comma = dataURL.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...]), options: .ignoreUnknownCharacters),
              let img = UIImage(data: data) else { return nil }
        cache.setObject(img, forKey: dataURL as NSString)
        return img
    }
}

@MainActor
private extension UIView {
    func addPinned(_ sub: UIView, insets: UIEdgeInsets = .zero) {
        sub.translatesAutoresizingMaskIntoConstraints = false
        addSubview(sub)
        NSLayoutConstraint.activate([
            sub.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            sub.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            sub.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
            sub.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom)
        ])
    }
}

// MARK: - SelectableChatTextView (Zero-Reflow In-Place Selection + Link Tap)

@MainActor
final class SelectableChatTextView: UITextView {
    var onOpenURL: ((URL) -> Void)?
    private var selectionActive = false

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        backgroundColor = .clear; isOpaque = false; isEditable = false; isSelectable = false; isScrollEnabled = false
        textContainerInset = .zero; self.textContainer.lineFragmentPadding = 0; adjustsFontForContentSizeCategory = false
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .horizontal)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleLinkTap(_:)))
        tap.cancelsTouchesInView = false; addGestureRecognizer(tap)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var canBecomeFirstResponder: Bool { selectionActive }

    func activateInPlaceSelection(around point: CGPoint?) {
        guard attributedText.length > 0 else { return }
        selectionActive = true; isSelectable = true
        let target = point.flatMap(closestPosition(to:)).map { offset(from: beginningOfDocument, to: $0) } ?? 0
        let ns = attributedText.string as NSString
        var range = NSRange(location: 0, length: ns.length)
        if target >= 0, target < ns.length {
            ns.enumerateSubstrings(in: range, options: .byWords) { _, sub, _, stop in
                if NSLocationInRange(target, sub) { range = sub; stop.pointee = true }
            }
        }
        becomeFirstResponder(); selectedRange = range
    }

    func deactivateInPlaceSelection() {
        guard selectionActive || isSelectable else { return }
        selectionActive = false; selectedRange = NSRange(location: 0, length: 0)
        if isFirstResponder { resignFirstResponder() }
        isSelectable = false
    }

    @objc private func handleLinkTap(_ g: UITapGestureRecognizer) {
        guard !selectionActive, g.state == .ended, attributedText.length > 0,
              let pos = closestPosition(to: g.location(in: self)) else { return }
        let idx = offset(from: beginningOfDocument, to: pos)
        guard idx >= 0, idx < attributedText.length else { return }
        if let url = (attributedText.attribute(.link, at: idx, effectiveRange: nil) as? URL)
            ?? (idx > 0 ? attributedText.attribute(.link, at: idx - 1, effectiveRange: nil) as? URL : nil) {
            onOpenURL?(url)
        }
    }
}

// MARK: - MuseBubbleView (21/6 Spine Corners + Native UIContextMenuInteraction)

@MainActor
final class MuseBubbleView: UIView, UIContextMenuInteractionDelegate {
    private static let reactions: [(ChatMessageReaction, String.LocalizationValue, String)] = [
        (.thumbsUp, "赞成", "hand.thumbsup"), (.heart, "喜欢", "heart"),
        (.thumbsDown, "不太对", "hand.thumbsdown"), (.spark, "有启发", "sparkles"), (.smile, "开心", "face.smiling")
    ]
    private let bgLayer = CAShapeLayer(), borderLayer = CAShapeLayer()
    private let highlightOverlayLayer = CAShapeLayer()
    var isUser = false { didSet { applyColors() } }
    var spinePosition: NativeBubblePosition = .single { didSet { if oldValue != spinePosition { setNeedsLayout() } } }
    var messageID = "", canonicalMessageID = "", copyText = "", canFeedback = false, canRegenerate = false, canReply = false
    var currentReaction: String?
    var codeTextAtPoint: ((CGPoint) -> String?)?
    var primaryTextView: (() -> SelectableChatTextView?)?
    weak var coordinator: NativeChatCoordinator?
    private var pendingReplyFocus = false
    private var highlightGeneration: UInt64 = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.insertSublayer(bgLayer, at: 0)
        borderLayer.fillColor = UIColor.clear.cgColor; borderLayer.lineWidth = 0.5
        layer.addSublayer(borderLayer)
        highlightOverlayLayer.fillColor = UIColor.systemBlue.withAlphaComponent(0.18).cgColor
        highlightOverlayLayer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.55).cgColor
        highlightOverlayLayer.lineWidth = 1.5
        highlightOverlayLayer.opacity = 0
        layer.addSublayer(highlightOverlayLayer)
        addInteraction(UIContextMenuInteraction(delegate: self))
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.applyColors() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func applyColors() {
        bgLayer.fillColor = (isUser ? NativeChatColors.userBubbleBg : NativeChatColors.assistantBubbleBg).resolvedColor(with: traitCollection).cgColor
        borderLayer.strokeColor = (isUser ? NativeChatColors.userBubbleRing : NativeChatColors.assistantBubbleRing).resolvedColor(with: traitCollection).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyColors()
        let path = Self.musePath(in: bounds, isUser: isUser, position: spinePosition).cgPath
        bgLayer.frame = bounds; bgLayer.path = path
        borderLayer.frame = bounds; borderLayer.path = Self.musePath(in: bounds.insetBy(dx: 0.25, dy: 0.25), isUser: isUser, position: spinePosition).cgPath
        highlightOverlayLayer.frame = bounds; highlightOverlayLayer.path = path
    }

    func resetHighlightState() {
        highlightGeneration &+= 1
        highlightOverlayLayer.removeAnimation(forKey: "quoteHighlight")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        highlightOverlayLayer.opacity = 0
        CATransaction.commit()
        layer.removeAllAnimations()
        transform = .identity
        pendingReplyFocus = false
    }

    func flashQuoteHighlight(reduceMotion: Bool) {
        highlightGeneration &+= 1
        let generation = highlightGeneration
        highlightOverlayLayer.removeAllAnimations()
        layer.removeAllAnimations()
        transform = .identity
        let tint = UIColor.systemBlue.resolvedColor(with: traitCollection)
        highlightOverlayLayer.fillColor = tint.withAlphaComponent(isUser ? 0.26 : 0.16).cgColor
        highlightOverlayLayer.strokeColor = tint.withAlphaComponent(0.6).cgColor
        if reduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            highlightOverlayLayer.opacity = 1
            CATransaction.commit()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                guard let self, self.highlightGeneration == generation else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.highlightOverlayLayer.opacity = 0
                CATransaction.commit()
            }
            return
        }
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 1.0, 1.0, 0.0]
        fade.keyTimes = [0.0, 0.14, 0.55, 1.0]
        fade.duration = 0.9
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        highlightOverlayLayer.opacity = 0
        highlightOverlayLayer.add(fade, forKey: "quoteHighlight")
        UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.transform = CGAffineTransform(scaleX: 1.018, y: 1.018)
        } completion: { [weak self] _ in
            guard let self, self.highlightGeneration == generation else { return }
            UIView.animate(withDuration: 0.24, delay: 0.06, usingSpringWithDamping: 0.72, initialSpringVelocity: 0.2, options: [.beginFromCurrentState]) {
                self.transform = .identity
            }
        }
    }

    static func musePath(in rect: CGRect, isUser: Bool, position: NativeBubblePosition) -> UIBezierPath {
        guard rect.width > 1, rect.height > 1 else { return UIBezierPath(rect: rect) }
        let (tl, tr, br, bl) = museRadii(isUser: isUser, position: position)
        let m = min(rect.width, rect.height) * 0.5
        let (rTL, rTR, rBR, rBL) = (min(tl, m), min(tr, m), min(br, m), min(bl, m))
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

    nonisolated static func museRadii(isUser: Bool, position: NativeBubblePosition) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
        let o: CGFloat = 21, s: CGFloat = 6, a: CGFloat = 7
        return switch (isUser, position) {
        case (true, .first): (o, o, s, o); case (true, .middle): (o, s, s, o); case (true, .last): (o, s, o, o); case (true, .single): (o, o, a, o)
        case (false, .first): (o, o, o, s); case (false, .middle): (s, o, o, s); case (false, .last): (s, o, o, o); case (false, .single): (o, o, o, a)
        }
    }

    func buildContextMenu(at loc: CGPoint) -> UIMenu? {
        guard !copyText.isEmpty else { return nil }
        let (text, code, mid, canonID, fb, cur, regen, allowReply, role) = (
            copyText, codeTextAtPoint?(loc), messageID, canonicalMessageID,
            canFeedback, currentReaction, canRegenerate, canReply,
            isUser ? ChatReplyReference.Role.user : ChatReplyReference.Role.assistant
        )
        var items: [UIMenuElement] = []
        if fb {
            let acts = Self.reactions.map { r, title, sym in
                let on = cur == r.rawValue
                return UIAction(title: VL(title), image: UIImage(systemName: sym), state: on ? .on : .off) { [weak self] _ in
                    self?.coordinator?.setFeedback(messageID: mid, reaction: on ? nil : r.rawValue)
                }
            }
            items.append(UIMenu(title: "", options: [.displayInline, .displayAsPalette], children: acts))
        }
        if allowReply, !canonID.isEmpty {
            items.append(UIAction(title: VL("回复"), image: UIImage(systemName: "arrowshape.turn.up.left")) { [weak self] _ in
                guard let self else { return }
                let ref = ChatReplyReference(messageID: canonID, role: role, excerpt: text)
                guard ref.isValid else { return }
                self.pendingReplyFocus = true
                self.coordinator?.stageReply(ref, focusComposer: false)
            })
        }
        if let spaceStore = coordinator?.spaceStore, !canonID.isEmpty,
           !canonID.hasPrefix("outgoing-"), !canonID.hasPrefix("local-"), !canonID.hasSuffix(":streaming") {
            let starItemID = SpaceItem.messageItemID(for: canonID)
            let starred = spaceStore.isStarred(starItemID)
            let source: SpaceItemSource = isUser ? .user : .momo
            items.append(UIAction(
                title: VL(starred ? "取消收藏" : "收藏"),
                image: UIImage(systemName: starred ? "bookmark.fill" : "bookmark")
            ) { _ in
                Task { @MainActor in
                    await spaceStore.toggleStar(itemID: starItemID, messageID: canonID, content: text, source: source)
                }
            })
        }
        items.append(UIAction(title: VL("拷贝"), image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = text })
        if let code, !code.isEmpty {
            items.append(UIAction(title: VL("拷贝代码"), image: UIImage(systemName: "chevron.left.forwardslash.chevron.right")) { _ in UIPasteboard.general.string = code })
        }
        items.append(UIAction(title: VL("选择文本"), image: UIImage(systemName: "selection.pin.in.out")) { [weak self] _ in
            guard let self, let tv = self.primaryTextView?() else { return }
            tv.activateInPlaceSelection(around: self.convert(loc, to: tv))
            self.coordinator?.didBeginTextSelection(in: tv)
        })
        if regen {
            items.append(UIAction(title: VL("重新生成回复"), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.coordinator?.regenerate(messageID: mid)
            })
        }
        if !isUser && !mid.isEmpty {
            items.append(UIAction(title: VL("报告不当内容"), image: UIImage(systemName: "flag"), attributes: .destructive) { [weak self] _ in
                let reportID = !canonID.isEmpty ? canonID : mid
                self?.coordinator?.reportMessage(messageID: reportID)
            })
        }
        return UIMenu(title: "", children: items)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation loc: CGPoint) -> UIContextMenuConfiguration? {
        guard !copyText.isEmpty else { return nil }
        pendingReplyFocus = false
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.buildContextMenu(at: loc)
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        let params = UIPreviewParameters(); params.backgroundColor = .clear
        let path = Self.musePath(in: bounds, isUser: isUser, position: spinePosition)
        params.visiblePath = path; params.shadowPath = path
        return UITargetedPreview(view: self, parameters: params)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        guard pendingReplyFocus else { return }
        pendingReplyFocus = false
        if let animator {
            animator.addCompletion { [weak self] in
                MainActor.assumeIsolated {
                    self?.coordinator?.requestComposerFocus()
                }
            }
        } else {
            coordinator?.requestComposerFocus()
        }
    }
}

// MARK: - iMessage-style Tucked Reply Quote Pill

@MainActor
private final class ReplyQuoteBubbleButton: UIControl {
    private let accentBar = UIView()
    private let iconView = UIImageView()
    private let senderLabel = UILabel()
    private let excerptLabel = UILabel()
    var onTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 15
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        clipsToBounds = true
        isAccessibilityElement = true
        accessibilityIdentifier = "assistant.replyQuote"
        accessibilityTraits = .button
        accessibilityHint = VL("点按跳转到原消息")
        addTarget(self, action: #selector(handleTap), for: .touchUpInside)

        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.layer.cornerRadius = 1.25
        accentBar.isUserInteractionEnabled = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = UIImage(
            systemName: "arrowshape.turn.up.left.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        )
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        iconView.isUserInteractionEnabled = false

        senderLabel.numberOfLines = 1
        senderLabel.isUserInteractionEnabled = false

        excerptLabel.numberOfLines = 2
        excerptLabel.lineBreakMode = .byTruncatingTail
        excerptLabel.isUserInteractionEnabled = false

        let headerRow = UIStackView(arrangedSubviews: [iconView, senderLabel])
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        headerRow.spacing = 4
        headerRow.isUserInteractionEnabled = false

        let textStack = UIStackView(arrangedSubviews: [headerRow, excerptLabel])
        textStack.axis = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.isUserInteractionEnabled = false

        addSubview(accentBar)
        addSubview(textStack)
        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            accentBar.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            accentBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9),
            accentBar.widthAnchor.constraint(equalToConstant: 2.5),

            textStack.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 8),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])

        applyColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.applyColors() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.72 : 1.0 }
    }

    func applyColors() {
        backgroundColor = NativeChatColors.assistantBubbleBg
        layer.borderColor = NativeChatColors.assistantBubbleRing.resolvedColor(with: traitCollection).cgColor
        accentBar.backgroundColor = NativeChatColors.muted.withAlphaComponent(0.45)
        iconView.tintColor = NativeChatColors.muted
        senderLabel.textColor = NativeChatColors.muted
        excerptLabel.textColor = NativeChatColors.ink.withAlphaComponent(0.76)
    }

    func configure(_ reply: ChatReplyReference, scale: CGFloat) {
        let sender = reply.senderDisplayName
        senderLabel.font = .systemFont(ofSize: 11.5 * scale, weight: .semibold)
        senderLabel.text = sender
        excerptLabel.font = .systemFont(ofSize: 13 * scale, weight: .regular)
        excerptLabel.text = reply.excerpt
        accessibilityLabel = "\(VL("回复")) \(sender)：\(reply.excerpt)"
        applyColors()
    }

    @objc private func handleTap() { onTap?() }
}

// MARK: - User Video Attachment Tile with Concentric Progress Ring & Resumable Retry

@MainActor
private final class NativeVideoAttachmentTileButton: UIControl {
    enum VisualState: Equatable {
        case uploading
        case failed
        case done
    }

    private let posterImageView = UIImageView()
    private let scrimView = UIView()
    private let centerHub = UIView()
    private let hubBlurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let hubTintView = UIView()
    private let ringContainer = UIView()
    private let trackLayer = CAShapeLayer()
    private let progressLayer = CAShapeLayer()
    private let percentLabel = UILabel()
    private let retryIcon = UIImageView()
    private let playIcon = UIImageView()
    private let durationLabel = UILabel()

    private var hubWidthConstraint: NSLayoutConstraint!
    private var hubHeightConstraint: NSLayoutConstraint!

    private var currentState: VisualState?
    private var pendingDoneTransition = false
    private var completionTask: Task<Void, Never>?
    private var loadedPreviewURL: String?
    private var reduceMotion = false

    var onCancel: (() -> Void)?
    var onRetry: (() -> Void)?
    var onPreview: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 16 / 255, green: 17 / 255, blue: 22 / 255, alpha: 1)
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = NativeChatColors.line.resolvedColor(with: traitCollection).cgColor
        clipsToBounds = true
        isAccessibilityElement = true
        accessibilityTraits = .button
        addTarget(self, action: #selector(handleTap), for: .touchUpInside)

        posterImageView.contentMode = .scaleAspectFill
        posterImageView.isUserInteractionEnabled = false
        addPinned(posterImageView)

        scrimView.backgroundColor = UIColor.black.withAlphaComponent(0.24)
        scrimView.isUserInteractionEnabled = false
        addPinned(scrimView)

        centerHub.translatesAutoresizingMaskIntoConstraints = false
        centerHub.isUserInteractionEnabled = false
        centerHub.clipsToBounds = true
        centerHub.layer.cornerRadius = 17
        centerHub.layer.borderWidth = 0.75
        centerHub.layer.borderColor = UIColor.white.withAlphaComponent(0.34).cgColor

        hubBlurView.isUserInteractionEnabled = false
        centerHub.addPinned(hubBlurView)

        hubTintView.backgroundColor = UIColor(red: 24 / 255, green: 24 / 255, blue: 28 / 255, alpha: 0.34)
        hubTintView.isUserInteractionEnabled = false
        centerHub.addPinned(hubTintView)

        ringContainer.translatesAutoresizingMaskIntoConstraints = false
        ringContainer.isUserInteractionEnabled = false
        ringContainer.alpha = 0

        let ringPath = UIBezierPath(
            arcCenter: CGPoint(x: 22, y: 22),
            radius: 15.5,
            startAngle: -.pi / 2,
            endAngle: 1.5 * .pi,
            clockwise: true
        ).cgPath

        trackLayer.path = ringPath
        trackLayer.fillColor = UIColor.clear.cgColor
        trackLayer.strokeColor = UIColor.white.withAlphaComponent(0.24).cgColor
        trackLayer.lineWidth = 2.35
        ringContainer.layer.addSublayer(trackLayer)

        progressLayer.path = ringPath
        progressLayer.fillColor = UIColor.clear.cgColor
        progressLayer.strokeColor = UIColor.white.cgColor
        progressLayer.lineWidth = 2.35
        progressLayer.lineCap = .round
        progressLayer.strokeStart = 0
        progressLayer.strokeEnd = 0
        ringContainer.layer.addSublayer(progressLayer)

        percentLabel.translatesAutoresizingMaskIntoConstraints = false
        percentLabel.isUserInteractionEnabled = false
        percentLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        percentLabel.textColor = .white
        percentLabel.textAlignment = .center
        percentLabel.layer.shadowColor = UIColor.black.cgColor
        percentLabel.layer.shadowOpacity = 0.35
        percentLabel.layer.shadowRadius = 1.5
        percentLabel.layer.shadowOffset = CGSize(width: 0, height: 1)
        percentLabel.alpha = 0
        ringContainer.addSubview(percentLabel)

        retryIcon.translatesAutoresizingMaskIntoConstraints = false
        retryIcon.isUserInteractionEnabled = false
        retryIcon.image = UIImage(
            systemName: "arrow.clockwise",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        )
        retryIcon.tintColor = .white
        retryIcon.alpha = 0

        playIcon.translatesAutoresizingMaskIntoConstraints = false
        playIcon.isUserInteractionEnabled = false
        playIcon.image = UIImage(
            systemName: "play.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        )
        playIcon.tintColor = .white
        playIcon.alpha = 1

        centerHub.addSubview(ringContainer)
        centerHub.addSubview(retryIcon)
        centerHub.addSubview(playIcon)
        addSubview(centerHub)

        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.isUserInteractionEnabled = false
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        durationLabel.textColor = UIColor.white.withAlphaComponent(0.95)
        durationLabel.layer.shadowColor = UIColor.black.cgColor
        durationLabel.layer.shadowOpacity = 0.72
        durationLabel.layer.shadowRadius = 2
        durationLabel.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(durationLabel)

        hubWidthConstraint = centerHub.widthAnchor.constraint(equalToConstant: 34)
        hubHeightConstraint = centerHub.heightAnchor.constraint(equalToConstant: 34)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 112),
            heightAnchor.constraint(equalToConstant: 112),
            centerHub.centerXAnchor.constraint(equalTo: centerXAnchor),
            centerHub.centerYAnchor.constraint(equalTo: centerYAnchor),
            hubWidthConstraint,
            hubHeightConstraint,
            ringContainer.centerXAnchor.constraint(equalTo: centerHub.centerXAnchor),
            ringContainer.centerYAnchor.constraint(equalTo: centerHub.centerYAnchor),
            ringContainer.widthAnchor.constraint(equalToConstant: 44),
            ringContainer.heightAnchor.constraint(equalToConstant: 44),
            percentLabel.centerXAnchor.constraint(equalTo: ringContainer.centerXAnchor),
            percentLabel.centerYAnchor.constraint(equalTo: ringContainer.centerYAnchor),
            retryIcon.centerXAnchor.constraint(equalTo: centerHub.centerXAnchor),
            retryIcon.centerYAnchor.constraint(equalTo: centerHub.centerYAnchor),
            playIcon.centerXAnchor.constraint(equalTo: centerHub.centerXAnchor, constant: 1),
            playIcon.centerYAnchor.constraint(equalTo: centerHub.centerYAnchor),
            durationLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            durationLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.layer.borderColor = NativeChatColors.line.resolvedColor(with: self.traitCollection).cgColor
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet {
            guard !reduceMotion else { transform = .identity; return }
            UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.975, y: 0.975) : .identity
            }
        }
    }

    private func cancelCompletionTransition() {
        completionTask?.cancel()
        completionTask = nil
        pendingDoneTransition = false
    }

    func resetForReuse() {
        cancelCompletionTransition()
        currentState = nil
        loadedPreviewURL = nil
        reduceMotion = false
        posterImageView.image = nil
        durationLabel.text = nil
        durationLabel.isHidden = true
        percentLabel.text = nil
        percentLabel.alpha = 0
        ringContainer.alpha = 0
        retryIcon.alpha = 0
        playIcon.alpha = 1
        setStrokeEnd(0, animated: false)
        centerHub.layer.removeAllAnimations()
        layer.removeAllAnimations()
        transform = .identity
        onCancel = nil
        onRetry = nil
        onPreview = nil
    }

    func configure(item: NativeChatItem.AttachmentItem, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        if let url = item.previewDataURL, loadedPreviewURL != url {
            loadedPreviewURL = url
            posterImageView.image = DataURLImageCache.image(for: url)
        } else if item.previewDataURL == nil, posterImageView.image == nil {
            loadedPreviewURL = nil
        }
        durationLabel.text = item.duration
        durationLabel.isHidden = (item.duration?.isEmpty != false)

        let nextState: VisualState = switch item.uploadState {
        case "uploading": .uploading
        case "failed": .failed
        default: .done
        }
        let rawProgress = max(0, min(1, item.uploadProgress ?? 0))
        let pct = Int((rawProgress * 100).rounded())

        let wasInitial = currentState == nil
        let previous = currentState

        switch nextState {
        case .uploading:
            cancelCompletionTransition()
            currentState = .uploading
            let visualArc = max(0.04, rawProgress)
            percentLabel.text = "\(pct)%"
            accessibilityLabel = String(localized: "视频上传中，\(pct)%，轻点可取消", bundle: AppLanguage.resourceBundle)
            applyHubVisual(state: .uploading, animated: !wasInitial && !reduceMotion)
            setStrokeEnd(CGFloat(visualArc), animated: !wasInitial && previous == .uploading && !reduceMotion)

        case .failed:
            cancelCompletionTransition()
            currentState = .failed
            let visualArc = rawProgress > 0 ? max(0.04, rawProgress) : 0
            accessibilityLabel = VL("上传中断，轻点重试")
            applyHubVisual(state: .failed, animated: !wasInitial && !reduceMotion)
            setStrokeEnd(CGFloat(visualArc), animated: false)

        case .done:
            accessibilityLabel = "\(VL("播放视频")) \(item.title)"
            if previous == .uploading, !wasInitial, !reduceMotion {
                guard !pendingDoneTransition else { return }
                pendingDoneTransition = true
                percentLabel.text = "100%"
                setStrokeEnd(1.0, animated: true)
                completionTask?.cancel()
                completionTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                    guard let self, self.pendingDoneTransition else { return }
                    self.pendingDoneTransition = false
                    self.currentState = .done
                    self.applyHubVisual(state: .done, animated: true)
                }
            } else {
                cancelCompletionTransition()
                currentState = .done
                applyHubVisual(state: .done, animated: !wasInitial && !reduceMotion)
            }
        }
    }

    private func setStrokeEnd(_ target: CGFloat, animated: Bool) {
        let clamped = max(0, min(1, target))
        let current = progressLayer.presentation()?.strokeEnd ?? progressLayer.strokeEnd
        if animated, abs(current - clamped) > 0.001 {
            let anim = CABasicAnimation(keyPath: "strokeEnd")
            anim.fromValue = current
            anim.toValue = clamped
            anim.duration = 0.14
            anim.timingFunction = CAMediaTimingFunction(name: .linear)
            progressLayer.strokeEnd = clamped
            progressLayer.add(anim, forKey: "strokeEnd")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressLayer.removeAnimation(forKey: "strokeEnd")
            progressLayer.strokeEnd = clamped
            CATransaction.commit()
        }
    }

    private func applyHubVisual(state: VisualState, animated: Bool) {
        let targetSize: CGFloat = (state == .done) ? 34 : 44
        let targetRadius: CGFloat = targetSize / 2
        let borderColor: CGColor = (state == .done)
            ? UIColor.white.withAlphaComponent(0.34).cgColor
            : UIColor.clear.cgColor
        let trackColor: CGColor = (state == .failed)
            ? UIColor.white.withAlphaComponent(0.16).cgColor
            : UIColor.white.withAlphaComponent(0.24).cgColor
        let arcColor: CGColor = (state == .failed)
            ? UIColor.white.withAlphaComponent(0.42).cgColor
            : UIColor.white.cgColor
        let scrimAlpha: CGFloat = (state == .done) ? 0.24 : 0.38
        let hubTintAlpha: CGFloat = (state == .done) ? 0.32 : 0.42

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.20)
        trackLayer.strokeColor = trackColor
        progressLayer.strokeColor = arcColor
        centerHub.layer.borderColor = borderColor
        CATransaction.commit()

        let changes = {
            self.hubWidthConstraint.constant = targetSize
            self.hubHeightConstraint.constant = targetSize
            self.centerHub.layer.cornerRadius = targetRadius
            self.scrimView.backgroundColor = UIColor.black.withAlphaComponent(scrimAlpha)
            self.hubTintView.backgroundColor = UIColor(red: 20 / 255, green: 20 / 255, blue: 24 / 255, alpha: hubTintAlpha)

            self.ringContainer.alpha = (state == .done) ? 0 : 1
            self.ringContainer.transform = (state == .done) ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
            self.percentLabel.alpha = (state == .uploading) ? 1 : 0
            self.retryIcon.alpha = (state == .failed) ? 1 : 0
            self.retryIcon.transform = (state == .failed) ? .identity : CGAffineTransform(scaleX: 0.84, y: 0.84)
            self.playIcon.alpha = (state == .done) ? 1 : 0
            self.playIcon.transform = (state == .done) ? .identity : CGAffineTransform(scaleX: 0.76, y: 0.76)
            self.layoutIfNeeded()
        }

        if animated {
            UIView.animate(withDuration: 0.24, delay: 0, options: [.beginFromCurrentState, .curveEaseOut], animations: changes)
        } else {
            changes()
        }
    }

    @objc private func handleTap() {
        if pendingDoneTransition {
            onPreview?()
            return
        }
        switch currentState {
        case .uploading:
            onCancel?()
        case .failed:
            onRetry?()
        case .done, nil:
            onPreview?()
        }
    }
}

// MARK: - Unified Hot-Path Bubble Cell (User + Assistant, pure UIKit)

@MainActor
final class NativeBubbleCell: UICollectionViewCell {
    static let reuseID = "NativeBubbleCell"
    private let outer = UIStackView(), replyQuoteButton = ReplyQuoteBubbleButton(), attachmentsRow = UIStackView(), bubble = MuseBubbleView(), contentStack = UIStackView()
    private let metaRow = UIStackView(), metaLabel = UILabel(), retryBtn = UIButton(type: .system), tapbackBtn = UIButton(type: .system)
    private var leadingC: NSLayoutConstraint!, trailingC: NSLayoutConstraint!, bottomC: NSLayoutConstraint!
    private var primaryText: SelectableChatTextView?, codeBlocks: [(view: UIView, code: String)] = []
    private var retryUUID: UUID?, reactionMessageID: String?, lastReaction: String?, replyTargetMessageID: String?
    private var renderedUserAttachmentKeys: [String] = []
    private weak var coordinator: NativeChatCoordinator?

    override init(frame: CGRect) {
        super.init(frame: frame)
        outer.axis = .vertical; outer.spacing = 6; outer.translatesAutoresizingMaskIntoConstraints = false
        replyQuoteButton.isHidden = true
        replyQuoteButton.onTap = { [weak self] in
            guard let self, let targetID = self.replyTargetMessageID else { return }
            self.coordinator?.scrollToQuotedMessage(id: targetID)
        }
        attachmentsRow.axis = .horizontal; attachmentsRow.spacing = 8; attachmentsRow.alignment = .center
        contentStack.axis = .vertical; contentStack.spacing = 8
        bubble.addPinned(contentStack, insets: UIEdgeInsets(top: 10.5, left: 16, bottom: 10.5, right: 16))
        bubble.primaryTextView = { [weak self] in self?.primaryText }
        bubble.codeTextAtPoint = { [weak self] pt in self?.codeBlocks.first(where: { $0.view.convert($0.view.bounds, to: self?.bubble).contains(pt) })?.code }

        metaLabel.numberOfLines = 0
        retryBtn.addTarget(self, action: #selector(didTapRetry), for: .touchUpInside)
        metaRow.axis = .horizontal; metaRow.spacing = 8; metaRow.alignment = .center
        [metaLabel, retryBtn].forEach(metaRow.addArrangedSubview)
        [replyQuoteButton, attachmentsRow, bubble, metaRow].forEach(outer.addArrangedSubview)
        outer.setCustomSpacing(4, after: replyQuoteButton)

        tapbackBtn.layer.cornerRadius = 13; tapbackBtn.layer.borderWidth = 0.5; tapbackBtn.isHidden = true
        tapbackBtn.translatesAutoresizingMaskIntoConstraints = false
        tapbackBtn.addTarget(self, action: #selector(didTapReaction), for: .touchUpInside)

        contentView.addSubview(outer); contentView.addSubview(tapbackBtn)
        leadingC = outer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20)
        trailingC = outer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20)
        bottomC = outer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16)
        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2), bottomC,
            replyQuoteButton.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.78),
            replyQuoteButton.widthAnchor.constraint(lessThanOrEqualToConstant: 500),
            bubble.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.86),
            bubble.widthAnchor.constraint(lessThanOrEqualToConstant: 620),
            tapbackBtn.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: 6),
            tapbackBtn.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: 8),
            tapbackBtn.widthAnchor.constraint(equalToConstant: 26), tapbackBtn.heightAnchor.constraint(equalToConstant: 26)
        ])
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.refreshDynamicBorders() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func prepareForReuse() {
        super.prepareForReuse()
        primaryText?.deactivateInPlaceSelection()
        replyTargetMessageID = nil
        renderedUserAttachmentKeys = []
        attachmentsRow.arrangedSubviews.forEach {
            ($0 as? NativeVideoAttachmentTileButton)?.resetForReuse()
            $0.removeFromSuperview()
        }
        bubble.canReply = false
        bubble.canonicalMessageID = ""
        bubble.resetHighlightState()
    }

    func flashQuoteHighlight(reduceMotion: Bool) {
        bubble.flashQuoteHighlight(reduceMotion: reduceMotion)
    }

    private func refreshDynamicBorders() {
        tapbackBtn.layer.borderColor = NativeChatColors.lineStrong.resolvedColor(with: traitCollection).cgColor
        let lineColor = NativeChatColors.line.resolvedColor(with: traitCollection).cgColor
        attachmentsRow.arrangedSubviews.forEach { $0.layer.borderColor = lineColor }
        codeBlocks.forEach { $0.view.layer.borderColor = lineColor }
    }

    private func setAlignment(user: Bool) {
        outer.alignment = user ? .trailing : .leading
        if user {
            leadingC.isActive = false
            trailingC.isActive = true
        } else {
            trailingC.isActive = false
            leadingC.isActive = true
        }
        bubble.isUser = user
    }

    func configureUser(_ row: NativeChatItem.UserTurnRow, scale: CGFloat, coordinator: NativeChatCoordinator) {
        self.coordinator = coordinator; setAlignment(user: true)
        retryUUID = UUID(uuidString: row.turnID); reactionMessageID = nil; lastReaction = nil; tapbackBtn.isHidden = true
        bottomC.constant = row.continuesToNext ? -4 : -16

        if let reply = row.replyTo, reply.isValid {
            replyTargetMessageID = reply.messageID
            replyQuoteButton.configure(reply, scale: scale)
            replyQuoteButton.isHidden = false
        } else {
            replyTargetMessageID = nil
            replyQuoteButton.isHidden = true
        }

        let nextKeys = row.attachments.map {
            let keyID = $0.attachmentID?.uuidString ?? $0.id
            if $0.cardKind == "video" { return "\(keyID)|video" }
            return "\(keyID)|\($0.cardKind)|\($0.name)|\($0.duration ?? "")|\($0.previewDataURL?.count ?? 0)"
        }
        attachmentsRow.isHidden = row.attachments.isEmpty
        if nextKeys == renderedUserAttachmentKeys, attachmentsRow.arrangedSubviews.count == row.attachments.count {
            for (view, item) in zip(attachmentsRow.arrangedSubviews, row.attachments) {
                if let videoTile = view as? NativeVideoAttachmentTileButton {
                    bindVideoTileActions(videoTile, item: item)
                    videoTile.configure(item: item, reduceMotion: coordinator.reduceMotion)
                }
            }
        } else {
            attachmentsRow.arrangedSubviews.forEach {
                ($0 as? NativeVideoAttachmentTileButton)?.resetForReuse()
                $0.removeFromSuperview()
            }
            renderedUserAttachmentKeys = nextKeys
            for item in row.attachments {
                attachmentsRow.addArrangedSubview(makeUserTile(item, reduceMotion: coordinator.reduceMotion))
            }
        }

        bubble.isHidden = row.text.isEmpty
        if !row.text.isEmpty {
            bubble.spinePosition = row.spinePosition; bubble.messageID = row.messageID; bubble.canonicalMessageID = row.canonicalMessageID; bubble.copyText = row.text
            bubble.canFeedback = false; bubble.canRegenerate = false; bubble.canReply = row.canReply
            bubble.currentReaction = nil; bubble.coordinator = coordinator
            setSingleRichText(NativeChatMarkdown.userAttributedText(row.text, scale: scale), coordinator: coordinator)
        }
        let failed = row.delivery == "failed"
        metaRow.isHidden = !(row.showReceipt || failed); retryBtn.isHidden = !failed
        if failed {
            metaLabel.text = row.deliveryError ?? VL("发送失败"); metaLabel.font = .systemFont(ofSize: 13 * scale); metaLabel.textColor = NativeChatColors.failure
            retryBtn.setTitle(row.deliveryAction ?? VL("重试"), for: .normal); retryBtn.titleLabel?.font = .systemFont(ofSize: 13 * scale, weight: .medium); retryBtn.tintColor = NativeChatColors.failure
        } else if row.showReceipt {
            metaLabel.text = row.delivery == "read" ? VL("已读") : VL("已送达"); metaLabel.font = .systemFont(ofSize: 11.5 * scale); metaLabel.textColor = NativeChatColors.muted
        }
    }

    func configureAssistant(_ row: NativeChatItem.AssistantBubbleRow, scale: CGFloat, coordinator: NativeChatCoordinator) {
        let prevReaction = reactionMessageID == row.messageID ? lastReaction : nil
        self.coordinator = coordinator; setAlignment(user: false)
        retryUUID = nil; replyTargetMessageID = nil; replyQuoteButton.isHidden = true
        if !attachmentsRow.arrangedSubviews.isEmpty {
            attachmentsRow.arrangedSubviews.forEach {
                ($0 as? NativeVideoAttachmentTileButton)?.resetForReuse()
                $0.removeFromSuperview()
            }
        }
        renderedUserAttachmentKeys = []
        attachmentsRow.isHidden = true; metaRow.isHidden = true; bubble.isHidden = false
        reactionMessageID = row.canFeedback ? row.messageID : nil; lastReaction = row.reaction
        bubble.spinePosition = row.spinePosition; bubble.messageID = row.messageID; bubble.canonicalMessageID = row.canonicalMessageID; bubble.copyText = row.markdown
        bubble.canFeedback = row.canFeedback; bubble.canRegenerate = row.canRegenerate
        bubble.canReply = row.canReply
        bubble.currentReaction = row.reaction; bubble.coordinator = coordinator
        bottomC.constant = row.reaction != nil ? -20 : (row.continuesToNext ? -4 : -16)

        let blocks = NativeChatMarkdown.blocks(for: row.markdown, streaming: row.streaming, scale: scale)
        if blocks.count == 1, case .richText(let attr) = blocks[0] {
            setSingleRichText(attr, coordinator: coordinator)
        } else {
            contentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }; primaryText = nil; codeBlocks = []
            for block in blocks {
                switch block {
                case .richText(let attr):
                    let tv = SelectableChatTextView(); tv.attributedText = attr; tv.onOpenURL = { [weak coordinator] in coordinator?.openURL($0) }
                    if primaryText == nil { primaryText = tv }; contentStack.addArrangedSubview(tv)
                case .codeBlock(let lang, let code):
                    let cb = makeCodeBlock(language: lang, code: code, scale: scale); codeBlocks.append((cb, code)); contentStack.addArrangedSubview(cb)
                case .table(let headers, let rows): contentStack.addArrangedSubview(makeTable(headers: headers, rows: rows))
                case .mathBlock(let text): contentStack.addArrangedSubview(makeMathScroll(text, scale: scale))
                case .choiceCard: break
                }
            }
        }
        if let r = row.reaction {
            tapbackBtn.isHidden = false; tapbackBtn.backgroundColor = NativeChatColors.tapbackBg
            tapbackBtn.layer.borderColor = NativeChatColors.lineStrong.resolvedColor(with: traitCollection).cgColor
            tapbackBtn.tintColor = NativeChatColors.reactionTint(r)
            let sym = switch r { case "heart": "heart.fill"; case "thumbs_down": "hand.thumbsdown.fill"; case "spark": "sparkles"; case "smile": "face.smiling.fill"; default: "hand.thumbsup.fill" }
            tapbackBtn.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)), for: .normal)
            if prevReaction != r {
                tapbackBtn.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
                UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.65, initialSpringVelocity: 0.4) { self.tapbackBtn.transform = .identity }
            }
        } else { tapbackBtn.isHidden = true }
    }

    private func setSingleRichText(_ attr: NSAttributedString, coordinator: NativeChatCoordinator) {
        if contentStack.arrangedSubviews.count == 1, let tv = contentStack.arrangedSubviews[0] as? SelectableChatTextView {
            tv.attributedText = attr; tv.onOpenURL = { [weak coordinator] in coordinator?.openURL($0) }; primaryText = tv; codeBlocks = []; return
        }
        contentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let tv = SelectableChatTextView(); tv.attributedText = attr; tv.onOpenURL = { [weak coordinator] in coordinator?.openURL($0) }
        primaryText = tv; codeBlocks = []; contentStack.addArrangedSubview(tv)
    }

    private func bindVideoTileActions(_ tile: NativeVideoAttachmentTileButton, item: NativeChatItem.AttachmentItem) {
        let attachmentID = item.attachmentID
        let turnID = retryUUID
        tile.onCancel = { [weak self] in
            if let id = attachmentID { self?.coordinator?.cancelAttachmentUpload(id: id) }
        }
        tile.onRetry = { [weak self] in
            if let tid = turnID { self?.coordinator?.retryMessage(turnID: tid) }
        }
        tile.onPreview = { [weak self] in
            if let id = attachmentID { self?.coordinator?.performAttachmentAction(id: id, action: .preview) }
        }
    }

    private func makeUserTile(_ item: NativeChatItem.AttachmentItem, reduceMotion: Bool) -> UIView {
        if item.cardKind == "video" {
            let tile = NativeVideoAttachmentTileButton()
            bindVideoTileActions(tile, item: item)
            tile.configure(item: item, reduceMotion: reduceMotion)
            return tile
        }
        let btn = UIButton(type: .custom)
        btn.backgroundColor = NativeChatColors.elevated; btn.layer.cornerRadius = 14; btn.layer.cornerCurve = .continuous
        btn.layer.borderWidth = 0.5; btn.layer.borderColor = NativeChatColors.line.resolvedColor(with: traitCollection).cgColor; btn.clipsToBounds = true
        NSLayoutConstraint.activate([btn.widthAnchor.constraint(equalToConstant: 112), btn.heightAnchor.constraint(equalToConstant: 112)])
        if let id = item.attachmentID { btn.addAction(UIAction { [weak self] _ in self?.coordinator?.performAttachmentAction(id: id, action: .preview) }, for: .touchUpInside) }
        if item.kind == "image", let url = item.previewDataURL, let img = DataURLImageCache.image(for: url) {
            let iv = UIImageView(image: img); iv.contentMode = .scaleAspectFill; iv.isUserInteractionEnabled = false; btn.addPinned(iv)
        } else {
            let name = UILabel(); name.text = item.name; name.numberOfLines = 3; name.font = .systemFont(ofSize: 12.5); name.textColor = NativeChatColors.ink
            let meta = UILabel(); meta.text = [item.format, item.size].filter { !$0.isEmpty }.joined(separator: " · "); meta.font = .systemFont(ofSize: 10.5, weight: .medium); meta.textColor = NativeChatColors.muted
            let st = UIStackView(arrangedSubviews: [name, UIView(), meta]); st.axis = .vertical; st.spacing = 4; st.isUserInteractionEnabled = false
            btn.addPinned(st, insets: UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10))
        }
        return btn
    }

    private func makeCodeBlock(language: String, code: String, scale: CGFloat) -> UIView {
        let box = UIView()
        box.backgroundColor = NativeChatColors.codeBg; box.layer.cornerRadius = 12; box.layer.cornerCurve = .continuous
        box.layer.borderWidth = 0.5; box.layer.borderColor = NativeChatColors.line.resolvedColor(with: traitCollection).cgColor; box.clipsToBounds = true
        let langLbl = UILabel(); langLbl.text = language; langLbl.font = .systemFont(ofSize: 11.5 * scale, weight: .medium); langLbl.textColor = NativeChatColors.muted
        let copyBtn = UIButton(type: .system)
        copyBtn.setImage(UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)), for: .normal)
        copyBtn.tintColor = NativeChatColors.muted; copyBtn.accessibilityLabel = VL("拷贝代码")
        copyBtn.addAction(UIAction { _ in
            UIPasteboard.general.string = code
            copyBtn.setImage(UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)), for: .normal)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copyBtn.setImage(UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)), for: .normal) }
        }, for: .touchUpInside)
        let head = UIStackView(arrangedSubviews: [langLbl, UIView(), copyBtn]); head.axis = .horizontal; head.alignment = .center
        let sc = makeHorizontalScroll()
        let lbl = UILabel(); lbl.numberOfLines = 0; lbl.text = code; lbl.font = .monospacedSystemFont(ofSize: 13.5 * scale, weight: .regular); lbl.textColor = NativeChatColors.ink
        sc.addSubview(lbl); lbl.translatesAutoresizingMaskIntoConstraints = false
        let wrap = UIStackView(arrangedSubviews: [head, sc]); wrap.axis = .vertical; wrap.spacing = 4
        box.addPinned(wrap, insets: UIEdgeInsets(top: 6, left: 12, bottom: 10, right: 10))
        let hC = sc.heightAnchor.constraint(equalTo: lbl.heightAnchor, constant: 6); hC.priority = .defaultHigh
        NSLayoutConstraint.activate([
            copyBtn.widthAnchor.constraint(equalToConstant: 28), copyBtn.heightAnchor.constraint(equalToConstant: 28), hC,
            lbl.topAnchor.constraint(equalTo: sc.contentLayoutGuide.topAnchor, constant: 2), lbl.bottomAnchor.constraint(equalTo: sc.contentLayoutGuide.bottomAnchor, constant: -4),
            lbl.leadingAnchor.constraint(equalTo: sc.contentLayoutGuide.leadingAnchor), lbl.trailingAnchor.constraint(equalTo: sc.contentLayoutGuide.trailingAnchor)
        ])
        return box
    }

    private func makeTable(headers: [NSAttributedString], rows: [[NSAttributedString]]) -> UIView {
        let sc = makeHorizontalScroll()
        let grid = UIStackView(); grid.axis = .vertical; grid.translatesAutoresizingMaskIntoConstraints = false; sc.addSubview(grid)
        let cols = max(headers.count, rows.map(\.count).max() ?? 0)
        var widths = Array(repeating: CGFloat(64), count: cols)
        func w(_ a: NSAttributedString) -> CGFloat { min(220, max(56, ceil(a.boundingRect(with: CGSize(width: 220, height: CGFloat.greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).width) + 4)) }
        for (c, h) in headers.enumerated() where c < cols { widths[c] = max(widths[c], w(h)) }
        for r in rows { for (c, cell) in r.enumerated() where c < cols { widths[c] = max(widths[c], w(cell)) } }
        if !headers.isEmpty { grid.addArrangedSubview(makeTableRow(headers, widths: widths, divider: NativeChatColors.lineStrong, dividerHeight: 1)) }
        for (i, r) in rows.enumerated() { grid.addArrangedSubview(makeTableRow(r, widths: widths, divider: i == rows.count - 1 ? nil : NativeChatColors.line, dividerHeight: 0.5)) }
        NSLayoutConstraint.activate([
            sc.heightAnchor.constraint(equalTo: grid.heightAnchor),
            grid.topAnchor.constraint(equalTo: sc.contentLayoutGuide.topAnchor), grid.bottomAnchor.constraint(equalTo: sc.contentLayoutGuide.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: sc.contentLayoutGuide.leadingAnchor), grid.trailingAnchor.constraint(equalTo: sc.contentLayoutGuide.trailingAnchor)
        ])
        return sc
    }

    private func makeTableRow(_ cells: [NSAttributedString], widths: [CGFloat], divider: UIColor?, dividerHeight: CGFloat) -> UIView {
        let row = UIView()
        var labels: [UIView] = []
        labels.reserveCapacity(widths.count)
        for (c, width) in widths.enumerated() {
            let l = UILabel(); l.numberOfLines = 0; l.attributedText = c < cells.count ? cells[c] : NSAttributedString()
            l.widthAnchor.constraint(equalToConstant: width).isActive = true
            labels.append(l)
        }
        let rs = UIStackView(arrangedSubviews: labels)
        rs.axis = .horizontal; rs.spacing = 12; rs.alignment = .top
        row.addPinned(rs, insets: UIEdgeInsets(top: 7, left: 0, bottom: 7, right: 0))
        if let divider {
            let d = UIView(); d.backgroundColor = divider; d.translatesAutoresizingMaskIntoConstraints = false; row.addSubview(d)
            NSLayoutConstraint.activate([d.leadingAnchor.constraint(equalTo: row.leadingAnchor), d.trailingAnchor.constraint(equalTo: row.trailingAnchor), d.bottomAnchor.constraint(equalTo: row.bottomAnchor), d.heightAnchor.constraint(equalToConstant: dividerHeight)])
        }
        return row
    }

    private func makeMathScroll(_ text: String, scale: CGFloat) -> UIView {
        let sc = makeHorizontalScroll()
        let lbl = UILabel(); lbl.text = text; lbl.font = .monospacedSystemFont(ofSize: 15 * scale, weight: .regular); lbl.textColor = NativeChatColors.ink
        lbl.translatesAutoresizingMaskIntoConstraints = false; sc.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.topAnchor.constraint(equalTo: sc.contentLayoutGuide.topAnchor, constant: 6), lbl.bottomAnchor.constraint(equalTo: sc.contentLayoutGuide.bottomAnchor, constant: -6),
            lbl.leadingAnchor.constraint(equalTo: sc.contentLayoutGuide.leadingAnchor, constant: 4), lbl.trailingAnchor.constraint(equalTo: sc.contentLayoutGuide.trailingAnchor, constant: -4),
            sc.heightAnchor.constraint(equalTo: lbl.heightAnchor, constant: 12)
        ])
        return sc
    }

    private func makeHorizontalScroll() -> UIScrollView {
        let sc = UIScrollView(); sc.showsVerticalScrollIndicator = false; sc.alwaysBounceVertical = false
        sc.bouncesZoom = false; sc.pinchGestureRecognizer?.isEnabled = false
        return sc
    }

    @objc private func didTapRetry() { if let id = retryUUID { coordinator?.retryMessage(turnID: id) } }
    @objc private func didTapReaction() { if let mid = reactionMessageID { coordinator?.setFeedback(messageID: mid, reaction: nil) } }
}

// MARK: - Declarative SwiftUI Rows (via UIHostingConfiguration)

@MainActor
enum NativeHostedRows {
    static func configuration(for item: NativeChatItem, scale: CGFloat, reduceMotion: Bool, active: Bool, coordinator: NativeChatCoordinator) -> UIContentConfiguration? {
        switch item {
        case .historyLoader(let loading, let error):
            return UIHostingConfiguration {
                HStack {
                    if loading { ProgressView().controlSize(.small) }
                    else {
                        Button(error != nil ? VL("加载更早消息失败 · 点击重试") : VL("加载更早消息")) { coordinator.loadOlder() }
                            .font(.system(size: 13 * scale)).foregroundStyle(error != nil ? MoMoPalette.ink : MoMoPalette.muted)
                    }
                }.frame(maxWidth: .infinity, minHeight: 36)
            }.margins(.all, 0)

        case .timestamp(_, let text, let isFirst):
            return UIHostingConfiguration {
                Text(text).font(.system(size: 12 * scale).monospacedDigit()).foregroundStyle(MoMoPalette.muted)
                    .frame(maxWidth: .infinity).padding(.top, isFirst ? 2 : 12).padding(.bottom, 8)
            }.margins(.all, 0)

        case .systemNotice(_, _, let text):
            return UIHostingConfiguration {
                HStack(alignment: .top, spacing: 10) {
                    Rectangle().fill(Color(NativeChatColors.lineStrong)).frame(width: 2)
                    Text(text).font(.system(size: 13 * scale)).foregroundStyle(MoMoPalette.muted)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 8)
            }.margins(.all, 0)

        case .assistantProcess(let row):
            return UIHostingConfiguration {
                NativeProcessRowView(row: row, scale: scale, uiState: coordinator.uiState,
                                     onOpenAction: { coordinator.openSystemAction(id: $0) })
            }.margins(.all, 0)

        case .assistantAttachment(let row):
            return UIHostingConfiguration {
                NativeAttachmentCardRowView(
                    row: row,
                    scale: scale,
                    spaceStore: coordinator.spaceStore,
                    onOpenSpace: { coordinator.openSpace() },
                    onAction: { id, action in coordinator.performAttachmentAction(id: id, action: action) }
                )
            }.margins(.all, 0)

        case .workRef(let row):
            return UIHostingConfiguration {
                NativeWorkRefRowView(row: row, scale: scale) { workID in coordinator.openWorkDetail(workID) }
            }.margins(.all, 0)

        case .choiceCard(let row):
            return UIHostingConfiguration {
                NativeChoiceCardRowView(row: row, scale: scale, uiState: coordinator.uiState,
                                        onSubmitDecision: { coordinator.submitChoiceDecision($0) },
                                        onQuickReply: { coordinator.sendQuickReply($0) })
            }.margins(.all, 0)

        case .typing(let row):
            return UIHostingConfiguration {
                NativeTypingRowView(row: row, scale: scale, animate: row.waiting && active && !reduceMotion)
            }.margins(.all, 0)

        default: return nil
        }
    }
}

private func museSpineShape(_ position: NativeBubblePosition) -> UnevenRoundedRectangle {
    let (tl, tr, br, bl) = MuseBubbleView.museRadii(isUser: false, position: position)
    return UnevenRoundedRectangle(cornerRadii: .init(topLeading: tl, bottomLeading: bl, bottomTrailing: br, topTrailing: tr), style: .continuous)
}

// MARK: - Muse File Transfer Cards (HTML Live Window, Photo, Video, Markdown/Doc, Generating)

private struct NativeAttachmentCardRowView: View {
    let row: NativeChatItem.AssistantAttachmentRow
    let scale: CGFloat
    var spaceStore: SpaceStore? = nil
    var onOpenSpace: (() -> Void)? = nil
    let onAction: (UUID, ChatAttachmentAction) -> Void

    private var item: NativeChatItem.AttachmentItem { row.item }

    @ViewBuilder
    private func spaceMenuItems(attachmentID: UUID) -> some View {
        if let spaceStore {
            let starID = SpaceItem.attachmentItemID(for: attachmentID)
            let starred = spaceStore.isStarred(starID)
            Button {
                Task { await spaceStore.toggleStar(itemID: starID, title: item.title) }
            } label: {
                Label(VL(starred ? "取消收藏" : "收藏"), systemImage: starred ? "bookmark.fill" : "bookmark")
            }
            if let onOpenSpace {
                Button(action: onOpenSpace) {
                    Label(VL("去 Space 查看"), systemImage: "square.grid.2x2")
                }
            }
        }
    }
    private var shape: UnevenRoundedRectangle { museSpineShape(row.spinePosition) }

    var body: some View {
        Group {
            switch item.cardKind {
            case "generating": generatingCard
            case "image": photoCard
            case "video": videoCard
            case "html", "story": htmlLiveCard
            default: documentCard
            }
        }
        .clipShape(shape)
        .overlay(shape.stroke(MoMoPalette.line, lineWidth: 0.5))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.top, 2).padding(.bottom, row.continuesToNext ? 2 : 14)
    }

    private func clampedRatio(_ fallback: CGFloat) -> CGFloat {
        guard let r = item.aspectRatio, r.isFinite, r > 0 else { return fallback }
        return CGFloat(min(1.85, max(0.62, r)))
    }

    private var photoCard: some View {
        let h = min(340, max(140, (276 / clampedRatio(4.0 / 3.0)).rounded()))
        return Button { if let id = item.attachmentID { onAction(id, .preview) } } label: {
            Group {
                if let url = item.previewDataURL, let img = DataURLImageCache.image(for: url) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "photo").font(.system(size: 22))
                        Text(item.title).font(.system(size: 12.5 * scale, weight: .medium))
                    }.foregroundStyle(MoMoPalette.muted)
                }
            }.frame(width: 276, height: h).background(MoMoPalette.surface)
        }.buttonStyle(.plain)
            .contextMenu {
                if let id = item.attachmentID {
                    Button { onAction(id, .preview) } label: { Label(VL("全屏预览"), systemImage: "arrow.up.left.and.arrow.down.right") }
                    spaceMenuItems(attachmentID: id)
                    Button { onAction(id, .export) } label: { Label(VL("分享 / 导出"), systemImage: "square.and.arrow.up") }
                }
            }
            .accessibilityIdentifier("assistant.card.image").accessibilityLabel(VL("预览\(item.name)"))
    }

    private var videoCard: some View {
        let h = min(300, max(160, (296 / clampedRatio(1.6)).rounded()))
        return Button { if let id = item.attachmentID { onAction(id, .preview) } } label: {
            Group {
                if let url = item.previewDataURL, let img = DataURLImageCache.image(for: url) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    LinearGradient(colors: [Color(red: 36/255, green: 46/255, blue: 78/255), Color(red: 14/255, green: 16/255, blue: 23/255)], startPoint: .topLeading, endPoint: .bottomTrailing)
                }
            }
            .frame(width: 296, height: h)
            .clipped()
            .background(Color(red: 16/255, green: 17/255, blue: 22/255))
            .overlay {
                LinearGradient(colors: [.clear, .black.opacity(0.44)], startPoint: .center, endPoint: .bottom)
            }
            .overlay {
                Image(systemName: "play.fill").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white).offset(x: 1.5)
                    .frame(width: 50, height: 50).background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.34), lineWidth: 0.75))
            }
            .overlay(alignment: .bottomTrailing) {
                if let dur = item.duration, !dur.isEmpty {
                    Text(dur).font(.system(size: 13 * scale, weight: .semibold).monospacedDigit()).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.65), radius: 3, y: 1)
                        .padding(.trailing, 11).padding(.bottom, 9)
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let id = item.attachmentID {
                Button { onAction(id, .preview) } label: { Label(VL("播放视频"), systemImage: "play.fill") }
                spaceMenuItems(attachmentID: id)
                Button { onAction(id, .export) } label: { Label(VL("分享 / 导出"), systemImage: "square.and.arrow.up") }
            }
        }
        .accessibilityIdentifier("assistant.card.video").accessibilityLabel("\(VL("播放视频")) \(item.title)")
    }

    private var htmlLiveCard: some View {
        let stageBg = Color(NativeChatColors.stageFrame)
        return VStack(spacing: 0) {
            Button { if let id = item.attachmentID { onAction(id, .preview) } } label: {
                ZStack(alignment: .bottom) {
                    if let url = item.previewDataURL, let img = DataURLImageCache.image(for: url) {
                        Image(uiImage: img).resizable().scaledToFill().frame(height: 158).clipped()
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.htmlPreview?.badge ?? VL("交互页面预览")).font(.system(size: 9.5 * scale, weight: .semibold))
                                .foregroundStyle(MoMoPalette.muted).padding(.horizontal, 8).padding(.vertical, 3).background(MoMoPalette.surface, in: Capsule())
                            Text(item.htmlPreview?.heading ?? item.title).font(.system(size: 15 * scale, weight: .semibold)).foregroundStyle(MoMoPalette.ink).lineLimit(2)
                            if let sum = item.htmlPreview?.summary, !sum.isEmpty {
                                Text(sum).font(.system(size: 10.5 * scale)).foregroundStyle(MoMoPalette.muted).lineLimit(2)
                            }
                            let acts = Array((item.htmlPreview?.actions ?? []).prefix(2))
                            if !acts.isEmpty {
                                HStack(spacing: 6) {
                                    ForEach(Array(acts.enumerated()), id: \.offset) { idx, label in
                                        Text(label).font(.system(size: 9.5 * scale, weight: idx == 0 ? .semibold : .medium))
                                            .foregroundStyle(idx == 0 ? MoMoPalette.canvas : MoMoPalette.ink)
                                            .padding(.horizontal, 8).padding(.vertical, 4)
                                            .background(idx == 0 ? MoMoPalette.ink : MoMoPalette.surface, in: Capsule())
                                    }
                                    Spacer(minLength: 0)
                                }.padding(8).background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(MoMoPalette.line, lineWidth: 0.5))
                            }
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    LinearGradient(colors: [stageBg.opacity(0), stageBg.opacity(0.9)], startPoint: .top, endPoint: .bottom).frame(height: 20)
                }
                .background(stageBg, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(MoMoPalette.line, lineWidth: 0.5))
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .padding([.top, .horizontal], 6)
            }.buttonStyle(.plain)
            cardFooter(isHtml: true)
        }.frame(maxWidth: 320).background(MoMoPalette.paper).accessibilityIdentifier("assistant.card.html")
    }

    private var documentCard: some View {
        VStack(spacing: 0) {
            if let excerpt = item.excerpt, !excerpt.isEmpty {
                Button { if let id = item.attachmentID { onAction(id, .preview) } } label: {
                    Text(excerpt).font(.system(size: 11.5 * scale)).foregroundStyle(MoMoPalette.muted).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 8)
                        .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 10))
                        .padding(.top, 8).padding(.horizontal, 11)
                }.buttonStyle(.plain)
            }
            cardFooter(isHtml: false)
        }.frame(maxWidth: 320).background(MoMoPalette.paper)
            .accessibilityIdentifier(item.cardKind == "markdown" ? "assistant.card.markdown" : "assistant.card.document")
    }

    private var generatingCard: some View {
        let sub = [item.format, item.size].filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 6) {
                ProgressView().controlSize(.regular)
                Text(item.title.isEmpty ? VL("正在生成文件…") : item.title).font(.system(size: 12 * scale, weight: .medium)).foregroundStyle(MoMoPalette.muted)
            }.frame(maxWidth: .infinity).frame(height: 84).background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 12))
            if !sub.isEmpty { Text(sub).font(.system(size: 11.5 * scale).monospacedDigit()).foregroundStyle(MoMoPalette.muted) }
        }.padding(.horizontal, 13).padding(.vertical, 12).frame(maxWidth: 296)
            .background(Color(NativeChatColors.assistantBubbleBg)).accessibilityIdentifier("assistant.card.generating")
    }

    private func cardFooter(isHtml: Bool) -> some View {
        let fmt = item.format.isEmpty ? (isHtml ? "HTML" : "FILE") : item.format
        let meta = [fmt, item.size].filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(spacing: 8) {
            Button { if let id = item.attachmentID { onAction(id, .preview) } } label: {
                HStack(spacing: 10) {
                    Image(systemName: isHtml ? "doc.richtext" : "doc.text").font(.system(size: 18, weight: .regular))
                        .foregroundStyle(MoMoPalette.ink).frame(width: 32, height: 36)
                        .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(NativeChatColors.lineStrong), lineWidth: 0.5))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title.isEmpty ? item.name : item.title).font(.system(size: 13.5 * scale, weight: .semibold)).foregroundStyle(MoMoPalette.ink).lineLimit(1)
                        if !meta.isEmpty { Text(meta).font(.system(size: 11.5 * scale).monospacedDigit()).foregroundStyle(MoMoPalette.muted) }
                    }
                    Spacer(minLength: 0)
                }
            }.buttonStyle(.plain).accessibilityLabel(VL("预览\(item.name)"))

            if let id = item.attachmentID {
                Menu {
                    Button { onAction(id, .preview) } label: { Label(VL(isHtml ? "全屏交互预览" : "阅读全文"), systemImage: isHtml ? "arrow.up.left.and.arrow.down.right" : "doc.text") }
                    spaceMenuItems(attachmentID: id)
                    if isHtml || item.cardKind == "markdown" {
                        Button { onAction(id, .source) } label: { Label(VL("查看源码"), systemImage: "chevron.left.forwardslash.chevron.right") }
                    }
                    Button { onAction(id, .export) } label: { Label(VL("分享 / 导出"), systemImage: "square.and.arrow.up") }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 14, weight: .medium)).foregroundStyle(MoMoPalette.muted).frame(width: 30, height: 30)
                }.accessibilityLabel(VL("更多操作"))
            }
        }.padding(.init(top: 10, leading: 11, bottom: 10, trailing: 10))
    }
}

// MARK: - Process, WorkRef, Choice Card & Typing SwiftUI Views

private struct NativeWorkRefRowView: View {
    let row: NativeChatItem.WorkRefRow
    let scale: CGFloat
    let onOpen: (String) -> Void

    private var ref: ChatWorkReference { row.workRef }

    private var displayTitle: String {
        let t = ref.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? VL("子任务详情") : t
    }

    private var accessibilityLabelText: String {
        "\(displayTitle)，\(VL("查看详情"))"
    }

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onOpen(ref.id)
        } label: {
            HStack(spacing: 5) {
                Text(displayTitle)
                    .font(.system(size: 12.5 * scale, weight: .regular))
                    .foregroundStyle(MoMoPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5 * scale, weight: .semibold))
                    .foregroundStyle(MoMoPalette.muted.opacity(0.6))
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityIdentifier("assistant.workRef.\(ref.id)")
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 24)
        .padding(.trailing, 20)
        .padding(.top, 0)
        .padding(.bottom, 14)
    }
}

private struct NativeProcessRowView: View {
    let row: NativeChatItem.ProcessPartRow
    let scale: CGFloat
    let uiState: NativeChatUIState
    let onOpenAction: (UUID) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let open = uiState.processExpanded[row.id] ?? !row.completed
        VStack(alignment: .leading, spacing: 6) {
            if !row.steps.isEmpty {
                Button { uiState.processExpanded[row.id] = !open } label: {
                    HStack(spacing: 6) {
                        Text(row.summary).font(.system(size: 13.5 * scale))
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 10.5, weight: .semibold))
                    }.foregroundStyle(MoMoPalette.muted).padding(.vertical, 4)
                }.buttonStyle(.plain)
                if open {
                    ForEach(row.steps, id: \.id) { step in
                        let sOpen = uiState.stepExpanded[step.id] ?? (step.isReasoning && step.isActive)
                        VStack(alignment: .leading, spacing: 4) {
                            Button { uiState.stepExpanded[step.id] = !sOpen } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: step.isReasoning ? "sparkles" : (step.failed ? "exclamationmark.triangle" : "wrench.and.screwdriver")).font(.system(size: 12))
                                    Text(step.label).font(.system(size: 13 * scale)).multilineTextAlignment(.leading)
                                }.foregroundStyle(step.failed ? MoMoPalette.failure : MoMoPalette.muted)
                            }.buttonStyle(.plain)
                            if sOpen, !step.detail.isEmpty {
                                Text(step.detail)
                                    .font(step.isReasoning ? .system(size: 13 * scale) : .system(size: 12 * scale, design: .monospaced))
                                    .foregroundStyle(step.isReasoning ? MoMoPalette.muted : MoMoPalette.ink)
                            }
                        }.padding(.leading, 10).padding(.vertical, 2)
                    }
                }
            }
            ForEach(row.actionCards, id: \.actionID) { actionCard($0) }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, 2).padding(.bottom, 10)
    }

    private func actionCard(_ card: NativeChatItem.ActionCardModel) -> some View {
        let dark = colorScheme == .dark
        let (paper, fg): (Color, Color) = switch card.kind {
        case "alarm": dark ? (Color(red: 48/255, green: 36/255, blue: 28/255), Color(red: 240/255, green: 213/255, blue: 186/255))
                           : (Color(red: 247/255, green: 236/255, blue: 225/255), Color(red: 84/255, green: 52/255, blue: 34/255))
        case "reminder": dark ? (Color(red: 34/255, green: 34/255, blue: 36/255), Color(white: 237/255))
                              : (Color(red: 242/255, green: 241/255, blue: 239/255), Color(white: 36/255))
        default: dark ? (Color(red: 36/255, green: 33/255, blue: 48/255), Color(red: 230/255, green: 223/255, blue: 245/255))
                      : (Color(red: 241/255, green: 239/255, blue: 249/255), Color(red: 50/255, green: 47/255, blue: 69/255))
        }
        let sym = card.kind == "alarm" ? "alarm" : (card.kind == "reminder" ? "checklist" : (card.kind == "note" ? "note.text" : "calendar"))
        return Button { onOpenAction(card.actionID) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: sym); Text(card.statusText).font(.system(size: 12 * scale, weight: card.state == "succeeded" ? .regular : .semibold))
                    Spacer(); Image(systemName: "chevron.right").opacity(0.65)
                }
                if let t = card.timeText { Text(t).font(.system(size: 38 * scale, weight: .medium).monospacedDigit()) }
                Text(card.title).font(.system(size: 18 * scale, weight: .semibold)).multilineTextAlignment(.leading)
                if let d = card.detailText { Text(d).font(.system(size: 13 * scale)).opacity(0.82) }
            }
            .foregroundStyle(fg).padding(.horizontal, 18).padding(.vertical, 16)
            .frame(minWidth: 240, maxWidth: 348, alignment: .leading)
            .background(paper, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.primary.opacity(dark ? 0.08 : 0.06), lineWidth: 0.5))
        }.buttonStyle(.plain)
    }
}

private struct NativeChoiceCardRowView: View {
    let row: NativeChatItem.ChoiceCardRow
    let scale: CGFloat
    let uiState: NativeChatUIState
    let onSubmitDecision: (ChatChoiceDecisionRequest) -> Void
    let onQuickReply: (String) -> Void
    private var stateKey: String { row.spec.stateKey(messageID: row.messageID, index: row.cardIndex) }
    private var draftBinding: Binding<String> {
        Binding(
            get: { uiState.choiceDeclines[stateKey]?.draft ?? "" },
            set: { uiState.choiceDeclines[stateKey, default: .init()].draft = $0 }
        )
    }

    var body: some View {
        let dec = uiState.choiceDeclines[stateKey] ?? .init()
        let submitted = row.serverState?.disposition == "proceed" || row.serverState?.status == "submitted"
        let declined = !submitted && (row.serverState?.disposition == "decline" || row.serverState?.disposition == "defer" || dec.declined)
        let selected = uiState.choiceSelections[stateKey] ?? []
        VStack(alignment: .leading, spacing: 8) {
            if !row.spec.title.isEmpty { Text(row.spec.title).font(.system(size: 15 * scale, weight: .semibold)).foregroundStyle(MoMoPalette.ink) }
            if submitted {
                let summary = (row.serverState?.selectedLabels ?? []).joined(separator: " · ")
                HStack(spacing: 8) {
                    badge(row.spec.doneSubmitBadge, muted: false)
                    if !summary.isEmpty && !(row.spec.mode == .binary && summary == row.spec.title) {
                        Text(summary).font(.system(size: 13.5 * scale)).foregroundStyle(MoMoPalette.muted).lineLimit(2)
                    }
                }
            } else if declined {
                let saved = !dec.saved.isEmpty ? dec.saved : (row.serverState?.reason ?? "")
                HStack(spacing: 8) {
                    badge(row.spec.doneDismissBadge, muted: true)
                    if dec.editing {
                        HStack(spacing: 6) {
                            TextField(VL("补充原因…"), text: draftBinding).font(.system(size: 14 * scale)).submitLabel(.done).onSubmit(saveReason)
                            Button(action: saveReason) { Image(systemName: "checkmark.circle.fill").font(.system(size: 20)) }
                                .disabled(dec.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }.padding(.horizontal, 12).padding(.vertical, 6).background(MoMoPalette.surface, in: Capsule())
                    } else if !saved.isEmpty {
                        Text(saved).font(.system(size: 13.5 * scale)).foregroundStyle(MoMoPalette.muted).lineLimit(2)
                        if row.supportsFeedback { Button { startEditing(saved) } label: { Image(systemName: "pencil").font(.system(size: 13)) }.foregroundStyle(MoMoPalette.muted) }
                    } else if row.supportsFeedback {
                        Button { startEditing("") } label: { Label(VL("原因"), systemImage: "pencil").font(.system(size: 13 * scale)) }.foregroundStyle(MoMoPalette.muted)
                    }
                }
            } else if row.spec.mode == .binary {
                if !row.spec.detail.isEmpty { Text(row.spec.detail).font(.system(size: 14 * scale)).foregroundStyle(MoMoPalette.muted) }
                actionBar(enabled: true, title: row.spec.submitLabel, outlinedDismiss: true)
            } else {
                ForEach(Array(row.spec.options.enumerated()), id: \.offset) { idx, opt in
                    let picked = selected.contains(idx)
                    Button {
                        var next = selected
                        if row.spec.multi { if next.remove(idx) == nil { next.insert(idx) } } else { next = [idx] }
                        uiState.choiceSelections[stateKey] = next
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: row.spec.multi ? (picked ? "checkmark.square.fill" : "square") : (picked ? "largecircle.fill.circle" : "circle"))
                                .foregroundStyle(picked ? MoMoPalette.ink : MoMoPalette.muted)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(opt.label).font(.system(size: 14.5 * scale)).foregroundStyle(MoMoPalette.ink)
                                if !opt.detail.isEmpty { Text(opt.detail).font(.system(size: 12.5 * scale)).foregroundStyle(MoMoPalette.muted) }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(picked ? MoMoPalette.surface : .clear, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(picked ? Color(NativeChatColors.lineStrong) : .clear, lineWidth: 1))
                    }.buttonStyle(.plain)
                }
                let title = (row.spec.multi && !selected.isEmpty) ? "\(row.spec.submitLabel) (\(selected.count))" : row.spec.submitLabel
                actionBar(enabled: !selected.isEmpty, title: title, outlinedDismiss: false)
            }
        }
        .padding(12).frame(maxWidth: 348, alignment: .leading)
        .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(MoMoPalette.line, lineWidth: 0.5))
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, 2).padding(.bottom, row.continuesToNext ? 2 : 12)
    }

    private func badge(_ text: String, muted: Bool) -> some View {
        Text(text).font(.system(size: 11.5 * scale, weight: .medium)).foregroundStyle(muted ? MoMoPalette.muted : MoMoPalette.ink)
            .padding(.horizontal, 9).padding(.vertical, 4).background(MoMoPalette.surface, in: Capsule())
    }

    private func actionBar(enabled: Bool, title: String, outlinedDismiss: Bool) -> some View {
        HStack(spacing: 8) {
            Button(title) {
                let d = row.spec.buildDecision(messageID: row.messageID, cardIndex: row.cardIndex, disposition: "proceed", selectedIndices: uiState.choiceSelections[stateKey] ?? [])
                guard !d.replyText.isEmpty else { return }
                if row.supportsFeedback { onSubmitDecision(d) } else { onQuickReply(d.replyText) }
            }
            .font(.system(size: 14 * scale, weight: .medium)).foregroundStyle(MoMoPalette.canvas)
            .padding(.horizontal, 14).padding(.vertical, 7).background(MoMoPalette.ink, in: Capsule())
            .opacity(enabled ? 1 : 0.35).disabled(!enabled)
            Button(row.spec.dismissLabel) {
                uiState.choiceDeclines[stateKey] = .init(declined: true, editing: false, draft: "", saved: "")
                if row.supportsFeedback { onSubmitDecision(row.spec.buildDecision(messageID: row.messageID, cardIndex: row.cardIndex, disposition: "decline", sendReply: false)) }
            }
            .font(.system(size: 14 * scale)).foregroundStyle(MoMoPalette.muted).padding(.horizontal, 12).padding(.vertical, 7)
            .overlay(Capsule().stroke(outlinedDismiss ? Color(NativeChatColors.lineStrong) : .clear, lineWidth: 0.8))
        }.buttonStyle(.plain)
    }

    private func startEditing(_ seed: String) { uiState.choiceDeclines[stateKey] = .init(declined: true, editing: true, draft: seed, saved: seed) }
    private func saveReason() {
        let t = (uiState.choiceDeclines[stateKey]?.draft ?? "").trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { return }
        uiState.choiceDeclines[stateKey] = .init(declined: true, editing: false, draft: t, saved: t)
        if row.supportsFeedback { onSubmitDecision(row.spec.buildDecision(messageID: row.messageID, cardIndex: row.cardIndex, disposition: "decline", reason: t, sendReply: false, updateReason: true)) }
    }
}

private struct NativeTypingRowView: View {
    let row: NativeChatItem.TypingRow
    let scale: CGFloat
    let animate: Bool
    @State private var phase = false

    var body: some View {
        HStack(spacing: 10) {
            if row.waiting || row.statusLabel == nil {
                HStack(spacing: 4.5) {
                    ForEach(0..<3, id: \.self) { idx in
                        Circle().fill(MoMoPalette.ink).frame(width: 6, height: 6)
                            .offset(y: animate && phase ? -3 : 0).opacity(animate && phase ? 0.9 : 0.36)
                            .animation(animate ? .easeInOut(duration: 0.64).repeatForever(autoreverses: true).delay(Double(idx) * 0.15) : .default, value: phase)
                    }
                }
                .frame(width: 56, height: 38)
                .background(Color(NativeChatColors.assistantBubbleBg), in: Capsule())
                .overlay(Capsule().stroke(Color(NativeChatColors.assistantBubbleRing), lineWidth: 0.5))
                .opacity(row.waiting ? 1 : 0)
            }
            if let label = row.statusLabel {
                Text(label).font(.system(size: 13.5 * scale)).foregroundStyle(row.isContextFailed ? MoMoPalette.failure : MoMoPalette.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20).padding(.top, 2).padding(.bottom, 14).frame(minHeight: 52)
        .accessibilityElement(children: .ignore).accessibilityLabel(VL("助理正在回复"))
        .accessibilityHidden(!row.waiting && row.statusLabel == nil)
        .onAppear { if animate { phase = true } }
        .onChange(of: animate) { _, active in phase = active }
    }
}
#endif
