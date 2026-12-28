import SwiftUI
import MoMoAgentClient
import MoMoContracts

// MARK: - Shared Memory v2 Visual Palette & Motion

struct MemoryV2Palette {
    let scheme: ColorScheme
    private var dark: Bool { scheme == .dark }

    var canvas: Color {
        dark ? Self.rgb(0x111112) : Self.rgb(0xF6F6F4)
    }

    var sheet: Color {
        dark ? Self.rgb(0x1A1A1C) : Color.white
    }

    var insetPreviewFill: Color {
        dark ? Color.white.opacity(0.055) : Color.white.opacity(0.90)
    }

    var insetPreviewShadow: Color {
        dark ? .clear : Color(.sRGB, red: 24.0 / 255, green: 24.0 / 255, blue: 22.0 / 255, opacity: 0.045)
    }

    var subbarSurface: Color {
        dark ? Color.white.opacity(0.045) : Color.black.opacity(0.036)
    }

    var sheetShadow: Color {
        dark ? .clear : Color(.sRGB, red: 24.0 / 255, green: 24.0 / 255, blue: 22.0 / 255, opacity: 0.042)
    }

    var sheetBorder: Color {
        dark ? Color.white.opacity(0.065) : .clear
    }

    var slateInk: Color {
        MemoryCategoryVisualTone.tone(for: .projects).tokens(dark: dark).accentInk.swiftUIColor
    }

    var searchSurface: Color {
        dark ? Self.rgb(0x1E1E21) : Self.rgb(0xEEEDE9)
    }

    var searchBorder: Color {
        dark ? Color.white.opacity(0.085) : Color.black.opacity(0.055)
    }

    private static func rgb(_ value: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((value >> 16) & 255) / 255,
            green: Double((value >> 8) & 255) / 255,
            blue: Double(value & 255) / 255
        )
    }
}

enum MemoryMotion {
    static let expandSpring = Animation.spring(duration: 0.34, bounce: 0.06)
    static let folderSpring = Animation.spring(duration: 0.34, bounce: 0.05)
    static let chipPressSpring = Animation.spring(duration: 0.22, bounce: 0.08)
    static let subtleFade = Animation.easeOut(duration: 0.18)
}

extension MemorySRGBColorToken {
    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: opacity)
    }
}

// MARK: - Shared Presentation & Tree Projection Helpers

enum MemorySubtreeRow: Identifiable {
    case subfolder(MemoryVaultFolderNode, Bool, Int)
    case note(ContextMemory, Int, Bool)

    var id: String {
        switch self {
        case let .subfolder(node, _, _): return "folder:\(node.id)"
        case let .note(memory, _, _): return memory.id
        }
    }
}

struct MemorySubfolderNoteGroup: Identifiable {
    let id: String
    let subfolderTitle: String?
    let notes: [ContextMemory]
}

enum MemoryPresentationHelper {
    static func cleanExcerpt(_ raw: String, pathTitles: [String: String] = [:]) -> String {
        MemoryOverviewSnapshot.sanitizeExcerpt(raw, pathTitles: pathTitles).text
    }

    static func sanitizeExcerpt(_ raw: String, pathTitles: [String: String] = [:]) -> MemoryOverviewSnapshot.SanitizedExcerpt {
        MemoryOverviewSnapshot.sanitizeExcerpt(raw, pathTitles: pathTitles)
    }

    static func searchSnippet(for memory: ContextMemory, query: String) -> String? {
        guard !query.isEmpty else { return nil }
        for rawLine in memory.text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("# ") else { continue }
            if line.localizedStandardContains(query) {
                return MemoryCardDigest.cleanInlineNoise(
                    line.replacingOccurrences(of: #"^[#>*\-\d.\s]+"#, with: "", options: .regularExpression)
                )
            }
        }
        return nil
    }

    static func categoryDisplayTitle(
        for kind: MemoryOverviewSnapshot.CategoryCard.Kind,
        rawFolderSegment: String
    ) -> String {
        switch kind {
        case .projects: return String(localized: "项目")
        case .people: return String(localized: "人物")
        case .life: return String(localized: "生活")
        case .topics: return String(localized: "专题")
        case .journal: return String(localized: "每日日志")
        case .core: return String(localized: "核心记忆")
        case .custom: return rawFolderSegment
        }
    }

    static func categoryDisplayUnit(
        for kind: MemoryOverviewSnapshot.CategoryCard.Kind,
        count: Int
    ) -> String {
        if count == 1 {
            switch kind {
            case .people: return String(localized: "memory.unit.person.singular", defaultValue: "位")
            case .core: return String(localized: "memory.unit.item.singular", defaultValue: "条")
            default: return String(localized: "memory.unit.note.singular", defaultValue: "篇")
            }
        }
        switch kind {
        case .people: return String(localized: "位")
        case .core: return String(localized: "条")
        default: return String(localized: "篇")
        }
    }

    static func categorySymbol(for kind: MemoryOverviewSnapshot.CategoryCard.Kind) -> String {
        switch kind {
        case .projects: return "folder"
        case .people: return "person"
        case .life: return "heart"
        case .topics: return "book.closed"
        case .journal: return "calendar"
        case .core: return "brain"
        case .custom: return "folder"
        }
    }

    static func flattenedSubtreeRows(
        under folder: MemoryVaultFolderNode,
        baseDepth: Int,
        isExpanded: (String) -> Bool
    ) -> [MemorySubtreeRow] {
        var result: [MemorySubtreeRow] = []

        func walk(_ node: MemoryVaultFolderNode, indentLevel: Int) {
            for sub in node.subfolders {
                let subExpanded = isExpanded(sub.id)
                result.append(.subfolder(sub, subExpanded, indentLevel))
                if subExpanded {
                    walk(sub, indentLevel: indentLevel + 1)
                }
            }
            for (idx, item) in node.directItems.enumerated() {
                result.append(.note(item, indentLevel, idx == 0))
            }
        }

        walk(folder, indentLevel: baseDepth)
        return result
    }

    static func filterFolder(
        _ node: MemoryVaultFolderNode,
        matching query: String
    ) -> MemoryVaultFolderNode? {
        let matchedSubfolders = node.subfolders.compactMap { filterFolder($0, matching: query) }
        let matchedDirect = node.directItems.filter { memory in
            let digest = MemoryCardDigest.cached(for: memory)
            return digest.title.localizedStandardContains(query)
                || memory.text.localizedStandardContains(query)
                || (memory.path?.localizedStandardContains(query) == true)
        }
        let total = matchedDirect.count + matchedSubfolders.reduce(0) { $0 + $1.totalItemCount }
        guard total > 0 else { return nil }
        return MemoryVaultFolderNode(
            id: node.id,
            name: node.name,
            depth: node.depth,
            accentKind: node.accentKind,
            subfolders: matchedSubfolders,
            directItems: matchedDirect,
            totalItemCount: total
        )
    }

    static func collectSubfolderNoteGroups(under node: MemoryVaultFolderNode) -> [MemorySubfolderNoteGroup] {
        var groups: [MemorySubfolderNoteGroup] = []
        if !node.directItems.isEmpty {
            groups.append(MemorySubfolderNoteGroup(id: "direct:\(node.id)", subfolderTitle: nil, notes: node.directItems))
        }
        for sub in node.subfolders {
            let nested = collectFlatNotes(under: sub)
            if !nested.isEmpty {
                groups.append(MemorySubfolderNoteGroup(id: "sub:\(sub.id)", subfolderTitle: sub.name, notes: nested))
            }
        }
        return groups
    }

    private static func collectFlatNotes(under node: MemoryVaultFolderNode) -> [ContextMemory] {
        var items = node.directItems
        for sub in node.subfolders {
            items.append(contentsOf: collectFlatNotes(under: sub))
        }
        return items
    }
}

// MARK: - Tactile Styles, Sheet Surface & Chip Flow Layout

struct MemoryTactileScaleButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.95
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1)
            .animation(reduceMotion ? nil : MemoryMotion.chipPressSpring, value: configuration.isPressed)
    }
}

private struct MemoryV2SheetModifier: ViewModifier {
    let cornerRadius: CGFloat
    let palette: MemoryV2Palette
    var fillOverride: Color? = nil
    var borderOverride: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let resolvedFill = fillOverride ?? palette.sheet
        let resolvedBorder = borderOverride ?? palette.sheetBorder
        content
            .clipShape(shape)
            .background {
                // Keep the ambient shadow strictly on the static sheet backdrop shape
                // while clipping animated inner content cleanly inside the rounded card.
                shape
                    .fill(resolvedFill)
                    .shadow(color: palette.sheetShadow, radius: 10, x: 0, y: 2)
            }
            .overlay {
                if resolvedBorder != .clear {
                    shape
                        .strokeBorder(resolvedBorder, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func memoryV2Sheet(
        cornerRadius: CGFloat = 20,
        palette: MemoryV2Palette,
        fill: Color? = nil,
        border: Color? = nil
    ) -> some View {
        modifier(
            MemoryV2SheetModifier(
                cornerRadius: cornerRadius,
                palette: palette,
                fillOverride: fill,
                borderOverride: border
            )
        )
    }
}

struct MemoryChipFlowLayout: Layout {
    let horizontalAlignment: HorizontalAlignment
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    init(
        horizontalAlignment: HorizontalAlignment = .trailing,
        horizontalSpacing: CGFloat = 6,
        verticalSpacing: CGFloat = 6
    ) {
        self.horizontalAlignment = horizontalAlignment
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let maxWidth = proposedWidth ?? .greatestFiniteMagnitude
        let rows = arrangeRows(maxWidth: maxWidth, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let totalHeight = rows.enumerated().reduce(CGFloat(0)) { acc, pair in
            acc + pair.element.height + (pair.offset > 0 ? verticalSpacing : 0)
        }
        return CGSize(
            width: proposedWidth ?? width,
            height: totalHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width.isFinite ? bounds.width : .greatestFiniteMagnitude
        let rows = arrangeRows(maxWidth: maxWidth, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            let startX: CGFloat
            switch horizontalAlignment {
            case .trailing:
                startX = bounds.maxX - row.width
            case .center:
                startX = bounds.minX + (bounds.width - row.width) / 2
            default:
                startX = bounds.minX
            }
            var x = max(bounds.minX, startX)
            for item in row.items {
                let yOffset = (row.height - item.size.height) / 2
                item.subview.place(
                    at: CGPoint(x: x, y: y + yOffset),
                    proposal: ProposedViewSize(width: item.size.width, height: item.size.height)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem]
        var width: CGFloat
        var height: CGFloat
    }

    private func arrangeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var currentItems: [RowItem] = []
        var currentWidth: CGFloat = 0
        var currentHeight: CGFloat = 0

        for subview in subviews {
            let measured = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            let clampedWidth = min(measured.width, maxWidth)
            let size = CGSize(width: clampedWidth, height: measured.height)
            let nextWidth = currentItems.isEmpty ? size.width : currentWidth + horizontalSpacing + size.width
            if !currentItems.isEmpty && nextWidth > maxWidth {
                rows.append(Row(items: currentItems, width: currentWidth, height: currentHeight))
                currentItems = [RowItem(subview: subview, size: size)]
                currentWidth = size.width
                currentHeight = size.height
            } else {
                currentItems.append(RowItem(subview: subview, size: size))
                currentWidth = nextWidth
                currentHeight = max(currentHeight, size.height)
            }
        }
        if !currentItems.isEmpty {
            rows.append(Row(items: currentItems, width: currentWidth, height: currentHeight))
        }
        return rows
    }
}

// MARK: - Shared Search Bar

struct MemorySearchBarView: View {
    @Binding var query: String
    var isFocused: FocusState<Bool>.Binding
    let colors: MemoryNotebookPalette
    let v2: MemoryV2Palette
    var showsCancelButton: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(colors.secondaryInk.opacity(0.85))
                    .accessibilityHidden(true)

                TextField(
                    "",
                    text: $query,
                    prompt: Text("搜索笔记、项目、人物…")
                        .foregroundStyle(colors.secondaryInk)
                )
                .font(.system(size: 14))
                .foregroundStyle(colors.ink)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                #else
                .textFieldStyle(.plain)
                #endif
                .autocorrectionDisabled(true)
                .focused(isFocused)
                .accessibilityIdentifier("remote.memorySearchField")

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14.5))
                            .foregroundStyle(colors.secondaryInk.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                    .accessibilityIdentifier("remote.memorySearchClear")
                }
            }
            .padding(.horizontal, 13)
            #if os(macOS)
            .frame(height: 36)
            #else
            .frame(height: 38)
            #endif
            .background(v2.searchSurface, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(v2.searchBorder, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }

            if showsCancelButton && (isFocused.wrappedValue || !query.isEmpty) {
                Button("取消") {
                    query = ""
                    isFocused.wrappedValue = false
                }
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(v2.slateInk)
                .buttonStyle(.plain)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : MemoryMotion.subtleFade, value: isFocused.wrappedValue || !query.isEmpty)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote.memorySearchBar")
    }
}

// MARK: - Shared v2 Overview Category Card & Inset Chip Preview

struct MemoryOverviewCategoryCard<PreviewContent: View>: View {
    let card: MemoryOverviewSnapshot.CategoryCard
    let activeChip: MemoryOverviewSnapshot.CategoryCard.Chip?
    let colors: MemoryNotebookPalette
    let v2: MemoryV2Palette
    let onOpenCategory: () -> Void
    let onSelectChip: (String) -> Void
    @ViewBuilder let previewContent: (MemoryOverviewSnapshot.CategoryCard.Chip, MemoryCategoryVisualTone.ModeTokens) -> PreviewContent
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let title = MemoryPresentationHelper.categoryDisplayTitle(for: card.kind, rawFolderSegment: card.rawFolderSegment)
        let unit = MemoryPresentationHelper.categoryDisplayUnit(for: card.kind, count: card.totalCount)
        let symbol = MemoryPresentationHelper.categorySymbol(for: card.kind)
        let tone = card.visualTone.tokens(dark: scheme == .dark)

        VStack(alignment: .leading, spacing: 10) {
            Button(action: onOpenCategory) {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(tone.accentInk.swiftUIColor)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(tone.labelInk.swiftUIColor)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tone.accentInk.swiftUIColor.opacity(0.65))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)

            HStack(alignment: .bottom, spacing: 12) {
                Button(action: onOpenCategory) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(card.totalCount)")
                            .font(.system(size: 26, weight: .semibold))
                            .tracking(-0.5)
                            .monospacedDigit()
                            .foregroundStyle(colors.ink)
                        Text(unit)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(colors.secondaryInk)
                    }
                    .frame(minHeight: 32, alignment: .bottomLeading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title)，共 \(card.totalCount) \(unit)")
                .accessibilityHint(String(localized: "筛选查看该分类"))

                Spacer(minLength: 4)

                if !card.chips.isEmpty {
                    MemoryChipFlowLayout(horizontalAlignment: .trailing, horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(card.chips) { chip in
                            let isSelected = activeChip?.id == chip.id
                            Button {
                                onSelectChip(chip.id)
                            } label: {
                                // Reserve the semibold width invisibly so toggling selection
                                // never shifts neighboring chips onto a different line.
                                ZStack {
                                    Text(chip.label)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                        .hidden()
                                        .accessibilityHidden(true)
                                    Text(chip.label)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? tone.chipSelectedInk.swiftUIColor : colors.ink.opacity(0.84))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5.5)
                                .background(
                                    isSelected ? tone.chipSelectedFill.swiftUIColor : tone.chipFill.swiftUIColor,
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule()
                                        .strokeBorder(
                                            isSelected ? tone.chipSelectedBorder.swiftUIColor : .clear,
                                            lineWidth: 0.65
                                        )
                                }
                            }
                            .buttonStyle(MemoryTactileScaleButtonStyle(pressedScale: 0.945))
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .accessibilityIdentifier("remote.memoryOverviewChip.\(chip.id)")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }

            if let chip = activeChip {
                previewContent(chip, tone)
                    .padding(.top, 2)
                    .clipped()
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.965, anchor: .top)),
                            removal: .opacity.combined(with: .scale(scale: 0.98, anchor: .top))
                        )
                    )
            }
        }
        .padding(.horizontal, 17)
        .padding(.top, 14)
        .padding(.bottom, 15)
        .memoryV2Sheet(
            cornerRadius: 20,
            palette: v2,
            fill: tone.surface.swiftUIColor,
            border: tone.border.swiftUIColor
        )
        .accessibilityIdentifier("remote.memoryOverviewCard.\(card.id)")
    }
}

struct MemoryChipPreviewCardContent: View {
    let chip: MemoryOverviewSnapshot.CategoryCard.Chip
    let tone: MemoryCategoryVisualTone.ModeTokens
    let colors: MemoryNotebookPalette
    let v2: MemoryV2Palette
    var pathTitles: [String: String] = [:]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let cleanedExcerpt = MemoryPresentationHelper.cleanExcerpt(chip.excerpt, pathTitles: pathTitles)

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(chip.fullTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(colors.ink)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let date = chip.dateBadge, !date.isEmpty {
                        Text(date)
                            .font(.system(size: 11, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(colors.secondaryInk)
                    }
                }
                if !cleanedExcerpt.isEmpty {
                    Text(cleanedExcerpt)
                        .font(.system(size: 12))
                        .foregroundStyle(colors.secondaryInk)
                        .lineLimit(2)
                        .lineSpacing(2)
                }
            }
            .id(chip.id)
            .transition(.opacity)
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tone.accentInk.swiftUIColor)
                .frame(width: 24, height: 24)
                .background(tone.chipFill.swiftUIColor, in: Circle())
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            shape
                .fill(v2.insetPreviewFill)
                .shadow(color: v2.insetPreviewShadow, radius: 4, x: 0, y: 1)
        }
        .overlay {
            shape
                .strokeBorder(tone.border.swiftUIColor, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .contentShape(shape)
    }
}

// MARK: - Shared Directory Row Content & Folder Header

struct MemoryDirectoryNoteRowContent: View {
    let memory: ContextMemory
    let query: String
    let pathTitles: [String: String]
    let colors: MemoryNotebookPalette
    var isSelected: Bool = false
    var isHovered: Bool = false

    var body: some View {
        let matchedSnippet = MemoryPresentationHelper.searchSnippet(for: memory, query: query)
        let digest = MemoryCardDigest.cached(for: memory)
        let rawExcerpt = matchedSnippet ?? digest.highlights.first
        let sanitized = rawExcerpt.map { MemoryPresentationHelper.sanitizeExcerpt($0, pathTitles: pathTitles) }
        let excerpt = sanitized?.text
        let dateBadge = digest.dateBadge ?? sanitized?.extractedDateBadge

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(digest.title)
                    .font(.system(size: 14.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? colors.ink : colors.ink.opacity(0.92))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let date = dateBadge, !date.isEmpty {
                    Text(date)
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryInk.opacity(0.75))
                }
            }
            if let excerpt, !excerpt.isEmpty {
                Text(excerpt)
                    .font(.system(size: 13))
                    .foregroundStyle(colors.secondaryInk)
                    .lineLimit(2)
                    .lineSpacing(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(MoMoPalette.activeFill)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            } else if isHovered {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(MoMoPalette.hoverFill)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            }
        }
        .contentShape(Rectangle())
    }
}

struct MemoryVaultFolderHeaderRow: View {
    let node: MemoryVaultFolderNode
    let isExpanded: Bool
    let accentColor: Color
    let v2: MemoryV2Palette
    let onToggle: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = MemoryNotebookPalette(scheme: scheme)
        let isRoot = node.depth == 0
        let rootKind = MemoryOverviewSnapshot.categoryKind(forRootSegment: node.id)
        let rootSymbol = MemoryPresentationHelper.categorySymbol(for: rootKind)
        let unit = MemoryPresentationHelper.categoryDisplayUnit(for: rootKind, count: node.totalItemCount)

        Button(action: onToggle) {
            if isRoot {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(colors.secondaryInk.opacity(0.78))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 14)
                        .accessibilityHidden(true)

                    Image(systemName: rootSymbol)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(accentColor)
                        .frame(width: 24, height: 24)
                        .background(v2.subbarSurface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .accessibilityHidden(true)

                    Text(node.name)
                        .font(.system(size: 15.5, weight: .semibold))
                        .tracking(-0.2)
                        .foregroundStyle(colors.ink)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Text("\(node.totalItemCount)")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryInk)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(v2.subbarSurface, in: Capsule())
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                .contentShape(Rectangle())
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(colors.secondaryInk.opacity(0.78))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 11)
                        .accessibilityHidden(true)

                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(accentColor)
                        .accessibilityHidden(true)

                    Text(node.name)
                        .font(.system(size: 13, weight: .semibold))
                        .tracking(-0.1)
                        .foregroundStyle(colors.ink.opacity(0.86))
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Text("\(node.totalItemCount)")
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryInk.opacity(0.78))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .background(v2.subbarSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 12)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(node.name)，\(node.totalItemCount) \(unit)")
        .accessibilityHint(isExpanded ? String(localized: "点击折叠文件夹") : String(localized: "点击展开文件夹"))
        .accessibilityIdentifier("remote.memoryFolder.\(node.id)")
    }
}

// MARK: - Shared Learned Preferences Row, Directory Cards & Category Detail Sections

struct MemoryLearnedPreferencesRowContent: View {
    let activeCount: Int?
    let colors: MemoryNotebookPalette
    var isSelected: Bool = false
    var isHovered: Bool = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("学到的偏好", bundle: AppLanguage.resourceBundle)
                .font(.system(size: 14.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? colors.ink : colors.ink.opacity(0.92))
                .lineLimit(1)
            Spacer(minLength: 6)
            if let activeCount, activeCount > 0 {
                Text("\(activeCount)")
                    .font(.system(size: 11.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(colors.secondaryInk.opacity(0.82))
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(colors.secondaryInk.opacity(0.5))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(MoMoPalette.activeFill)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            } else if isHovered {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(MoMoPalette.hoverFill)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            }
        }
        .contentShape(Rectangle())
    }
}

struct MemoryDirectorySectionHeader: View {
    let showsExpandToggle: Bool
    let allFoldersExpanded: Bool
    let showsTopSpacingForOverview: Bool
    let colors: MemoryNotebookPalette
    let v2: MemoryV2Palette
    let onToggleAll: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("全部目录")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(colors.secondaryInk)
            Spacer(minLength: 8)
            if showsExpandToggle {
                Button(action: onToggleAll) {
                    Text(allFoldersExpanded ? String(localized: "全部折叠") : String(localized: "全部展开"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(v2.slateInk)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(v2.subbarSurface, in: Capsule())
                        .contentTransition(.opacity)
                }
                .buttonStyle(MemoryTactileScaleButtonStyle(pressedScale: 0.94))
                .accessibilityIdentifier("remote.memoryToggleAllFolders")
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, showsTopSpacingForOverview ? 8 : 2)
    }
}

struct MemoryNotesSheetCard<RowContent: View>: View {
    let notes: [ContextMemory]
    let cornerRadius: CGFloat
    let colors: MemoryNotebookPalette
    let v2: MemoryV2Palette
    @ViewBuilder let rowContent: (ContextMemory) -> RowContent

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(notes.enumerated()), id: \.element.id) { idx, memory in
                VStack(alignment: .leading, spacing: 0) {
                    if idx > 0 {
                        Divider()
                            .overlay(colors.line.opacity(0.45))
                            .padding(.horizontal, 16)
                    }
                    rowContent(memory)
                }
            }
        }
        .padding(.vertical, 4)
        .memoryV2Sheet(cornerRadius: cornerRadius, palette: v2)
    }
}

struct MemoryVaultRootFolderCard<LearnedRow: View, NoteRow: View>: View {
    let rootFolder: MemoryVaultFolderNode
    let showHeader: Bool
    let isExpanded: Bool
    let isFolderExpanded: (String) -> Bool
    let showLearnedRow: Bool
    let colors: MemoryNotebookPalette
    let v2: MemoryV2Palette
    let onToggleFolder: (String) -> Void
    @ViewBuilder let learnedRow: () -> LearnedRow
    @ViewBuilder let noteRow: (ContextMemory) -> NoteRow
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let childRows = isExpanded
            ? MemoryPresentationHelper.flattenedSubtreeRows(
                under: rootFolder,
                baseDepth: showHeader ? 1 : 0,
                isExpanded: isFolderExpanded
            )
            : []
        let rootKind = MemoryOverviewSnapshot.categoryKind(forRootSegment: rootFolder.id)
        let rootAccent = MemoryCategoryVisualTone.tone(for: rootKind).tokens(dark: scheme == .dark).accentInk.swiftUIColor

        VStack(alignment: .leading, spacing: 0) {
            if showHeader {
                MemoryVaultFolderHeaderRow(
                    node: rootFolder,
                    isExpanded: isExpanded,
                    accentColor: rootAccent,
                    v2: v2,
                    onToggle: { onToggleFolder(rootFolder.id) }
                )
            }

            if isExpanded {
                // Use an eager VStack inside each folder card (never nest LazyVStack
                // inside an outer LazyVStack on the same scroll axis, which breaks
                // SwiftUI height estimation and causes overlapping rows).
                VStack(alignment: .leading, spacing: 0) {
                    if showHeader && (!childRows.isEmpty || showLearnedRow) {
                        Divider()
                            .overlay(colors.line.opacity(0.55))
                            .padding(.horizontal, 16)
                    }
                    if showLearnedRow {
                        learnedRow()
                        if !childRows.isEmpty {
                            Divider()
                                .overlay(colors.line.opacity(0.45))
                                .padding(.horizontal, 16)
                        }
                    }
                    ForEach(Array(childRows.enumerated()), id: \.element.id) { idx, row in
                        VStack(alignment: .leading, spacing: 0) {
                            switch row {
                            case let .subfolder(subNode, expandedSub, indentLevel):
                                MemoryVaultFolderHeaderRow(
                                    node: subNode,
                                    isExpanded: expandedSub,
                                    accentColor: rootAccent,
                                    v2: v2,
                                    onToggle: { onToggleFolder(subNode.id) }
                                )
                                .padding(.top, idx > 0 ? 8 : 6)
                                .padding(.bottom, 2)
                                .padding(.leading, CGFloat(max(0, indentLevel - 1)) * 8)

                            case let .note(memory, indentLevel, isFirstInGroup):
                                if idx > 0 && !isFirstInGroup {
                                    Divider()
                                        .overlay(colors.line.opacity(0.45))
                                        .padding(.leading, 16 + CGFloat(max(0, indentLevel - 1)) * 8)
                                        .padding(.trailing, 16)
                                }
                                noteRow(memory)
                                    .padding(.leading, CGFloat(max(0, indentLevel - 1)) * 8)
                            }
                        }
                    }
                }
                .padding(.bottom, 4)
                .clipped()
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .top)),
                        removal: .opacity
                    )
                )
            }
        }
        .padding(.vertical, showHeader ? 3 : 6)
        .memoryV2Sheet(cornerRadius: 20, palette: v2)
    }
}

struct MemoryCategorySubfolderSections<RowContent: View>: View {
    let folder: MemoryVaultFolderNode
    let kind: MemoryOverviewSnapshot.CategoryCard.Kind
    let tone: MemoryCategoryVisualTone.ModeTokens
    let colors: MemoryNotebookPalette
    let v2: MemoryV2Palette
    @ViewBuilder let rowContent: (ContextMemory) -> RowContent

    var body: some View {
        if !folder.directItems.isEmpty {
            MemoryNotesSheetCard(
                notes: folder.directItems,
                cornerRadius: 18,
                colors: colors,
                v2: v2,
                rowContent: rowContent
            )
        }

        ForEach(folder.subfolders) { sub in
            let subUnit = MemoryPresentationHelper.categoryDisplayUnit(for: kind, count: sub.totalItemCount)
            let subGroups = MemoryPresentationHelper.collectSubfolderNoteGroups(under: sub)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(tone.accentInk.swiftUIColor)
                        .accessibilityHidden(true)
                    Text(sub.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(tone.labelInk.swiftUIColor)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text("\(sub.totalItemCount) \(subUnit)")
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(colors.secondaryInk)
                }
                .padding(.horizontal, 6)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(subGroups.enumerated()), id: \.element.id) { groupIdx, group in
                        if let nestedTitle = group.subfolderTitle {
                            HStack(spacing: 6) {
                                Image(systemName: "folder")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(tone.accentInk.swiftUIColor)
                                    .accessibilityHidden(true)
                                Text(nestedTitle)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(colors.ink.opacity(0.84))
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text("\(group.notes.count)")
                                    .font(.system(size: 11))
                                    .monospacedDigit()
                                    .foregroundStyle(colors.secondaryInk)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(v2.subbarSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .padding(.horizontal, 12)
                            .padding(.top, groupIdx > 0 ? 10 : 8)
                            .padding(.bottom, 2)
                        }

                        ForEach(Array(group.notes.enumerated()), id: \.element.id) { idx, memory in
                            if idx > 0 {
                                Divider()
                                    .overlay(colors.line.opacity(0.45))
                                    .padding(.horizontal, 16)
                            }
                            rowContent(memory)
                        }
                    }
                }
                .padding(.vertical, 4)
                .memoryV2Sheet(cornerRadius: 18, palette: v2)
            }
        }
    }
}
