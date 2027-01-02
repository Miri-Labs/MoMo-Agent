import SwiftUI
#if os(macOS)
import AppKit
#endif

struct MarkdownReadingView: View, Equatable {
    enum Style: Equatable {
        case standard
        case editorial
        case compactReport
    }

    let markdown: String
    let accessibilityID: String
    var handwriting: Bool = false
    var plainTextOnly: Bool = false
    var style: Style? = nil
    var lazyBlocks: Bool = false

    private var resolvedStyle: Style {
        style ?? (handwriting ? .editorial : .standard)
    }

    var body: some View {
        let document = MarkdownDocument.cached(markdown)
        let activeStyle = resolvedStyle
        Group {
            if lazyBlocks {
                LazyVStack(alignment: .leading, spacing: 0) {
                    markdownContent(document: document, activeStyle: activeStyle)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    markdownContent(document: document, activeStyle: activeStyle)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityID)
    }

    @ViewBuilder
    private func markdownContent(document: Result<MarkdownDocument, Error>, activeStyle: Style) -> some View {
        if plainTextOnly {
            plainFallbackText(for: activeStyle)
        } else {
            switch document {
            case .success(let document):
                let firstID = document.blocks.first?.id
                let lastID = document.blocks.last?.id
                ForEach(document.blocks) { block in
                    MarkdownBlockView(
                        block: block,
                        isFirst: block.id == firstID,
                        isLast: block.id == lastID,
                        accessibilityID: "\(accessibilityID).block.\(block.id)",
                        readingStyle: activeStyle
                    )
                }
            case .failure:
                Text("排版暂不可用，以下显示原文。")
                    .phoneText(.metadata).foregroundStyle(.secondary)
                    .padding(.bottom, 12)
                plainFallbackText(for: activeStyle)
            }
        }
    }

    private func plainFallbackText(for activeStyle: Style) -> some View {
        Text(markdown)
            .modifier(MarkdownReadingTypography(style: .body, readingStyle: activeStyle))
            .lineSpacing(activeStyle == .standard ? PhoneTextStyle.body.extraLeading : 4.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("\(accessibilityID).block.original")
    }

    static func styledCompactAttributedText(
        _ text: AttributedString,
        headingLevel: Int?,
        bodySize: CGFloat,
        codeSize: CGFloat,
        codeBackground: Color
    ) -> AttributedString {
        var styled = text
        for run in text.runs {
            guard let intent = run.inlinePresentationIntent else { continue }
            if intent.contains(.code) {
                let codeFont = Font.system(
                    size: codeSize,
                    weight: (intent.contains(.stronglyEmphasized) || headingLevel != nil) ? .medium : .regular,
                    design: .monospaced
                )
                styled[run.range].font = intent.contains(.emphasized) ? codeFont.italic() : codeFont
                styled[run.range].backgroundColor = codeBackground
            } else if headingLevel == nil, intent.contains(.stronglyEmphasized) {
                let boldFont = Font.system(size: bodySize, weight: .semibold)
                styled[run.range].font = intent.contains(.emphasized) ? boldFont.italic() : boldFont
            }
        }
        return styled
    }
}

#if os(macOS)
enum MacMarkdownRenderer {
    final class RenderedDocument: NSObject, @unchecked Sendable {
        let key: String
        let markdown: String
        let attributedString: NSAttributedString
        let quoteCharRanges: [NSRange]

        init(key: String, markdown: String, attributedString: NSAttributedString, quoteCharRanges: [NSRange]) {
            self.key = key
            self.markdown = markdown
            self.attributedString = attributedString
            self.quoteCharRanges = quoteCharRanges
        }
    }

    private nonisolated(unsafe) static let renderedCache: NSCache<NSString, RenderedDocument> = {
        let cache = NSCache<NSString, RenderedDocument>()
        cache.countLimit = 512
        return cache
    }()

    private nonisolated(unsafe) static let heightCache: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 2048
        return cache
    }()

    private static let dynamicLinkColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
            : NSColor(srgbRed: 0.11, green: 0.11, blue: 0.11, alpha: 1.0)
    }

    private static let dynamicLinkUnderlineColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(white: 1.0, alpha: 0.28)
            : NSColor(white: 0.0, alpha: 0.24)
    }

    private static let dynamicLinkPillBackground = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(white: 1.0, alpha: 0.075)
            : NSColor(white: 0.0, alpha: 0.045)
    }

    private static let dynamicCodeBackground = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(white: 1.0, alpha: 0.09)
            : NSColor(white: 0.0, alpha: 0.055)
    }

    nonisolated static func makeKey(markdown: String, handwriting: Bool, plainTextOnly: Bool) -> String {
        var hasher = Hasher()
        hasher.combine(handwriting)
        hasher.combine(plainTextOnly)
        hasher.combine(markdown.utf8.count)
        hasher.combine(markdown)
        return "v3:\(markdown.utf8.count):\(handwriting ? 1 : 0):\(plainTextOnly ? 1 : 0):\(hasher.finalize())"
    }

    nonisolated static func prewarm(_ markdown: String, handwriting: Bool = true, plainTextOnly: Bool = false) {
        _ = render(markdown: markdown, handwriting: handwriting, plainTextOnly: plainTextOnly)
    }

    nonisolated static func cachedHeight(forKey key: String, width: Int) -> CGFloat? {
        guard width > 0 else { return nil }
        let hKey = "\(key)#\(width)" as NSString
        guard let num = heightCache.object(forKey: hKey) else { return nil }
        return CGFloat(num.doubleValue)
    }

    nonisolated static func storeHeight(_ height: CGFloat, forKey key: String, width: Int) {
        guard width > 0, height > 0 else { return }
        let hKey = "\(key)#\(width)" as NSString
        heightCache.setObject(NSNumber(value: Double(height)), forKey: hKey)
    }

    nonisolated static func render(markdown: String, handwriting: Bool, plainTextOnly: Bool) -> RenderedDocument {
        let key = makeKey(markdown: markdown, handwriting: handwriting, plainTextOnly: plainTextOnly)
        let nsKey = key as NSString
        if let hit = renderedCache.object(forKey: nsKey), hit.markdown == markdown {
            return hit
        }

        let inkColor = NSColor(named: "PhoneInk") ?? .labelColor
        let mutedColor = NSColor(named: "PhoneMuted") ?? .secondaryLabelColor

        if plainTextOnly {
            let fontSize: CGFloat = handwriting ? 13.8 : PhoneTextStyle.body.size
            let style = NSMutableParagraphStyle()
            style.lineSpacing = handwriting ? 4.8 : 4.5
            style.paragraphSpacing = 6.0
            let attr = NSAttributedString(
                string: markdown,
                attributes: [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
                    .foregroundColor: inkColor,
                    .paragraphStyle: style,
                ]
            )
            let doc = RenderedDocument(key: key, markdown: markdown, attributedString: attr, quoteCharRanges: [])
            renderedCache.setObject(doc, forKey: nsKey)
            return doc
        }

        switch MarkdownDocument.cached(markdown) {
        case .success(let parsed) where !parsed.blocks.isEmpty:
            let out = NSMutableAttributedString()
            var quoteRanges: [NSRange] = []
            let total = parsed.blocks.count
            let indentStep: CGFloat = 18.0

            for (index, block) in parsed.blocks.enumerated() {
                let isFirst = index == 0
                let isLast = index == total - 1

                let (fontSize, baseWeight, trackingPts): (CGFloat, NSFont.Weight, CGFloat) = {
                    if block.isCode {
                        return (12.2, .regular, 0.0)
                    }
                    if handwriting {
                        switch block.headingLevel {
                        case 1: return (16.5, .semibold, -0.24)
                        case 2: return (14.6, .medium, -0.14)
                        case .some: return (13.8, .medium, -0.06)
                        case .none: return (13.8, .regular, 0.0)
                        }
                    } else {
                        switch block.headingLevel {
                        case 1: return (PhoneTextStyle.heading.size, .semibold, -0.28)
                        case 2: return (PhoneTextStyle.subheading.size, .medium, -0.14)
                        case .some: return (PhoneTextStyle.section.size, .medium, -0.06)
                        case .none: return (PhoneTextStyle.body.size, .regular, 0.0)
                        }
                    }
                }()

                let quoteIndent: CGFloat = block.isQuote ? 14.0 : 0.0
                let nestedListIndent = CGFloat(max(0, block.listDepth - 1)) * indentStep
                let firstLineIndent = quoteIndent + nestedListIndent
                let bodyIndent = block.listDepth > 0 ? (firstLineIndent + indentStep) : firstLineIndent

                let paragraphStyle = NSMutableParagraphStyle()
                paragraphStyle.firstLineHeadIndent = firstLineIndent
                paragraphStyle.headIndent = bodyIndent
                if block.listDepth > 0 {
                    paragraphStyle.tabStops = [NSTextTab(textAlignment: .left, location: bodyIndent)]
                    paragraphStyle.defaultTabInterval = indentStep
                }
                paragraphStyle.lineSpacing = handwriting
                    ? (block.headingLevel != nil ? 3.2 : 6.4)
                    : (block.headingLevel != nil ? 2.8 : 5.8)
                paragraphStyle.paragraphSpacingBefore = {
                    guard !isFirst else { return 0.0 }
                    switch block.headingLevel {
                    case 1: return 24.0
                    case 2: return 21.0
                    case .some: return 16.0
                    case .none: return 0.0
                    }
                }()
                paragraphStyle.paragraphSpacing = isLast
                    ? 0.0
                    : (block.headingLevel != nil ? 6.5 : (block.listDepth > 0 ? 6.0 : 10.5))

                let blockStart = out.length

                if block.listDepth > 0 {
                    let markerText = (block.listMarker ?? "•") + "\t"
                    let markerFont = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .regular)
                    out.append(NSAttributedString(
                        string: markerText,
                        attributes: [
                            .font: markerFont,
                            .foregroundColor: mutedColor.withAlphaComponent(0.55),
                            .paragraphStyle: paragraphStyle,
                        ]
                    ))
                }

                for run in block.text.runs {
                    let slice = String(block.text[run.range].characters)
                    guard !slice.isEmpty else { continue }
                    let inlineIntent = run.inlinePresentationIntent ?? []
                    let isCode = block.isCode || inlineIntent.contains(.code)
                    let isBold = inlineIntent.contains(.stronglyEmphasized)
                    let isItalic = inlineIntent.contains(.emphasized)
                    let hasLink = run.link != nil

                    let runFont: NSFont = {
                        if isCode {
                            return NSFont.monospacedSystemFont(
                                ofSize: 12.2,
                                weight: isBold ? .medium : .regular
                            )
                        }
                        // Use .medium instead of heavy .semibold for inline PingFang emphasis; headings keep crisp .semibold when bolded.
                        let weight: NSFont.Weight = isBold
                            ? (block.headingLevel != nil ? .semibold : .medium)
                            : (hasLink ? .regular : baseWeight)
                        let base = NSFont.systemFont(
                            ofSize: fontSize,
                            weight: weight
                        )
                        if isItalic {
                            return NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
                        }
                        return base
                    }()

                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: runFont,
                        .foregroundColor: hasLink ? dynamicLinkColor : (block.isQuote ? mutedColor : inkColor),
                        .paragraphStyle: paragraphStyle,
                    ]
                    if trackingPts != 0 {
                        attrs[.kern] = trackingPts
                    }
                    if isCode && !block.isCode {
                        attrs[.backgroundColor] = dynamicCodeBackground
                    }
                    if inlineIntent.contains(.strikethrough) {
                        attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                    }
                    if let url = run.link {
                        attrs[.link] = url
                        attrs[.cursor] = NSCursor.pointingHand
                        attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                        attrs[.underlineColor] = dynamicLinkUnderlineColor
                    }
                    out.append(NSAttributedString(string: slice, attributes: attrs))
                }

                let contentEnd = out.length
                if block.isQuote && contentEnd > blockStart {
                    quoteRanges.append(NSRange(location: blockStart, length: contentEnd - blockStart))
                }

                if !isLast {
                    out.append(NSAttributedString(
                        string: "\n",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: fontSize, weight: baseWeight),
                            .paragraphStyle: paragraphStyle,
                        ]
                    ))
                }
            }

            let doc = RenderedDocument(key: key, markdown: markdown, attributedString: out, quoteCharRanges: quoteRanges)
            renderedCache.setObject(doc, forKey: nsKey)
            return doc

        default:
            let fontSize: CGFloat = handwriting ? 13.8 : PhoneTextStyle.body.size
            let style = NSMutableParagraphStyle()
            style.lineSpacing = handwriting ? 4.8 : 4.5
            let fallback = NSAttributedString(
                string: markdown,
                attributes: [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
                    .foregroundColor: inkColor,
                    .paragraphStyle: style,
                ]
            )
            let doc = RenderedDocument(key: key, markdown: markdown, attributedString: fallback, quoteCharRanges: [])
            renderedCache.setObject(doc, forKey: nsKey)
            return doc
        }
    }
}

private struct MacMarkdownReaderHost: View {
    let markdown: String
    let accessibilityID: String
    let handwriting: Bool
    let plainTextOnly: Bool
    @Environment(\.openURL) private var openURL

    var body: some View {
        MacMarkdownTextView(
            rendered: MacMarkdownRenderer.render(
                markdown: markdown,
                handwriting: handwriting,
                plainTextOnly: plainTextOnly
            ),
            accessibilityID: accessibilityID,
            onOpenURL: { url in
                openURL(url)
            }
        )
    }
}

private final class MacIntrinsicNSTextView: NSTextView {
    let txStorage: NSTextStorage
    let txLayoutManager: NSLayoutManager
    let txContainer: NSTextContainer

    var currentKey: String = ""
    var quoteCharRanges: [NSRange] = []
    var lastMeasuredWidth: CGFloat = -1
    var lastMeasuredHeight: CGFloat = 24

    init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = false
        storage.addLayoutManager(layoutManager)

        let container = NSTextContainer(containerSize: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)

        self.txStorage = storage
        self.txLayoutManager = layoutManager
        self.txContainer = container

        super.init(frame: .zero, textContainer: container)

        drawsBackground = false
        isEditable = false
        isSelectable = true
        isRichText = true
        importsGraphics = false
        allowsUndo = false
        usesFontPanel = false
        usesFindBar = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        textContainerInset = .zero
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        linkTextAttributes = [.cursor: NSCursor.pointingHand]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(rendered: MacMarkdownRenderer.RenderedDocument, accessibilityID: String) {
        if self.accessibilityIdentifier() != accessibilityID {
            self.setAccessibilityIdentifier(accessibilityID)
        }
        guard currentKey != rendered.key else { return }
        currentKey = rendered.key
        quoteCharRanges = rendered.quoteCharRanges
        lastMeasuredWidth = -1
        if selectedRange().length > 0 {
            setSelectedRange(NSRange(location: 0, length: 0))
        }
        txStorage.setAttributedString(rendered.attributedString)
        needsDisplay = true
    }

    func measuredHeight(forWidth rawWidth: CGFloat) -> CGFloat {
        let width = floor(max(120, rawWidth))
        if abs(lastMeasuredWidth - width) < 0.5, lastMeasuredHeight > 0 {
            return lastMeasuredHeight
        }
        if let cached = MacMarkdownRenderer.cachedHeight(forKey: currentKey, width: Int(width)) {
            if abs(txContainer.containerSize.width - width) >= 0.5 {
                txContainer.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            }
            lastMeasuredWidth = width
            lastMeasuredHeight = cached
            return cached
        }
        txContainer.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        txLayoutManager.ensureLayout(for: txContainer)
        let used = txLayoutManager.usedRect(for: txContainer)
        let resolved = max(18, ceil(used.height + 2))
        lastMeasuredWidth = width
        lastMeasuredHeight = resolved
        MacMarkdownRenderer.storeHeight(resolved, forKey: currentKey, width: Int(width))
        return resolved
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let w = floor(max(120, newSize.width))
        if abs(txContainer.containerSize.width - w) >= 0.5 {
            txContainer.containerSize = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !quoteCharRanges.isEmpty else { return }
        let barColor = NSColor(named: "PhoneLine") ?? .separatorColor
        barColor.setFill()
        let totalLen = txStorage.length
        for charRange in quoteCharRanges {
            guard charRange.location >= 0, NSMaxRange(charRange) <= totalLen else { continue }
            let glyphRange = txLayoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            let rect = txLayoutManager.boundingRect(forGlyphRange: glyphRange, in: txContainer)
            guard rect.height > 1 else { continue }
            let barRect = NSRect(x: 0.5, y: rect.minY + 1, width: 2.5, height: max(4, rect.height - 2))
            if barRect.intersects(dirtyRect) {
                NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25).fill()
            }
        }
    }
}

private struct MacMarkdownTextView: NSViewRepresentable {
    let rendered: MacMarkdownRenderer.RenderedDocument
    let accessibilityID: String
    let onOpenURL: (URL) -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onOpenURL: (URL) -> Void

        init(onOpenURL: @escaping (URL) -> Void) {
            self.onOpenURL = onOpenURL
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = link as? URL {
                onOpenURL(url)
                return true
            }
            if let str = link as? String, let url = URL(string: str) {
                onOpenURL(url)
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onOpenURL: onOpenURL)
    }

    func makeNSView(context: Context) -> MacIntrinsicNSTextView {
        let view = MacIntrinsicNSTextView()
        view.delegate = context.coordinator
        view.apply(rendered: rendered, accessibilityID: accessibilityID)
        return view
    }

    func updateNSView(_ nsView: MacIntrinsicNSTextView, context: Context) {
        context.coordinator.onOpenURL = onOpenURL
        nsView.apply(rendered: rendered, accessibilityID: accessibilityID)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MacIntrinsicNSTextView, context: Context) -> CGSize? {
        nsView.apply(rendered: rendered, accessibilityID: accessibilityID)
        guard let proposedWidth = proposal.width,
              proposedWidth.isFinite,
              proposedWidth > 1 else {
            // Short-circuit unconstrained / ideal horizontal probing in O(1).
            return CGSize(width: 320, height: max(20, nsView.lastMeasuredHeight))
        }
        let width = floor(max(120, proposedWidth))
        let height = nsView.measuredHeight(forWidth: width)
        return CGSize(width: width, height: height)
    }
}
#endif

private enum CompactMarkdownTypography {
    static let bodySize: CGFloat = 14.5
    static let codeSize: CGFloat = 12.5

    static func spec(for style: PhoneTextStyle) -> (size: CGFloat, relativeTo: Font.TextStyle, weight: Font.Weight, tracking: CGFloat) {
        switch style {
        case .heading: (16.5, .headline, .semibold, -0.22)
        case .subheading: (15.5, .headline, .semibold, -0.18)
        case .section: (15.0, .headline, .semibold, -0.15)
        case .code: (codeSize, .body, .regular, 0)
        default: (bodySize, .body, .regular, -0.05)
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownDocument.Block
    let isFirst: Bool
    let isLast: Bool
    let accessibilityID: String
    let readingStyle: MarkdownReadingView.Style
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var indent = 14.0
    @ScaledMetric(relativeTo: .body) private var paragraphSpacing = 5.0
    @ScaledMetric(relativeTo: .body) private var listSpacing = 3.0
    @ScaledMetric(relativeTo: .headline) private var headingSpacing = 3.0
    @ScaledMetric(relativeTo: .body) private var compactBodySize = CompactMarkdownTypography.bodySize
    @ScaledMetric(relativeTo: .body) private var compactCodeSize = CompactMarkdownTypography.codeSize

    var body: some View {
        Group {
            if readingStyle == .compactReport, block.isCode {
                let codeText = block.plainText.hasSuffix("\n") ? String(block.plainText.dropLast()) : block.plainText
                Text(codeText)
                    .font(.system(size: compactCodeSize, design: .monospaced))
                    .foregroundStyle(MoMoPalette.ink)
                    .lineSpacing(3.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .background(MoMoPalette.codeSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(MoMoPalette.borderSubtle, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .accessibilityIdentifier(accessibilityID)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if block.listDepth > 0 {
                        Text(block.listMarker ?? "")
                            .font(.system(size: listMarkerSize, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(readingStyle == .compactReport ? MoMoPalette.tertiaryInk : MoMoPalette.muted)
                            .frame(minWidth: indent, alignment: .trailing)
                    }
                    Text(renderedText)
                        .modifier(MarkdownReadingTypography(style: textStyle, readingStyle: readingStyle, isQuote: block.isQuote))
                        .lineSpacing(resolvedLineSpacing)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(block.headingLevel == nil ? [] : .isHeader)
                        .accessibilityIdentifier(accessibilityID)
                }
            }
        }
        .padding(.leading, Double(max(0, block.listDepth - 1)) * indent)
        .padding(.leading, block.isQuote ? 12 : 0)
        .overlay(alignment: .leading) {
            if block.isQuote {
                RoundedRectangle(cornerRadius: 1)
                    .fill(MoMoPalette.line)
                    .frame(width: 2.5)
                    .accessibilityHidden(true)
            }
        }
        .padding(.top, topBlockPadding)
        .padding(.bottom, bottomBlockPadding)
    }

    private var renderedText: AttributedString {
        guard readingStyle == .compactReport, !block.isCode else { return block.text }
        let codeTint = MoMoPalette.ink.opacity(colorScheme == .dark ? 0.085 : 0.048)
        return MarkdownReadingView.styledCompactAttributedText(
            block.text,
            headingLevel: block.headingLevel,
            bodySize: compactBodySize,
            codeSize: compactCodeSize,
            codeBackground: codeTint
        )
    }

    private var resolvedLineSpacing: CGFloat {
        if readingStyle == .compactReport {
            return block.headingLevel != nil ? 2.5 : 4.5
        }
        #if os(iOS)
        if readingStyle == .editorial {
            return block.headingLevel != nil ? 3.5 : 6.0
        }
        return block.headingLevel == nil ? 5.5 : 2.5
        #else
        return readingStyle == .editorial ? (block.headingLevel != nil ? 3.0 : 5.0) : (block.headingLevel == nil ? 5 : 2)
        #endif
    }

    private var topBlockPadding: CGFloat {
        guard block.headingLevel != nil && !isFirst else { return 0 }
        if readingStyle == .compactReport {
            return 18
        }
        #if os(iOS)
        return readingStyle == .editorial ? headingSpacing + 14 : headingSpacing + 8
        #else
        return headingSpacing + 8
        #endif
    }

    private var bottomBlockPadding: CGFloat {
        guard !isLast else { return 0 }
        if readingStyle == .compactReport {
            if block.headingLevel != nil { return 7 }
            if block.listDepth > 0 { return 7 }
            return 10
        }
        #if os(iOS)
        if readingStyle == .editorial {
            if block.headingLevel != nil { return headingSpacing + 5 }
            if block.listDepth > 0 { return listSpacing + 5 }
            return paragraphSpacing + 5
        }
        #endif
        return block.headingLevel != nil ? headingSpacing + 2 : (block.listDepth > 0 ? listSpacing + 2 : paragraphSpacing + 2)
    }

    private var listMarkerSize: CGFloat {
        if readingStyle == .compactReport {
            return compactBodySize
        }
        #if os(iOS)
        return readingStyle == .editorial ? 15.5 : PhoneTextStyle.body.size
        #else
        return readingStyle == .editorial ? 14.5 : PhoneTextStyle.body.size
        #endif
    }

    private var textStyle: PhoneTextStyle {
        if block.isCode { return .code }
        switch block.headingLevel {
        case 1: return .heading
        case 2: return .subheading
        case .some: return .section
        case .none: return .body
        }
    }
}

private struct MarkdownReadingTypography: ViewModifier {
    let style: PhoneTextStyle
    let readingStyle: MarkdownReadingView.Style
    let isQuote: Bool
    @ScaledMetric private var compactSize: CGFloat

    init(style: PhoneTextStyle, readingStyle: MarkdownReadingView.Style, isQuote: Bool = false) {
        self.style = style
        self.readingStyle = readingStyle
        self.isQuote = isQuote
        let spec = CompactMarkdownTypography.spec(for: style)
        _compactSize = ScaledMetric(wrappedValue: spec.size, relativeTo: spec.relativeTo)
    }

    func body(content: Content) -> some View {
        switch readingStyle {
        case .compactReport:
            let spec = CompactMarkdownTypography.spec(for: style)
            content
                .font(.system(size: compactSize, weight: spec.weight, design: style == .code ? .monospaced : .default))
                .tracking(spec.tracking)
                .foregroundStyle(isQuote ? MoMoPalette.muted : MoMoPalette.ink)
        case .editorial:
            if style == .code {
                content.phoneText(.code).foregroundStyle(MoMoPalette.ink)
            } else {
                content
                    .font(.system(size: editorialSize, weight: editorialWeight))
                    .tracking(editorialTracking)
                    .foregroundStyle(MoMoPalette.ink)
            }
        case .standard:
            content.phoneText(style)
        }
    }

    private var editorialWeight: Font.Weight {
        switch style {
        case .heading, .subheading: return .semibold
        case .section: return .medium
        default: return .regular
        }
    }

    private var editorialTracking: CGFloat {
        switch style {
        case .heading: return -0.3
        case .subheading: return -0.2
        default: return 0
        }
    }

    private var editorialSize: CGFloat {
        #if os(iOS)
        switch style {
        case .heading: return 20
        case .subheading: return 17.5
        case .section: return 16
        default: return 16
        }
        #else
        switch style {
        case .heading: return 17.5
        case .subheading: return 15.5
        case .section: return 14.5
        default: return 14.5
        }
        #endif
    }
}
