import SwiftUI
import MoMoAgentClient
import MoMoContracts

@MainActor @Observable
final class RemoteMemoryProjection {
    struct Input: Equatable, Sendable {
        let memories: [ContextMemory]
        let query: String
        let referenceDay: Date
    }

    private(set) var tree: MemoryVaultTree = .empty
    private(set) var visibleTree: MemoryVaultTree = .empty
    private(set) var overview: MemoryOverviewSnapshot = .empty
    private(set) var isLoading = false
    @ObservationIgnored private var loadedInput: Input?
    @ObservationIgnored private var generation = UUID()

    func update(_ input: Input) async {
        let owner = UUID()
        generation = owner
        guard loadedInput != input else { isLoading = false; return }
        isLoading = true
        defer { if generation == owner { isLoading = false } }
        let sameMemories = loadedInput?.memories == input.memories
        let sameReferenceDay = loadedInput?.referenceDay == input.referenceDay
        let cachedTree = sameMemories ? tree : nil
        let cachedOverview = (sameMemories && sameReferenceDay) ? overview : nil
        // Sorting, overview aggregation, and searching can parse every notebook; never do this in View.body.
        let worker = Task.detached(priority: .userInitiated) { () -> (MemoryVaultTree, MemoryVaultTree, MemoryOverviewSnapshot)? in
            guard !Task.isCancelled else { return nil }
            let tree = cachedTree ?? MemoryVaultTree.build(from: input.memories)
            guard !Task.isCancelled else { return nil }
            let overview = cachedOverview ?? MemoryOverviewSnapshot.build(
                from: input.memories,
                referenceDate: input.referenceDay
            )
            guard !Task.isCancelled else { return nil }
            let visible = tree.filtered(matching: input.query)
            return Task.isCancelled ? nil : (tree, visible, overview)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard let result, !Task.isCancelled, generation == owner else { return }
        tree = result.0
        visibleTree = result.1
        overview = result.2
        loadedInput = input
    }
}

private struct MemoryV2Palette {
    let scheme: ColorScheme
    private var dark: Bool { scheme == .dark }

    var canvas: Color {
        dark ? Self.rgb(0x111112) : Self.rgb(0xF6F6F4)
    }

    var sheet: Color {
        dark ? Self.rgb(0x1A1A1C) : Color.white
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

    var dotEmpty: Color {
        dark ? Self.rgb(0x2A2A2D) : Self.rgb(0xE7E6E2)
    }

    var searchSurface: Color {
        dark ? Self.rgb(0x1E1E21) : Self.rgb(0xECEBE7)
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

private extension MemorySRGBColorToken {
    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: opacity)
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
            .background {
                // Keep the ambient shadow strictly on the static sheet backdrop shape.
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

private extension View {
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

private struct MemoryChipFlowLayout: Layout {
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
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        let rows = arrangeRows(maxWidth: maxWidth, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let totalHeight = rows.enumerated().reduce(CGFloat(0)) { acc, pair in
            acc + pair.element.height + (pair.offset > 0 ? verticalSpacing : 0)
        }
        return CGSize(
            width: proposal.width ?? width,
            height: totalHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrangeRows(maxWidth: bounds.width, subviews: subviews)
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

struct RemoteMemoryView: View {
    private struct ChipSelection: Equatable {
        let categoryID: String
        let chipID: String
    }

    let sync: PhoneContextSync
    var taskStore: RemoteTaskStore? = nil
    var learnedPreferencesRefreshToken: Int = 0
    @Binding var notebookTarget: String?
    var allowsAutoRefresh: () -> Bool = { true }
    var onSelectBriefingCard: ((DreamBriefingCard) -> Void)? = nil
    @State private var forgetting: ContextMemory?
    @State private var searchQuery = ""
    @State private var expandedFolderIDs: Set<String>? = nil
    @State private var selectedCategoryID: String? = nil
    @State private var selectedChip: ChipSelection? = nil
    @State private var projection = RemoteMemoryProjection()
    @State private var learnedPreferencesActiveCount: Int? = nil
    @State private var referenceDay: Date = Calendar.autoupdatingCurrent.startOfDay(for: Date())
    @FocusState private var searchFieldFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var vaultTree: MemoryVaultTree {
        projection.tree
    }

    private var overview: MemoryOverviewSnapshot {
        projection.overview
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var visibleTree: MemoryVaultTree {
        projection.visibleTree
    }

    private var activeFilteredFolder: MemoryVaultFolderNode? {
        guard trimmedQuery.isEmpty, let selectedCategoryID else { return nil }
        return visibleTree.rootFolders.first {
            $0.id.caseInsensitiveCompare(selectedCategoryID) == .orderedSame
        }
    }

    private var displayedRootFolders: [MemoryVaultFolderNode] {
        if let activeFilteredFolder {
            return [activeFilteredFolder]
        }
        return visibleTree.rootFolders
    }

    private var showsSingleFlatCoreOnly: Bool {
        visibleTree.rootItems.isEmpty
            && visibleTree.rootFolders.count == 1
            && visibleTree.rootFolders[0].id == "core"
            && visibleTree.rootFolders[0].subfolders.isEmpty
    }

    private var showsOverviewSections: Bool {
        trimmedQuery.isEmpty
            && activeFilteredFolder == nil
            && (!overview.categories.isEmpty || !overview.recencyThreads.isEmpty)
    }

    private var allFoldersExpanded: Bool {
        let current = expandedFolderIDs ?? vaultTree.defaultExpandedFolderIDs
        return !vaultTree.allFolderIDs.isEmpty && vaultTree.allFolderIDs.isSubset(of: current)
    }

    private func toggleAllFolders() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            if allFoldersExpanded {
                expandedFolderIDs = []
            } else {
                expandedFolderIDs = vaultTree.allFolderIDs
            }
        }
    }

    private func isFolderExpanded(_ folderID: String) -> Bool {
        if !trimmedQuery.isEmpty {
            return true
        }
        if let activeFilteredFolder,
           folderID.caseInsensitiveCompare(activeFilteredFolder.id) == .orderedSame {
            return true
        }
        let current = expandedFolderIDs ?? vaultTree.defaultExpandedFolderIDs
        return current.contains(folderID)
    }

    private func toggleFolder(_ folderID: String) {
        var current = expandedFolderIDs ?? vaultTree.defaultExpandedFolderIDs
        if current.contains(folderID) {
            current.remove(folderID)
        } else {
            current.insert(folderID)
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            expandedFolderIDs = current
        }
    }

    private func toggleCategoryFilter(_ categoryID: String) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            if selectedCategoryID?.caseInsensitiveCompare(categoryID) == .orderedSame {
                selectedCategoryID = nil
            } else {
                selectedCategoryID = categoryID
                selectedChip = nil
            }
        }
    }

    private func toggleChipSelection(categoryID: String, chipID: String) {
        let candidate = ChipSelection(categoryID: categoryID, chipID: chipID)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            selectedChip = selectedChip == candidate ? nil : candidate
        }
    }

    private func categoryDisplayTitle(for card: MemoryOverviewSnapshot.CategoryCard) -> String {
        switch card.kind {
        case .projects: return String(localized: "项目")
        case .people: return String(localized: "人物")
        case .life: return String(localized: "生活")
        case .topics: return String(localized: "专题")
        case .journal: return String(localized: "每日日志")
        case .core: return String(localized: "核心记忆")
        case .custom: return card.rawFolderSegment
        }
    }

    private func refreshReferenceDayIfNeeded() {
        let today = Calendar.autoupdatingCurrent.startOfDay(for: Date())
        if referenceDay != today {
            referenceDay = today
        }
    }

    private func categoryDisplayUnit(for kind: MemoryOverviewSnapshot.CategoryCard.Kind, count: Int) -> String {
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

    private func categorySymbol(for kind: MemoryOverviewSnapshot.CategoryCard.Kind) -> String {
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

    private func recencyBadgeText(for thread: MemoryOverviewSnapshot.RecencyThread) -> String {
        if thread.activeDayCount > 1 {
            return String(localized: "活跃 \(thread.activeDayCount) 天")
        }
        if thread.daysSinceLastActive == 0 {
            return String(localized: "今天")
        }
        if thread.daysSinceLastActive == 1 {
            return String(localized: "昨天")
        }
        return String(localized: "\(thread.daysSinceLastActive) 天前")
    }

    private func searchSnippet(for memory: ContextMemory, query: String) -> String? {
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

    var body: some View {
        let colors = MemoryNotebookPalette(scheme: scheme)
        let v2 = MemoryV2Palette(scheme: scheme)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: visibleTree.isEmpty ? 16 : 12) {
                if !vaultTree.isEmpty || !searchQuery.isEmpty {
                    memorySearchBar(colors: colors, v2: v2)
                }

                if sync.hasLegacyChanges {
                    Text("旧版待同步修改已保留，请核对当前记忆后重新修改。")
                        .phoneText(.metadata)
                        .foregroundStyle(colors.secondaryInk)
                        .padding(.horizontal, 4)
                }
                if let failure = sync.failure {
                    Text(failure)
                        .phoneText(.metadata)
                        .foregroundStyle(MoMoPalette.failure)
                        .padding(.horizontal, 4)
                }

                if visibleTree.isEmpty {
                    if taskStore != nil && showsLearnedPreferencesRow {
                        learnedPreferencesDirectoryRow(colors: colors)
                            .memoryV2Sheet(cornerRadius: 20, palette: v2)
                    }
                    ContentUnavailableView {
                        Label(
                            vaultTree.isEmpty ? String(localized: "还没有记忆") : String(localized: "没有匹配的笔记"),
                            systemImage: vaultTree.isEmpty ? "brain" : "magnifyingglass"
                        )
                    } description: {
                        Text(
                            vaultTree.isEmpty
                                ? (sync.isSyncing || projection.isLoading ? String(localized: "正在读取记忆…") : String(localized: "下拉即可同步记忆。"))
                                : String(localized: "试试其他关键词。")
                        )
                    }
                    .accessibilityIdentifier("remote.memoryEmpty")
                    syncStatusFooter
                        .padding(.horizontal, 4)
                } else {
                    if let filteredFolder = activeFilteredFolder {
                        categoryFilterBar(for: filteredFolder, colors: colors, v2: v2)
                    } else if showsOverviewSections {
                        if !overview.categories.isEmpty {
                            VStack(alignment: .leading, spacing: 11) {
                                ForEach(overview.categories) { card in
                                    overviewCategoryCard(card, colors: colors, v2: v2)
                                }
                            }
                        }

                        if !overview.recencyThreads.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("近期在意")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(colors.secondaryInk)
                                    .padding(.horizontal, 4)
                                    .padding(.top, overview.categories.isEmpty ? 0 : 6)

                                recencyThreadsCard(overview.recencyThreads, colors: colors, v2: v2)
                            }
                        }

                        Text("全部目录")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(colors.secondaryInk)
                            .padding(.horizontal, 4)
                            .padding(.top, 8)
                    }

                    if activeFilteredFolder == nil && !visibleTree.rootItems.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(visibleTree.rootItems.enumerated()), id: \.element.id) { idx, memory in
                                VStack(alignment: .leading, spacing: 0) {
                                    if idx > 0 {
                                        Divider()
                                            .overlay(colors.line.opacity(0.45))
                                            .padding(.horizontal, 16)
                                    }
                                    directoryNoteRow(memory, colors: colors)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .memoryV2Sheet(cornerRadius: 20, palette: v2)
                    }

                    let hasCoreFolder = displayedRootFolders.contains(where: { $0.id == "core" })
                    if activeFilteredFolder == nil && taskStore != nil && showsLearnedPreferencesRow && !hasCoreFolder {
                        learnedPreferencesDirectoryRow(colors: colors)
                            .padding(.vertical, 2)
                            .memoryV2Sheet(cornerRadius: 20, palette: v2)
                    }

                    ForEach(displayedRootFolders) { rootFolder in
                        let showHeader = !showsSingleFlatCoreOnly && activeFilteredFolder == nil
                        let expanded = !showHeader || isFolderExpanded(rootFolder.id)
                        let childRows = expanded ? flattenedSubtreeRows(under: rootFolder, baseDepth: (showHeader || activeFilteredFolder != nil) ? 1 : 0) : []
                        let showLearnedHere = taskStore != nil && showsLearnedPreferencesRow && rootFolder.id == "core"

                        VStack(alignment: .leading, spacing: 0) {
                            if showHeader {
                                VaultFolderHeaderRow(
                                    node: rootFolder,
                                    isExpanded: expanded,
                                    onToggle: { toggleFolder(rootFolder.id) }
                                )
                                if expanded && (!childRows.isEmpty || showLearnedHere) {
                                    Divider()
                                        .overlay(colors.line.opacity(0.55))
                                        .padding(.horizontal, 16)
                                }
                            }

                            if expanded {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    if showLearnedHere {
                                        learnedPreferencesDirectoryRow(colors: colors)
                                            .padding(.leading, showHeader ? 10 : 0)
                                        if !childRows.isEmpty {
                                            Divider()
                                                .overlay(colors.line.opacity(0.45))
                                                .padding(.leading, 16 + (showHeader ? 10 : 0))
                                                .padding(.trailing, 16)
                                        }
                                    }
                                    ForEach(Array(childRows.enumerated()), id: \.element.id) { idx, row in
                                        VStack(alignment: .leading, spacing: 0) {
                                            switch row {
                                            case let .subfolder(subNode, expandedSub, indentLevel):
                                                VaultFolderHeaderRow(
                                                    node: subNode,
                                                    isExpanded: expandedSub,
                                                    onToggle: { toggleFolder(subNode.id) }
                                                )
                                                .padding(.top, idx > 0 ? 8 : 4)
                                                .padding(.leading, CGFloat(max(0, indentLevel - 1)) * 12 + (showHeader ? 8 : 0))

                                            case let .note(memory, indentLevel, isFirstInGroup):
                                                if idx > 0 && !isFirstInGroup {
                                                    Divider()
                                                        .overlay(colors.line.opacity(0.45))
                                                        .padding(.leading, 16 + CGFloat(max(0, indentLevel - 1)) * 12 + (showHeader ? 8 : 0))
                                                        .padding(.trailing, 16)
                                                }
                                                directoryNoteRow(memory, colors: colors)
                                                    .padding(.leading, CGFloat(max(0, indentLevel - 1)) * 12 + (showHeader ? 8 : 0))
                                            }
                                        }
                                    }
                                }
                                .padding(.bottom, 4)
                            }
                        }
                        .padding(.vertical, showHeader ? 4 : 6)
                        .memoryV2Sheet(cornerRadius: 20, palette: v2)
                    }

                    syncStatusFooter
                        .padding(.horizontal, 6)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.immediately)
        .phoneSoftTopEdge()
        .refreshable {
            await sync.refreshMemories()
        }
        .background(v2.canvas.ignoresSafeArea())
        .tint(colors.ink)
        .navigationTitle("记忆")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(v2.canvas, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            if !showsSingleFlatCoreOnly && !vaultTree.allFolderIDs.isEmpty && trimmedQuery.isEmpty && activeFilteredFolder == nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(allFoldersExpanded ? String(localized: "全部折叠") : String(localized: "全部展开"),
                           systemImage: allFoldersExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical") {
                        toggleAllFolders()
                    }
                }
            }
        }
        .navigationDestination(item: $notebookTarget) { id in
            RemoteMemoryDetail(sync: sync, taskStore: taskStore, memoryID: id)
        }
        .alert(forgetting?.kind == "person" ? String(localized: "删除该人物档案？") : String(localized: "忘记这条记忆？"), isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })) {
            if let memory = forgetting {
                Button(memory.kind == "person" ? String(localized: "删除") : String(localized: "忘记"), role: .destructive) { Task { await sync.forget(memory) }; forgetting = nil }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(forgetting?.kind == "person"
                 ? String(localized: "删除人物笔记和 Mac 上明确关联的非本人声纹。未关联的声纹保留。")
                 : String(localized: "连接 Mac 后删除这条记忆。原始录音与聊天记录仍保留。"))
        }
        .task {
            guard allowsAutoRefresh() else { return }
            await sync.refreshMemories(minimumInterval: 10)
        }
        .task(id: RemoteMemoryProjection.Input(memories: sync.memories, query: trimmedQuery, referenceDay: referenceDay)) {
            await projection.update(.init(memories: sync.memories, query: trimmedQuery, referenceDay: referenceDay))
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            refreshReferenceDayIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                refreshReferenceDayIfNeeded()
            }
        }
        .onChange(of: projection.tree) { _, updatedTree in
            if let selectedCategoryID,
               !updatedTree.rootFolders.contains(where: { $0.id.caseInsensitiveCompare(selectedCategoryID) == .orderedSame }) {
                self.selectedCategoryID = nil
            }
            if let selectedChip,
               !updatedTree.flatOrderedItems.contains(where: { $0.id == selectedChip.chipID }) {
                self.selectedChip = nil
            }
        }
        .task(id: "\(taskStore.map { ObjectIdentifier($0).debugDescription } ?? "none")|\(learnedPreferencesRefreshToken)") {
            guard allowsAutoRefresh(), let store = taskStore else { return }
            if let fetched = try? await store.fetchLearnedPreferences(minimumInterval: 30) {
                learnedPreferencesActiveCount = fetched.counts.active
            }
        }
    }

    @ViewBuilder
    private func memorySearchBar(
        colors: MemoryNotebookPalette,
        v2: MemoryV2Palette
    ) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(colors.secondaryInk.opacity(0.85))
                    .accessibilityHidden(true)

                TextField(
                    "",
                    text: $searchQuery,
                    prompt: Text("搜索笔记、项目、人物…")
                        .foregroundStyle(colors.secondaryInk.opacity(0.78))
                )
                .font(.system(size: 14.5))
                .foregroundStyle(colors.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(.search)
                .focused($searchFieldFocused)
                .accessibilityIdentifier("remote.memorySearchField")

                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(colors.secondaryInk.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                    .accessibilityIdentifier("remote.memorySearchClear")
                }
            }
            .padding(.horizontal, 13)
            .frame(height: 38)
            .background(v2.searchSurface, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(v2.searchBorder, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }

            if searchFieldFocused || !searchQuery.isEmpty {
                Button("取消") {
                    searchQuery = ""
                    searchFieldFocused = false
                }
                .font(.system(size: 14.5, weight: .regular))
                .foregroundStyle(v2.slateInk)
                .buttonStyle(.plain)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: searchFieldFocused || !searchQuery.isEmpty)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote.memorySearchBar")
    }

    @ViewBuilder
    private func overviewCategoryCard(
        _ card: MemoryOverviewSnapshot.CategoryCard,
        colors: MemoryNotebookPalette,
        v2: MemoryV2Palette
    ) -> some View {
        let title = categoryDisplayTitle(for: card)
        let unit = categoryDisplayUnit(for: card.kind, count: card.totalCount)
        let symbol = categorySymbol(for: card.kind)
        let tone = card.visualTone.tokens(dark: scheme == .dark)
        let activeChip: MemoryOverviewSnapshot.CategoryCard.Chip? = {
            guard let selectedChip, selectedChip.categoryID == card.id else { return nil }
            return card.chips.first(where: { $0.id == selectedChip.chipID })
        }()

        VStack(alignment: .leading, spacing: 10) {
            Button {
                toggleCategoryFilter(card.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(tone.accentInk.swiftUIColor)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(tone.labelInk.swiftUIColor)
                    Spacer(minLength: 8)
                    Circle()
                        .fill(tone.indicatorDot.swiftUIColor)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(alignment: .bottom, spacing: 12) {
                Button {
                    toggleCategoryFilter(card.id)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(card.totalCount)")
                            .font(.system(size: 25, weight: .semibold))
                            .tracking(-0.5)
                            .monospacedDigit()
                            .foregroundStyle(colors.ink)
                        Text("\(unit) ›")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(colors.secondaryInk.opacity(0.76))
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
                                toggleChipSelection(categoryID: card.id, chipID: chip.id)
                            } label: {
                                Text(chip.label)
                                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? tone.chipSelectedInk.swiftUIColor : colors.ink.opacity(0.84))
                                    .lineLimit(1)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5.5)
                                    .background(
                                        isSelected ? tone.chipSelectedFill.swiftUIColor : tone.chipFill.swiftUIColor,
                                        in: Capsule()
                                    )
                                    .overlay {
                                        if isSelected {
                                            Capsule()
                                                .strokeBorder(tone.chipSelectedBorder.swiftUIColor, lineWidth: 0.6)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .accessibilityIdentifier("remote.memoryOverviewChip.\(chip.id)")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }

            if let chip = activeChip {
                VStack(alignment: .leading, spacing: 0) {
                    Divider()
                        .overlay(tone.border.swiftUIColor)
                        .padding(.bottom, 9)

                    NavigationLink {
                        RemoteMemoryDetail(sync: sync, taskStore: taskStore, memoryID: chip.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(chip.fullTitle)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(colors.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                if let date = chip.dateBadge, !date.isEmpty {
                                    Text(date)
                                        .font(.system(size: 11, weight: .regular))
                                        .monospacedDigit()
                                        .foregroundStyle(colors.secondaryInk.opacity(0.75))
                                }
                            }
                            if !chip.excerpt.isEmpty {
                                Text(chip.excerpt)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(colors.secondaryInk)
                                    .lineLimit(2)
                                    .lineSpacing(2)
                            }
                            HStack(spacing: 3) {
                                Text("查看全文")
                                    .font(.system(size: 12, weight: .medium))
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(tone.accentInk.swiftUIColor)
                            .padding(.top, 1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("remote.memoryOverviewPreview.\(chip.id)")
                }
                .transition(.opacity)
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

    @ViewBuilder
    private func recencyThreadsCard(
        _ threads: [MemoryOverviewSnapshot.RecencyThread],
        colors: MemoryNotebookPalette,
        v2: MemoryV2Palette
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(threads.enumerated()), id: \.element.id) { idx, thread in
                if idx > 0 {
                    Divider()
                        .overlay(colors.line.opacity(0.45))
                }
                NavigationLink {
                    RemoteMemoryDetail(sync: sync, taskStore: taskStore, memoryID: thread.id)
                } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(thread.title)
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(colors.ink)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            HStack(spacing: 3) {
                                Text(recencyBadgeText(for: thread))
                                    .font(.system(size: 11.5, weight: .regular))
                                    .monospacedDigit()
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9.5, weight: .medium))
                            }
                            .foregroundStyle(colors.secondaryInk.opacity(0.76))
                        }

                        if !thread.subtitle.isEmpty {
                            Text(thread.subtitle)
                                .font(.system(size: 12.5))
                                .foregroundStyle(colors.secondaryInk)
                                .lineLimit(1)
                                .padding(.top, 4)
                        }

                        HStack(spacing: 5) {
                            ForEach(Array(thread.activeDays.enumerated()), id: \.offset) { _, isActive in
                                Circle()
                                    .fill(
                                        isActive
                                            ? (thread.accent == .slate ? v2.slateInk : colors.ink.opacity(0.72))
                                            : v2.dotEmpty
                                    )
                                    .frame(width: 7, height: 7)
                            }
                        }
                        .padding(.top, 9)
                        .accessibilityHidden(true)
                    }
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(thread.title)，近 \(overview.activeDaysWindow) 天内活跃 \(thread.activeDayCount) 天")
                .accessibilityIdentifier("remote.memoryRecencyRow.\(thread.id)")
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 6)
        .memoryV2Sheet(cornerRadius: 20, palette: v2)
        .accessibilityIdentifier("remote.memoryRecencyCard")
    }

    private func categoryFilterBar(
        for folder: MemoryVaultFolderNode,
        colors: MemoryNotebookPalette,
        v2: MemoryV2Palette
    ) -> some View {
        let folderKind = MemoryOverviewSnapshot.categoryKind(forRootSegment: folder.id)
        let tone = MemoryCategoryVisualTone.tone(for: folderKind).tokens(dark: scheme == .dark)

        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(tone.accentInk.swiftUIColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(folder.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.ink)
                Text("\(folder.totalItemCount)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(colors.secondaryInk)
            }
            Spacer(minLength: 8)
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                    selectedCategoryID = nil
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("返回全部")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(tone.chipSelectedInk.swiftUIColor)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(tone.chipSelectedFill.swiftUIColor, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("remote.memoryCategoryFilterClear")
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote.memoryCategoryFilterBar")
    }

    private var showsLearnedPreferencesRow: Bool {
        trimmedQuery.isEmpty
            || String(localized: "学到的偏好", bundle: AppLanguage.resourceBundle).localizedStandardContains(trimmedQuery)
    }

    private func learnedPreferencesDirectoryRow(colors: MemoryNotebookPalette) -> some View {
        NavigationLink {
            LearnedPreferencesView(
                store: taskStore,
                refreshTrigger: learnedPreferencesRefreshToken,
                onActiveCountChanged: { learnedPreferencesActiveCount = $0 }
            )
            .navigationTitle(Text("学到的偏好", bundle: AppLanguage.resourceBundle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                Text("学到的偏好", bundle: AppLanguage.resourceBundle)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(colors.ink.opacity(0.92))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let count = learnedPreferencesActiveCount, count > 0 {
                    Text("\(count)")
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("remote.memoryRow.learnedPreferences")
    }

    private static func cleanExcerpt(_ raw: String) -> String {
        // Strip [[path/to/note.md]] wiki-links down to clean readable names
        let regex = try? NSRegularExpression(pattern: #"\[\[([^\]]+)\]\]"#)
        let ns = raw as NSString
        var output = raw
        if let regex {
            let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges > 1 else { continue }
                let inner = ns.substring(with: match.range(at: 1))
                let display = inner
                    .components(separatedBy: "|").last?
                    .components(separatedBy: "/").last?
                    .replacingOccurrences(of: ".md", with: "") ?? inner
                if let range = Range(match.range, in: output) {
                    output.replaceSubrange(range, with: display)
                }
            }
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ViewBuilder
    private func directoryNoteRow(_ memory: ContextMemory, colors: MemoryNotebookPalette) -> some View {
        let matchedSnippet = searchSnippet(for: memory, query: trimmedQuery)
        let digest = MemoryCardDigest.cached(for: memory)
        let rawExcerpt = matchedSnippet ?? digest.highlights.first
        let excerpt = rawExcerpt.map(Self.cleanExcerpt)

        NavigationLink {
            RemoteMemoryDetail(sync: sync, taskStore: taskStore, memoryID: memory.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(digest.title)
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(colors.ink.opacity(0.92))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let date = digest.dateBadge {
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("remote.memoryRow." + memory.id)
        .contextMenu {
            Button("复制 Markdown", systemImage: "doc.on.doc") {
                MemoryCardDigest.copyToPasteboard(memory.text)
            }
            Divider()
            Button(memory.kind == "person" ? String(localized: "删除该人物") : String(localized: "忘记这条记忆"), role: .destructive) {
                forgetting = memory
            }
        }
    }

    private var syncStatusFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if sync.memoryReview?.running == true || sync.isDreamRequesting {
                    Text("正在整理…")
                } else if let date = sync.lastSynced {
                    Text("上次同步")
                    Text(date, style: .relative)
                } else if sync.isSyncing {
                    Text("正在读取记忆…")
                } else {
                    Text("尚未同步")
                }
                Spacer(minLength: 8)
            }
            if let deliveryFailure = sync.sourceDeliveryFailure {
                Text(deliveryFailure)
            } else if sync.pendingSources > 0 {
                Text("\(sync.pendingSources) 份待送达")
            }
        }
        .font(.caption2)
        .foregroundStyle(MemoryNotebookPalette(scheme: scheme).secondaryInk)
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("remote.memorySyncStatus")
    }

    private enum SubtreeRow: Identifiable {
        case subfolder(MemoryVaultFolderNode, Bool, Int)
        case note(ContextMemory, Int, Bool)

        var id: String {
            switch self {
            case let .subfolder(node, _, _): return "folder:\(node.id)"
            case let .note(memory, _, _): return memory.id
            }
        }
    }

    private func flattenedSubtreeRows(under folder: MemoryVaultFolderNode, baseDepth: Int) -> [SubtreeRow] {
        var result: [SubtreeRow] = []

        func walk(_ node: MemoryVaultFolderNode, indentLevel: Int) {
            for sub in node.subfolders {
                let subExpanded = isFolderExpanded(sub.id)
                result.append(.subfolder(sub, subExpanded, indentLevel))
                if subExpanded {
                    walk(sub, indentLevel: indentLevel + 1)
                }
            }
            for (idx, item) in node.directItems.enumerated() {
                result.append(.note(item, indentLevel, idx == 0 && !node.subfolders.isEmpty))
            }
        }

        walk(folder, indentLevel: baseDepth)
        return result
    }

    @ViewBuilder
    private func treeGuideLines(levels: Int, colors: MemoryNotebookPalette) -> some View {
        if levels > 0 {
            ZStack(alignment: .leading) {
                ForEach(0..<levels, id: \.self) { level in
                    Rectangle()
                        .fill(colors.line.opacity(0.75))
                        .frame(width: 1)
                        .padding(.leading, 16 + CGFloat(level) * 14)
                }
            }
            .accessibilityHidden(true)
        }
    }

}

private struct VaultFolderHeaderRow: View {
    let node: MemoryVaultFolderNode
    let isExpanded: Bool
    let onToggle: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = MemoryNotebookPalette(scheme: scheme)
        let isRoot = node.depth == 0
        Button(action: onToggle) {
            HStack(spacing: isRoot ? 8 : 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: isRoot ? 12 : 10, weight: .bold))
                    .foregroundStyle(isRoot ? colors.ink.opacity(0.7) : colors.secondaryInk.opacity(0.8))
                    .frame(width: isRoot ? 14 : 12)
                    .accessibilityHidden(true)

                if !isRoot {
                    Image(systemName: "folder")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(colors.secondaryInk.opacity(0.85))
                        .accessibilityHidden(true)
                }

                Text(node.name)
                    .font(.system(size: isRoot ? 17 : 14.5, weight: .semibold))
                    .tracking(isRoot ? -0.2 : -0.1)
                    .foregroundStyle(isRoot ? colors.ink : colors.ink.opacity(0.84))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Text("\(node.totalItemCount)")
                    .font(.system(size: isRoot ? 12.5 : 12, weight: isRoot ? .medium : .regular))
                    .monospacedDigit()
                    .foregroundStyle(colors.secondaryInk.opacity(isRoot ? 0.8 : 0.65))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, isRoot ? 9 : 6)
            .frame(maxWidth: .infinity, minHeight: isRoot ? 44 : 34, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(node.name)，\(node.totalItemCount) 篇")
        .accessibilityHint(isExpanded ? String(localized: "点击折叠文件夹") : String(localized: "点击展开文件夹"))
        .accessibilityIdentifier("remote.memoryFolder.\(node.id)")
    }
}

private struct RemoteMemoryDetail: View {
    let sync: PhoneContextSync
    var taskStore: RemoteTaskStore? = nil
    let memoryID: String
    @State private var pushedLinkedMemoryID: String? = nil
    @State private var showingInstructionBar = false
    @State private var instructionDraft = ""
    @State private var submittingInstruction = false
    @State private var instructionReceipt: String? = nil
    @State private var instructionError: String? = nil
    @State private var confirmingForget = false
    @State private var forgetInFlight = false
    @FocusState private var instructionFieldFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var parentOpenURL

    private var activeMemories: [ContextMemory] {
        sync.memories.filter { $0.status != "forgotten" }
    }

    private var memory: ContextMemory? {
        activeMemories.first { $0.id == memoryID }
    }

    private func openLinked(_ nextID: String) {
        guard nextID != memoryID else { return }
        pushedLinkedMemoryID = nextID
    }

    private var canInstruct: Bool {
        taskStore != nil
    }

    private func submitInstruction() {
        guard let memory, let store = taskStore else { return }
        let trimmed = instructionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !submittingInstruction else { return }
        let fullPrompt = MemoryCardDigest.buildInstructionPrompt(for: memory, instruction: trimmed)
        submittingInstruction = true
        instructionError = nil

        do {
            try store.enqueueIndependentMessage(fullPrompt)
            instructionDraft = ""
            instructionFieldFocused = false
            withAnimation(.easeInOut(duration: 0.16)) {
                showingInstructionBar = false
                instructionReceipt = String(localized: "已交给 MoMo 修改记忆与说话人，完成后自动同步")
            }
            submittingInstruction = false
            Task {
                await store.refresh(userInitiated: true)
            }
        } catch {
            submittingInstruction = false
            instructionError = error.localizedDescription
        }
    }

    var body: some View {
        let colors = MemoryNotebookPalette(scheme: scheme)

        Group {
            if let memory {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ClientMemoryContent(
                            memory: memory,
                            allMemories: activeMemories,
                            onSelectLinkedMemory: { openLinked($0.id) },
                            borderless: true,
                            showsInlineTopBar: false,
                            showsInlineInstructionBar: false
                        )
                        if let failure = sync.failure {
                            Text(failure)
                                .phoneText(.metadata)
                                .foregroundStyle(MoMoPalette.failure)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 36)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .navigationDestination(item: $pushedLinkedMemoryID) { targetID in
            RemoteMemoryDetail(sync: sync, taskStore: taskStore, memoryID: targetID)
        }
        .environment(\.openURL, OpenURLAction { url in
            if DreamMemoryLinkResolver.isMemoryURL(url) {
                if let next = DreamMemoryLinkResolver.resolve(url: url, in: sync.memories), next.id != memoryID {
                    openLinked(next.id)
                }
                return .handled
            }
            parentOpenURL(url)
            return .handled
        })
        .safeAreaInset(edge: .bottom) {
            bottomInstructionOverlay(colors: colors)
        }
        .background(colors.paper.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbarBackground(colors.paper, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let memory {
                    Text(MemoryVaultTree.breadcrumbText(for: memory))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(colors.secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let memory {
                    if canInstruct {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showingInstructionBar.toggle()
                                instructionError = nil
                            }
                            if showingInstructionBar {
                                instructionFieldFocused = true
                            } else {
                                instructionFieldFocused = false
                            }
                        } label: {
                            Image(systemName: "wand.and.stars")
                                .foregroundStyle(showingInstructionBar ? colors.tabAccent(memory.kind) : colors.ink)
                        }
                        .accessibilityLabel("指令修改")
                        .accessibilityIdentifier("remote.memoryInstructToggle")
                    }

                    Menu {
                        Button {
                            MemoryCardDigest.copyToPasteboard(memory.text)
                        } label: {
                            Label("复制 Markdown", systemImage: "doc.on.doc")
                        }
                        ShareLink(item: memory.text) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        Divider()
                        Button(memory.kind == "person" ? String(localized: "删除该人物") : String(localized: "忘记这条记忆"), systemImage: "trash", role: .destructive) {
                            confirmingForget = true
                        }
                        .accessibilityIdentifier("remote.forgetMemory")
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("记忆操作")
                    .accessibilityIdentifier("remote.memoryActions")
                    .disabled(forgetInFlight)
                }
            }
        }
        .alert(memory?.kind == "person" ? String(localized: "删除该人物档案？") : String(localized: "忘记这条记忆？"), isPresented: $confirmingForget) {
            if let memory {
                Button(memory.kind == "person" ? String(localized: "删除") : String(localized: "忘记"), role: .destructive) {
                    forgetInFlight = true
                    Task { await sync.forget(memory); forgetInFlight = false }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(memory?.kind == "person"
                 ? String(localized: "删除人物笔记和 Mac 上明确关联的非本人声纹。未关联的声纹保留。")
                 : String(localized: "连接 Mac 后删除这条记忆。原始录音与聊天记录仍保留。"))
        }
        .onChange(of: memory == nil) { _, missing in if missing { dismiss() } }
    }

    @ViewBuilder
    private func bottomInstructionOverlay(colors: MemoryNotebookPalette) -> some View {
        if showingInstructionBar, let memory {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(colors.tabAccent(memory.kind))
                    TextField("告诉 MoMo 怎么改（如：这段是 shengli 说的）…", text: $instructionDraft, axis: .vertical)
                        .lineLimit(1...3)
                        .font(.system(size: 14.5))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focused($instructionFieldFocused)
                        .disabled(submittingInstruction)
                        .onSubmit {
                            submitInstruction()
                        }
                        .accessibilityIdentifier("remote.memoryInstructInput")
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .background {
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if !instructionFieldFocused && !submittingInstruction {
                                        instructionFieldFocused = true
                                    }
                                }
                        }

                    if submittingInstruction {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button {
                            submitInstruction()
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 26))
                                .foregroundStyle(
                                    instructionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        ? colors.secondaryInk.opacity(0.35)
                                        : colors.ink
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(instructionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("发送修改指令")
                        .accessibilityIdentifier("remote.memoryInstructSend")
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(colors.line, lineWidth: 0.7)
                }
                .shadow(color: .black.opacity(0.08), radius: 10, y: 3)

                if let instructionError {
                    Text(instructionError)
                        .font(.footnote)
                        .foregroundStyle(MoMoPalette.failure)
                        .padding(.horizontal, 6)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        } else if let receipt = instructionReceipt {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(MoMoPalette.success)
                Text(receipt)
                    .font(.footnote)
                    .foregroundStyle(colors.ink)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        instructionReceipt = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(colors.secondaryInk)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .overlay {
                Capsule().strokeBorder(colors.line, lineWidth: 0.7)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
    }
}

/// Only a recognized leading source stamp is moved out of the list excerpt.
/// The detail and share action always use the original, unmodified memory.
struct MemoryPreview {
    let date: String?
    let sourceNote: String?
    let text: String

    init(text original: String) {
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"^(\d{1,2}/\d{1,2}(?:[–—-]\d{1,2})?)\s*(?:录音\s*)?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?:\s+v\d+(?:[–—-]\d+)?)?\s*(?:[（(](归属\s*/\s*执行未核)[）)]\s*[：:]\s*)?"#
        if let expression = try? NSRegularExpression(pattern: pattern),
           let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let stamp = Range(match.range, in: text), let dateRange = Range(match.range(at: 1), in: text),
           !text[stamp.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            date = String(text[dateRange])
            sourceNote = Range(match.range(at: 2), in: text).map { String(text[$0]) }
            self.text = String(text[stamp.upperBound...])
        } else {
            date = nil
            sourceNote = nil
            self.text = text
        }
    }
}
