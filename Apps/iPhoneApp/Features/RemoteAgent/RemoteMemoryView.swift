import SwiftUI
import MoMoAgentClient
import MoMoContracts

@MainActor @Observable
final class RemoteMemoryProjection {
    struct Input: Equatable, Sendable {
        let memories: [ContextMemory]
        let query: String
        let referenceDay: Date

        init(
            memories: [ContextMemory],
            query: String,
            referenceDay: Date = Calendar.autoupdatingCurrent.startOfDay(for: Date())
        ) {
            self.memories = memories
            self.query = query
            self.referenceDay = referenceDay
        }
    }

    private(set) var tree: MemoryVaultTree = .empty
    private(set) var visibleTree: MemoryVaultTree = .empty
    private(set) var filteredQuery: String = ""
    private(set) var overview: MemoryOverviewSnapshot = .empty
    private(set) var pathTitles: [String: String] = [:]
    private(set) var isLoading = false
    @ObservationIgnored private var loadedInput: Input?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var prewarmTask: Task<Void, Never>?

    func reset() {
        prewarmTask?.cancel()
        prewarmTask = nil
        generation = UUID()
        loadedInput = nil
        tree = .empty
        visibleTree = .empty
        filteredQuery = ""
        overview = .empty
        pathTitles = [:]
        isLoading = false
    }

    /// Synchronously clears any lingering search filter when leaving RemoteMemoryView so re-entry never flashes stale results.
    func clearQuery() {
        guard !filteredQuery.isEmpty || (loadedInput?.query.isEmpty == false) else { return }
        generation = UUID()
        visibleTree = tree
        filteredQuery = ""
        if let prev = loadedInput {
            loadedInput = Input(memories: prev.memories, query: "", referenceDay: prev.referenceDay)
        }
        isLoading = false
    }

    /// Background prewarm for the default (empty-query) vault tree & overview so tapping "记忆" renders at 0ms.
    func prewarm(memories: [ContextMemory]) {
        guard !memories.isEmpty else { return }
        clearQuery()
        let input = Input(memories: memories, query: "")
        guard loadedInput != input else { return }
        prewarmTask?.cancel()
        prewarmTask = Task { @MainActor [weak self] in
            await self?.update(input)
        }
    }

    func update(_ input: Input) async {
        let owner = UUID()
        generation = owner
        guard loadedInput != input else { isLoading = false; return }
        if loadedInput?.memories == input.memories,
           loadedInput?.referenceDay == input.referenceDay,
           input.query.isEmpty {
            visibleTree = tree
            filteredQuery = ""
            loadedInput = input
            isLoading = false
            return
        }
        isLoading = true
        defer { if generation == owner { isLoading = false } }
        let sameMemories = loadedInput?.memories == input.memories
        let sameReferenceDay = loadedInput?.referenceDay == input.referenceDay
        let cachedTree = sameMemories ? tree : nil
        let cachedOverview = (sameMemories && sameReferenceDay) ? overview : nil
        let cachedPathTitles = sameMemories ? pathTitles : nil
        // Sorting, overview aggregation, and searching can parse every notebook; never do this in View.body.
        let worker = Task.detached(priority: .userInitiated) { () -> (MemoryVaultTree, MemoryVaultTree, MemoryOverviewSnapshot, [String: String])? in
            guard !Task.isCancelled else { return nil }
            let tree = cachedTree ?? MemoryVaultTree.build(from: input.memories)
            guard !Task.isCancelled else { return nil }
            let titles = cachedPathTitles ?? MemoryOverviewSnapshot.buildPathTitleMap(from: input.memories)
            guard !Task.isCancelled else { return nil }
            let overview = cachedOverview ?? MemoryOverviewSnapshot.build(
                from: input.memories,
                referenceDate: input.referenceDay,
                pathTitles: titles
            )
            guard !Task.isCancelled else { return nil }
            let visible = input.query.isEmpty ? tree : tree.filtered(matching: input.query)
            return Task.isCancelled ? nil : (tree, visible, overview, titles)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard let result, !Task.isCancelled, generation == owner else { return }
        tree = result.0
        visibleTree = result.1
        filteredQuery = input.query
        overview = result.2
        pathTitles = result.3
        loadedInput = input
    }
}

struct RemoteMemoryView: View {
    private struct ChipSelection: Equatable {
        let categoryID: String
        let chipID: String
    }

    private struct CategoryRoute: Identifiable, Hashable {
        let id: String
    }

    let sync: PhoneContextSync
    var taskStore: RemoteTaskStore? = nil
    var projection: RemoteMemoryProjection
    var learnedPreferencesRefreshToken: Int = 0
    @Binding var notebookTarget: String?
    var allowsAutoRefresh: () -> Bool = { true }
    var onSelectBriefingCard: ((DreamBriefingCard) -> Void)? = nil
    @State private var forgetting: ContextMemory?
    @State private var searchQuery = ""
    @State private var expandedFolderIDs: Set<String>? = nil
    @State private var pushedCategoryRoute: CategoryRoute? = nil
    @State private var pushedGraphScope: MemoryGraphScope? = nil
    @State private var selectedChip: ChipSelection? = nil
    @State private var folderHapticTick = 0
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
        trimmedQuery.isEmpty ? projection.tree : projection.visibleTree
    }

    private var showsSingleFlatCoreOnly: Bool {
        visibleTree.rootItems.isEmpty
            && visibleTree.rootFolders.count == 1
            && visibleTree.rootFolders[0].id == "core"
            && visibleTree.rootFolders[0].subfolders.isEmpty
    }

    private var showsOverviewSections: Bool {
        trimmedQuery.isEmpty && !overview.categories.isEmpty
    }

    private var showsDirectoryExpandToggle: Bool {
        !showsSingleFlatCoreOnly
            && !vaultTree.allFolderIDs.isEmpty
            && trimmedQuery.isEmpty
    }

    private var allFoldersExpanded: Bool {
        let current = expandedFolderIDs ?? vaultTree.defaultExpandedFolderIDs
        return !vaultTree.allFolderIDs.isEmpty && vaultTree.allFolderIDs.isSubset(of: current)
    }

    private func toggleAllFolders() {
        folderHapticTick &+= 1
        withAnimation(reduceMotion ? nil : MemoryMotion.folderSpring) {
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
        folderHapticTick &+= 1
        withAnimation(reduceMotion ? nil : MemoryMotion.folderSpring) {
            expandedFolderIDs = current
        }
    }

    private func openCategory(_ categoryID: String) {
        pushedCategoryRoute = CategoryRoute(id: categoryID)
    }

    private func toggleChipSelection(categoryID: String, chipID: String) {
        let candidate = ChipSelection(categoryID: categoryID, chipID: chipID)
        withAnimation(reduceMotion ? nil : MemoryMotion.expandSpring) {
            selectedChip = selectedChip == candidate ? nil : candidate
        }
    }

    private func refreshReferenceDayIfNeeded() {
        let today = Calendar.autoupdatingCurrent.startOfDay(for: Date())
        if referenceDay != today {
            referenceDay = today
        }
    }

    var body: some View {
        let colors = MemoryNotebookPalette(scheme: scheme)
        let v2 = MemoryV2Palette(scheme: scheme)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: visibleTree.isEmpty ? 16 : 12) {
                if !vaultTree.isEmpty || !searchQuery.isEmpty {
                    MemorySearchBarView(
                        query: $searchQuery,
                        isFocused: $searchFieldFocused,
                        colors: colors,
                        v2: v2
                    )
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
                    if showsOverviewSections {
                        VStack(alignment: .leading, spacing: 11) {
                            ForEach(overview.categories) { card in
                                let activeChip: MemoryOverviewSnapshot.CategoryCard.Chip? = {
                                    guard let selectedChip, selectedChip.categoryID == card.id else { return nil }
                                    return card.chips.first(where: { $0.id == selectedChip.chipID })
                                }()
                                MemoryOverviewCategoryCard(
                                    card: card,
                                    activeChip: activeChip,
                                    colors: colors,
                                    v2: v2,
                                    onOpenCategory: { openCategory(card.id) },
                                    onSelectChip: { chipID in
                                        toggleChipSelection(categoryID: card.id, chipID: chipID)
                                    }
                                ) { chip, tone in
                                    NavigationLink {
                                        RemoteMemoryDetail(sync: sync, taskStore: taskStore, memoryID: chip.id)
                                    } label: {
                                        MemoryChipPreviewCardContent(
                                            chip: chip,
                                            tone: tone,
                                            colors: colors,
                                            v2: v2,
                                            pathTitles: projection.pathTitles
                                        )
                                    }
                                    .buttonStyle(MemoryTactileScaleButtonStyle(pressedScale: 0.985))
                                    .accessibilityIdentifier("remote.memoryOverviewPreview.\(chip.id)")
                                }
                            }
                        }

                        MemoryDirectorySectionHeader(
                            showsExpandToggle: showsDirectoryExpandToggle,
                            allFoldersExpanded: allFoldersExpanded,
                            showsTopSpacingForOverview: showsOverviewSections,
                            colors: colors,
                            v2: v2,
                            onToggleAll: toggleAllFolders
                        )
                    } else if showsDirectoryExpandToggle {
                        MemoryDirectorySectionHeader(
                            showsExpandToggle: true,
                            allFoldersExpanded: allFoldersExpanded,
                            showsTopSpacingForOverview: false,
                            colors: colors,
                            v2: v2,
                            onToggleAll: toggleAllFolders
                        )
                    }

                    if !visibleTree.rootItems.isEmpty {
                        MemoryNotesSheetCard(
                            notes: visibleTree.rootItems,
                            cornerRadius: 20,
                            colors: colors,
                            v2: v2
                        ) { memory in
                            MemoryDirectoryNoteRow(
                                memory: memory,
                                query: trimmedQuery,
                                pathTitles: projection.pathTitles,
                                colors: colors,
                                sync: sync,
                                taskStore: taskStore,
                                onForget: { forgetting = memory }
                            )
                        }
                    }

                    let hasCoreFolder = visibleTree.rootFolders.contains(where: { $0.id == "core" })
                    if taskStore != nil && showsLearnedPreferencesRow && !hasCoreFolder {
                        learnedPreferencesDirectoryRow(colors: colors)
                            .padding(.vertical, 2)
                            .memoryV2Sheet(cornerRadius: 20, palette: v2)
                    }

                    ForEach(visibleTree.rootFolders) { rootFolder in
                        let showHeader = !showsSingleFlatCoreOnly
                        MemoryVaultRootFolderCard(
                            rootFolder: rootFolder,
                            showHeader: showHeader,
                            isExpanded: !showHeader || isFolderExpanded(rootFolder.id),
                            isFolderExpanded: isFolderExpanded,
                            showLearnedRow: taskStore != nil && showsLearnedPreferencesRow && rootFolder.id == "core",
                            colors: colors,
                            v2: v2,
                            onToggleFolder: toggleFolder,
                            learnedRow: {
                                learnedPreferencesDirectoryRow(colors: colors)
                            },
                            noteRow: { memory in
                                MemoryDirectoryNoteRow(
                                    memory: memory,
                                    query: trimmedQuery,
                                    pathTitles: projection.pathTitles,
                                    colors: colors,
                                    sync: sync,
                                    taskStore: taskStore,
                                    onForget: { forgetting = memory }
                                )
                            }
                        )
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
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    pushedGraphScope = .threads
                } label: {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                }
                .accessibilityLabel("记忆图谱")
                .accessibilityIdentifier("remote.memoryGraphButton")
            }
        }
        .sensoryFeedback(.selection, trigger: selectedChip)
        .sensoryFeedback(.selection, trigger: folderHapticTick)
        .navigationDestination(item: $notebookTarget) { id in
            RemoteMemoryDetail(sync: sync, taskStore: taskStore, memoryID: id)
        }
        .navigationDestination(item: $pushedGraphScope) { scope in
            MemoryOrbitGraphView(sync: sync, taskStore: taskStore, initialScope: scope)
        }
        .navigationDestination(item: $pushedCategoryRoute) { route in
            MemoryCategoryDetailView(
                categoryID: route.id,
                sync: sync,
                taskStore: taskStore,
                projection: projection,
                learnedPreferencesActiveCount: $learnedPreferencesActiveCount,
                learnedPreferencesRefreshToken: learnedPreferencesRefreshToken
            )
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
        .onDisappear {
            projection.clearQuery()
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
            if let route = pushedCategoryRoute,
               !updatedTree.rootFolders.contains(where: { $0.id.caseInsensitiveCompare(route.id) == .orderedSame }) {
                pushedCategoryRoute = nil
            }
        }
        .onChange(of: projection.overview) { _, updatedOverview in
            if let selectedChip,
               !updatedOverview.categories.contains(where: {
                   $0.id == selectedChip.categoryID && $0.chips.contains(where: { $0.id == selectedChip.chipID })
               }) {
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
            MemoryLearnedPreferencesRowContent(
                activeCount: learnedPreferencesActiveCount,
                colors: colors
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("remote.memoryRow.learnedPreferences")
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
}

private struct MemoryDirectoryNoteRow: View {
    let memory: ContextMemory
    let query: String
    let pathTitles: [String: String]
    let colors: MemoryNotebookPalette
    let sync: PhoneContextSync
    let taskStore: RemoteTaskStore?
    let onForget: () -> Void

    var body: some View {
        NavigationLink {
            RemoteMemoryDetail(sync: sync, taskStore: taskStore, memoryID: memory.id)
        } label: {
            MemoryDirectoryNoteRowContent(
                memory: memory,
                query: query,
                pathTitles: pathTitles,
                colors: colors
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("remote.memoryRow." + memory.id)
        .contextMenu {
            Button("复制 Markdown", systemImage: "doc.on.doc") {
                MemoryCardDigest.copyToPasteboard(memory.text)
            }
            Divider()
            Button(memory.kind == "person" ? String(localized: "删除该人物") : String(localized: "忘记这条记忆"), role: .destructive) {
                onForget()
            }
        }
    }
}

private struct MemoryCategoryDetailView: View {
    let categoryID: String
    let sync: PhoneContextSync
    let taskStore: RemoteTaskStore?
    let projection: RemoteMemoryProjection
    @Binding var learnedPreferencesActiveCount: Int?
    let learnedPreferencesRefreshToken: Int

    @State private var searchQuery = ""
    @State private var forgetting: ContextMemory?
    @State private var pushedGraphScope: MemoryGraphScope? = nil
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var sourceFolder: MemoryVaultFolderNode? {
        projection.tree.rootFolders.first {
            $0.id.caseInsensitiveCompare(categoryID) == .orderedSame
        }
    }

    private var displayedFolder: MemoryVaultFolderNode? {
        guard let sourceFolder else { return nil }
        guard !trimmedQuery.isEmpty else { return sourceFolder }
        return MemoryPresentationHelper.filterFolder(sourceFolder, matching: trimmedQuery)
    }

    var body: some View {
        let colors = MemoryNotebookPalette(scheme: scheme)
        let v2 = MemoryV2Palette(scheme: scheme)
        let kind = MemoryOverviewSnapshot.categoryKind(forRootSegment: categoryID)
        let tone = MemoryCategoryVisualTone.tone(for: kind).tokens(dark: scheme == .dark)
        let title = MemoryPresentationHelper.categoryDisplayTitle(for: kind, rawFolderSegment: sourceFolder?.name ?? categoryID)
        let totalCount = sourceFolder?.totalItemCount ?? 0
        let unit = MemoryPresentationHelper.categoryDisplayUnit(for: kind, count: totalCount)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if totalCount > 6 || !searchQuery.isEmpty {
                    MemorySearchBarView(
                        query: $searchQuery,
                        isFocused: $searchFocused,
                        colors: colors,
                        v2: v2
                    )
                }

                let showLearnedHere = taskStore != nil
                    && sourceFolder?.id == "core"
                    && (trimmedQuery.isEmpty
                        || String(localized: "学到的偏好", bundle: AppLanguage.resourceBundle).localizedStandardContains(trimmedQuery))

                if showLearnedHere {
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
                        MemoryLearnedPreferencesRowContent(
                            activeCount: learnedPreferencesActiveCount,
                            colors: colors
                        )
                    }
                    .buttonStyle(.plain)
                    .memoryV2Sheet(cornerRadius: 18, palette: v2)
                }

                if let folder = displayedFolder {
                    MemoryCategorySubfolderSections(
                        folder: folder,
                        kind: kind,
                        tone: tone,
                        colors: colors,
                        v2: v2
                    ) { memory in
                        MemoryDirectoryNoteRow(
                            memory: memory,
                            query: trimmedQuery,
                            pathTitles: projection.pathTitles,
                            colors: colors,
                            sync: sync,
                            taskStore: taskStore,
                            onForget: { forgetting = memory }
                        )
                    }
                } else if !showLearnedHere {
                    ContentUnavailableView {
                        Label(String(localized: "没有匹配的笔记"), systemImage: "magnifyingglass")
                    } description: {
                        Text("试试其他关键词。")
                    }
                    .padding(.top, 36)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.immediately)
        .phoneSoftTopEdge()
        .refreshable {
            await sync.refreshMemories()
        }
        .background(v2.canvas.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbarBackground(v2.canvas, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(colors.ink)
                        .lineLimit(1)
                    if totalCount > 0 {
                        Text("\(totalCount) \(unit)")
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(colors.secondaryInk)
                            .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if kind == .people || kind == .projects || kind == .life || kind == .topics || kind == .custom {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        pushedGraphScope = (kind == .people) ? .people : .threads
                    } label: {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                    }
                    .accessibilityLabel(kind == .people ? String(localized: "人物图谱") : String(localized: "主线图谱"))
                    .accessibilityIdentifier(kind == .people ? "remote.memoryCategoryGraphButton.people" : "remote.memoryCategoryGraphButton.threads")
                }
            }
        }
        .navigationDestination(item: $pushedGraphScope) { scope in
            MemoryOrbitGraphView(sync: sync, taskStore: taskStore, initialScope: scope)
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
        .onChange(of: sourceFolder == nil) { _, missing in
            if missing { dismiss() }
        }
    }
}

struct RemoteMemoryDetail: View {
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
