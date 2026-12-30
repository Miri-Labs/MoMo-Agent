import AppKit
import SwiftUI
import MoMoAgentClient
import MoMoContracts

struct DesktopMemory: View {
    fileprivate static let learnedPreferencesSelectionID = "__learned_preferences__"

    private struct ChipSelection: Equatable {
        let categoryID: String
        let chipID: String
    }

    private enum StageRoute: Equatable {
        case overview
        case category(String)
        case graph
    }

    @Bindable var model: DesktopModel
    @Binding var notebookTarget: String?
    var isActive: Bool = true
    @Binding var detailOpen: Bool
    @Binding var inspectorWidth: CGFloat
    @State private var selectedMemoryID: String? = ProcessInfo.processInfo.environment["MOMO_UI_PREVIEW"] == "1"
        ? ProcessInfo.processInfo.environment["MOMO_PREVIEW_MEMORY_ID"] : nil
    @State private var stageRoute: StageRoute = ProcessInfo.processInfo.environment["MOMO_UI_PREVIEW"] == "1"
        && ProcessInfo.processInfo.environment["MOMO_PREVIEW_MEMORY_MODE"] == "graph"
        ? .graph : .overview
    @State private var graphReturnCategoryID: String? = nil
    @State private var graphWalk = MemoryGraphWalkState(scope: .threads, window: .sevenDays)
    @State private var selectedChip: ChipSelection? = nil
    @State private var readerBackStack: [String] = []
    @State private var readerForwardStack: [String] = []
    @State private var inspecting: ContextMemory?
    @State private var deletingMemory: ContextMemory?
    @State private var expandedFolderIDs: Set<String>? = nil
    @State private var searchQuery = ""
    @State private var readingSource: ContextSource?
    @State private var learnedPreferencesActiveCount: Int? = nil
    @FocusState private var searchFieldFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private var vault: MemoryVaultSnapshot {
        model.vaultSnapshot
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredTree: MemoryVaultTree {
        vault.filteredTree(matching: trimmedQuery)
    }

    private func showsSingleFlatCoreOnly(_ tree: MemoryVaultTree) -> Bool {
        tree.rootItems.isEmpty
            && tree.rootFolders.count == 1
            && tree.rootFolders[0].id == "core"
            && tree.rootFolders[0].subfolders.isEmpty
    }

    private func resolvedSelectedMemory(tree: MemoryVaultTree) -> ContextMemory? {
        if let selectedMemoryID, let direct = vault.byID[selectedMemoryID] {
            return direct
        }
        return tree.flatOrderedItems.first
    }

    private var showsOverviewSections: Bool {
        trimmedQuery.isEmpty && !vault.overview.categories.isEmpty
    }

    private func showsDirectoryExpandToggle(_ tree: MemoryVaultTree) -> Bool {
        !showsSingleFlatCoreOnly(tree)
            && !vault.tree.allFolderIDs.isEmpty
            && trimmedQuery.isEmpty
    }

    private var allFoldersExpanded: Bool {
        let current = expandedFolderIDs ?? vault.tree.defaultExpandedFolderIDs
        return !vault.tree.allFolderIDs.isEmpty && vault.tree.allFolderIDs.isSubset(of: current)
    }

    private func toggleAllFolders() {
        withAnimation(reducedMotion ? nil : MemoryMotion.folderSpring) {
            if allFoldersExpanded {
                expandedFolderIDs = []
            } else {
                expandedFolderIDs = vault.tree.allFolderIDs
            }
        }
    }

    private func isFolderExpanded(_ folderID: String) -> Bool {
        if !trimmedQuery.isEmpty {
            return true
        }
        let current = expandedFolderIDs ?? vault.tree.defaultExpandedFolderIDs
        return current.contains(folderID)
    }

    private func toggleFolder(_ folderID: String) {
        var current = expandedFolderIDs ?? vault.tree.defaultExpandedFolderIDs
        if current.contains(folderID) {
            current.remove(folderID)
        } else {
            current.insert(folderID)
        }
        withAnimation(reducedMotion ? nil : MemoryMotion.folderSpring) {
            expandedFolderIDs = current
        }
    }

    private func toggleChipSelection(categoryID: String, chipID: String) {
        let candidate = ChipSelection(categoryID: categoryID, chipID: chipID)
        withAnimation(reducedMotion ? nil : MemoryMotion.expandSpring) {
            selectedChip = selectedChip == candidate ? nil : candidate
        }
    }

    private func expandAncestorsIfNeeded(for memory: ContextMemory) {
        let segs = MemoryVaultTree.directorySegments(for: memory)
        guard !segs.isEmpty else { return }
        var current = expandedFolderIDs ?? vault.tree.defaultExpandedFolderIDs
        var changed = false
        var prefix = ""
        for seg in segs {
            prefix = prefix.isEmpty ? seg : "\(prefix)/\(seg)"
            let lowerPrefix = prefix.lowercased()
            for fid in vault.tree.allFolderIDs where fid.lowercased() == lowerPrefix {
                if current.insert(fid).inserted {
                    changed = true
                }
            }
        }
        if changed {
            expandedFolderIDs = current
        }
    }

    private func openNoteInInspector(_ targetID: String) {
        readerBackStack.removeAll()
        readerForwardStack.removeAll()
        if let target = vault.byID[targetID] {
            expandAncestorsIfNeeded(for: target)
        }
        selectedMemoryID = targetID
        withAnimation(reducedMotion ? nil : DesktopRightInspectorContainer<EmptyView>.toggleAnimation) {
            detailOpen = true
        }
    }

    private func openLearnedPreferencesInInspector() {
        readerBackStack.removeAll()
        readerForwardStack.removeAll()
        selectedMemoryID = Self.learnedPreferencesSelectionID
        withAnimation(reducedMotion ? nil : DesktopRightInspectorContainer<EmptyView>.toggleAnimation) {
            detailOpen = true
        }
    }

    private func navigateToNote(_ targetID: String, currentID: String?) {
        if targetID != currentID {
            if let currentID, currentID != Self.learnedPreferencesSelectionID {
                readerBackStack.append(currentID)
            }
            readerForwardStack.removeAll()
            if let target = vault.byID[targetID] {
                expandAncestorsIfNeeded(for: target)
            }
            selectedMemoryID = targetID
        }
        withAnimation(reducedMotion ? nil : DesktopRightInspectorContainer<EmptyView>.toggleAnimation) {
            detailOpen = true
        }
    }

    private func openGraph(scope: MemoryGraphScope, returnCategoryID: String?) {
        graphReturnCategoryID = returnCategoryID
        var nextWalk = MemoryGraphWalkState(scope: scope, window: graphWalk.window)
        if let snap = model.memoryGraph {
            nextWalk.align(with: snap)
        }
        graphWalk = nextWalk
        withAnimation(reducedMotion ? nil : MemoryMotion.subtleFade) {
            stageRoute = .graph
        }
    }

    private func closeGraph() {
        let target: StageRoute = graphReturnCategoryID.map(StageRoute.category) ?? .overview
        graphReturnCategoryID = nil
        withAnimation(reducedMotion ? nil : MemoryMotion.subtleFade) {
            stageRoute = target
        }
    }

    static func dispatchInstruction(_ fullPrompt: String, model: DesktopModel) async throws {
        guard let store = model.taskStore else {
            throw NSError(domain: "MoMoMemory", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "MoMo 尚未连接，暂时无法发送修改指令")])
        }
        try store.enqueueIndependentMessage(fullPrompt)
        Task {
            await store.refresh(userInitiated: true)
        }
    }

    private var showsLearnedPreferencesEntry: Bool {
        guard model.taskStore != nil else { return false }
        return trimmedQuery.isEmpty
            || String(localized: "学到的偏好", bundle: AppLanguage.resourceBundle).localizedStandardContains(trimmedQuery)
    }

    var body: some View {
        let colors = MemoryNotebookPalette(scheme: scheme)
        let v2 = MemoryV2Palette(scheme: scheme)
        let tree = filteredTree
        let showingLearnedPreferences = selectedMemoryID == Self.learnedPreferencesSelectionID
        let active = showingLearnedPreferences ? nil : resolvedSelectedMemory(tree: tree)
        let inspectorActiveID: String? = detailOpen
            ? (showingLearnedPreferences ? Self.learnedPreferencesSelectionID : active?.id)
            : nil

        HStack(spacing: 0) {
            mainStagePane(tree: tree, activeID: inspectorActiveID, colors: colors, v2: v2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sandInsetStage(cornerRadius: 16, fill: v2.canvas)

            DesktopRightInspectorContainer(isOpen: $detailOpen, width: $inspectorWidth) {
                documentWorkspacePane(
                    active: active,
                    showingLearnedPreferences: showingLearnedPreferences,
                    colors: colors,
                    onClose: {
                        withAnimation(reducedMotion ? nil : DesktopRightInspectorContainer<EmptyView>.toggleAnimation) {
                            detailOpen = false
                        }
                    }
                )
            }
        }
        .task(id: isActive) {
            guard isActive else { return }
            await model.loadContextIfStale(maxAge: 8)
            await model.refreshOverviewForCurrentDayIfNeeded()
        }
        .task(id: "\(isActive)|\(stageRoute == .graph)|\(model.activeWorkspaceID?.uuidString ?? "none")") {
            guard isActive, stageRoute == .graph else { return }
            if let snap = model.memoryGraph {
                graphWalk.align(with: snap)
            }
            if model.memoryGraph == nil || (model.memoryGraph?.version ?? 0) < 2 {
                await model.refreshMemoryGraph(force: false)
            }
        }
        .onChange(of: model.memoryGraph) { _, updated in
            guard let updated else { return }
            withAnimation(reducedMotion ? nil : .spring(duration: 0.36, bounce: 0.06)) {
                graphWalk.align(with: updated)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            Task { await model.refreshOverviewForCurrentDayIfNeeded() }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active && isActive {
                Task { await model.refreshOverviewForCurrentDayIfNeeded() }
            }
        }
        .onChange(of: vault.tree) { _, updatedTree in
            if case let .category(catID) = stageRoute,
               !updatedTree.rootFolders.contains(where: { $0.id.caseInsensitiveCompare(catID) == .orderedSame }) {
                stageRoute = .overview
            }
            if let returnCatID = graphReturnCategoryID,
               !updatedTree.rootFolders.contains(where: { $0.id.caseInsensitiveCompare(returnCatID) == .orderedSame }) {
                graphReturnCategoryID = nil
            }
        }
        .onChange(of: vault.overview) { _, updatedOverview in
            if let selectedChip,
               !updatedOverview.categories.contains(where: {
                   $0.id == selectedChip.categoryID && $0.chips.contains(where: { $0.id == selectedChip.chipID })
               }) {
                self.selectedChip = nil
            }
        }
        .task(id: "\(isActive)|\(model.taskStore.map { ObjectIdentifier($0).debugDescription } ?? "none")|\(model.learnedPreferencesRefreshToken)") {
            guard isActive, let store = model.taskStore else { return }
            if let fetched = try? await store.fetchLearnedPreferences(minimumInterval: 30) {
                learnedPreferencesActiveCount = fetched.counts.active
            }
        }
        .sheet(item: $inspecting) { memory in
            DesktopMemoryDetail(model: model, memory: memory)
        }
        .sheet(item: $readingSource) { source in
            VStack(spacing: 0) {
                DesktopSourceReader(
                    model: model,
                    source: source,
                    close: { readingSource = nil },
                    onDiscuss: { readingSource = nil }
                )
            }
            .frame(width: 620, height: 520)
            .background(MoMoPalette.canvas)
        }
        .task(id: notebookTarget) {
            if let id = notebookTarget {
                navigateToNote(id, currentID: selectedMemoryID)
                notebookTarget = nil
            }
        }
        .confirmationDialog(
            deletingMemory?.kind == "person" ? "删除该人物档案？" : "忘记这条记忆？",
            isPresented: Binding(get: { deletingMemory != nil }, set: { if !$0 { deletingMemory = nil } }),
            titleVisibility: .visible
        ) {
            if let target = deletingMemory {
                Button(target.kind == "person" ? "删除" : "忘记", role: .destructive) {
                    let deletedID = target.id
                    deletingMemory = nil
                    if selectedMemoryID == deletedID {
                        selectedMemoryID = nil
                    }
                    readerBackStack.removeAll(where: { $0 == deletedID })
                    readerForwardStack.removeAll(where: { $0 == deletedID })
                    Task {
                        do { try await model.forgetMemory(target) }
                        catch { model.failure = error.localizedDescription }
                    }
                }
            }
        } message: {
            Text(deletingMemory?.kind == "person"
                 ? "删除人物笔记和 Mac 上明确关联的非本人声纹。未关联的声纹保留。"
                 : "原始录音和聊天记录仍保留。")
        }
    }

    // MARK: - Main Stage Router (Overview / Category Detail / Orbit Graph)

    @ViewBuilder
    private func mainStagePane(
        tree: MemoryVaultTree,
        activeID: String?,
        colors: MemoryNotebookPalette,
        v2: MemoryV2Palette
    ) -> some View {
        switch stageRoute {
        case .overview:
            overviewStage(tree: tree, activeID: activeID, colors: colors, v2: v2)

        case let .category(categoryID):
            MacMemoryCategoryDetailStage(
                categoryID: categoryID,
                vault: vault,
                activeID: activeID,
                hasTaskStore: model.taskStore != nil,
                learnedPreferencesActiveCount: learnedPreferencesActiveCount,
                colors: colors,
                v2: v2,
                onBack: {
                    withAnimation(reducedMotion ? nil : MemoryMotion.subtleFade) {
                        stageRoute = .overview
                    }
                },
                onOpenGraph: { scope in
                    openGraph(scope: scope, returnCategoryID: categoryID)
                },
                onActivateNote: { memory in
                    openNoteInInspector(memory.id)
                },
                onActivateLearnedPreferences: {
                    openLearnedPreferencesInInspector()
                },
                onOpenPopup: { memory in
                    inspecting = memory
                },
                onDelete: { memory in
                    deletingMemory = memory
                }
            )

        case .graph:
            graphStage()
        }
    }

    // MARK: - Overview + Directory Stage (Aligned with iOS RemoteMemoryView v2)

    private var overviewToolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Text("记忆")
                    .font(.system(size: 15, weight: .medium))
                    .tracking(-0.08)
                    .foregroundStyle(MoMoPalette.ink)
                    .accessibilityAddTraits(.isHeader)

                if !vault.flatVisibleItems.isEmpty {
                    Text("\(vault.flatVisibleItems.count)")
                        .font(.system(size: 11.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(MoMoPalette.muted)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(MoMoPalette.ink.opacity(0.055), in: Capsule())
                }
            }

            Spacer(minLength: 8)

            MacGraphEntryPillButton(
                title: String(localized: "记忆图谱"),
                accessibilityID: "remote.memoryGraphButton"
            ) {
                openGraph(scope: .threads, returnCategoryID: nil)
            }
        }
    }

    private func overviewStage(
        tree: MemoryVaultTree,
        activeID: String?,
        colors: MemoryNotebookPalette,
        v2: MemoryV2Palette
    ) -> some View {
        let flatCoreOnly = showsSingleFlatCoreOnly(tree)

        return VStack(spacing: 0) {
            ZStack {
                DesktopWindowDragRegion()
                overviewToolbar
                    .padding(.horizontal, 16)
            }
            .frame(height: 44)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(MoMoPalette.borderSubtle)
                    .frame(height: 0.5)
                    .allowsHitTesting(false)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: tree.isEmpty ? 16 : 12) {
                    if !vault.tree.isEmpty || !searchQuery.isEmpty {
                        MemorySearchBarView(
                            query: $searchQuery,
                            isFocused: $searchFieldFocused,
                            colors: colors,
                            v2: v2,
                            showsCancelButton: false
                        )
                    }

                    if let error = model.memoryError {
                        HStack(spacing: 8) {
                            Text(error)
                                .phoneText(.caption)
                                .foregroundStyle(MoMoPalette.failure)
                                .lineLimit(2)
                            Spacer()
                            Button("重试") {
                                Task { await model.loadContext() }
                            }
                            .font(.caption)
                        }
                        .padding(.horizontal, 4)
                    }

                    if model.contextLoading && vault.tree.isEmpty && !showsLearnedPreferencesEntry {
                        ProgressView("正在读取记忆")
                            .padding(.top, 48)
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else if tree.isEmpty {
                        if showsLearnedPreferencesEntry {
                            MacLearnedPreferencesRow(
                                activeCount: learnedPreferencesActiveCount,
                                isSelected: activeID == Self.learnedPreferencesSelectionID,
                                colors: colors,
                                onActivate: openLearnedPreferencesInInspector
                            )
                            .memoryV2Sheet(cornerRadius: 20, palette: v2)
                        }
                        ContentUnavailableView {
                            Label(
                                vault.tree.isEmpty ? String(localized: "还没有记忆") : String(localized: "没有匹配的笔记"),
                                systemImage: vault.tree.isEmpty ? "brain" : "magnifyingglass"
                            )
                        } description: {
                            Text(
                                vault.tree.isEmpty
                                    ? String(localized: "日常对话与录音沉淀后，MoMo 会在后台自动整理与归档。")
                                    : String(localized: "试试其他关键词。")
                            )
                        }
                        .padding(.top, 24)
                        .accessibilityIdentifier("remote.memoryEmpty")
                    } else {
                        if showsOverviewSections {
                            VStack(alignment: .leading, spacing: 11) {
                                ForEach(vault.overview.categories) { card in
                                    let activeChip: MemoryOverviewSnapshot.CategoryCard.Chip? = {
                                        guard let selectedChip, selectedChip.categoryID == card.id else { return nil }
                                        return card.chips.first(where: { $0.id == selectedChip.chipID })
                                    }()
                                    MemoryOverviewCategoryCard(
                                        card: card,
                                        activeChip: activeChip,
                                        colors: colors,
                                        v2: v2,
                                        onOpenCategory: {
                                            withAnimation(reducedMotion ? nil : MemoryMotion.subtleFade) {
                                                stageRoute = .category(card.id)
                                            }
                                        },
                                        onSelectChip: { chipID in
                                            toggleChipSelection(categoryID: card.id, chipID: chipID)
                                        }
                                    ) { chip, tone in
                                        Button {
                                            openNoteInInspector(chip.id)
                                        } label: {
                                            MemoryChipPreviewCardContent(
                                                chip: chip,
                                                tone: tone,
                                                colors: colors,
                                                v2: v2,
                                                pathTitles: vault.pathTitles
                                            )
                                        }
                                        .buttonStyle(MemoryTactileScaleButtonStyle(pressedScale: 0.985))
                                        .accessibilityIdentifier("remote.memoryOverviewPreview.\(chip.id)")
                                    }
                                }
                            }

                            MemoryDirectorySectionHeader(
                                showsExpandToggle: showsDirectoryExpandToggle(tree),
                                allFoldersExpanded: allFoldersExpanded,
                                showsTopSpacingForOverview: showsOverviewSections,
                                colors: colors,
                                v2: v2,
                                onToggleAll: toggleAllFolders
                            )
                        } else if showsDirectoryExpandToggle(tree) {
                            MemoryDirectorySectionHeader(
                                showsExpandToggle: true,
                                allFoldersExpanded: allFoldersExpanded,
                                showsTopSpacingForOverview: false,
                                colors: colors,
                                v2: v2,
                                onToggleAll: toggleAllFolders
                            )
                        }

                        if !tree.rootItems.isEmpty {
                            MemoryNotesSheetCard(
                                notes: tree.rootItems,
                                cornerRadius: 20,
                                colors: colors,
                                v2: v2
                            ) { memory in
                                MacMemoryDirectoryRow(
                                    memory: memory,
                                    query: trimmedQuery,
                                    pathTitles: vault.pathTitles,
                                    colors: colors,
                                    isSelected: activeID == memory.id,
                                    onActivate: { openNoteInInspector(memory.id) },
                                    onOpenPopup: { inspecting = memory },
                                    onDelete: { deletingMemory = memory }
                                )
                            }
                        }

                        let hasCoreFolder = tree.rootFolders.contains(where: { $0.id == "core" })
                        if showsLearnedPreferencesEntry && !hasCoreFolder {
                            MacLearnedPreferencesRow(
                                activeCount: learnedPreferencesActiveCount,
                                isSelected: activeID == Self.learnedPreferencesSelectionID,
                                colors: colors,
                                onActivate: openLearnedPreferencesInInspector
                            )
                            .padding(.vertical, 2)
                            .memoryV2Sheet(cornerRadius: 20, palette: v2)
                        }

                        ForEach(tree.rootFolders) { rootFolder in
                            let showHeader = !flatCoreOnly
                            MemoryVaultRootFolderCard(
                                rootFolder: rootFolder,
                                showHeader: showHeader,
                                isExpanded: !showHeader || isFolderExpanded(rootFolder.id),
                                isFolderExpanded: isFolderExpanded,
                                showLearnedRow: showsLearnedPreferencesEntry && rootFolder.id == "core",
                                colors: colors,
                                v2: v2,
                                onToggleFolder: toggleFolder,
                                learnedRow: {
                                    MacLearnedPreferencesRow(
                                        activeCount: learnedPreferencesActiveCount,
                                        isSelected: activeID == Self.learnedPreferencesSelectionID,
                                        colors: colors,
                                        onActivate: openLearnedPreferencesInInspector
                                    )
                                },
                                noteRow: { memory in
                                    MacMemoryDirectoryRow(
                                        memory: memory,
                                        query: trimmedQuery,
                                        pathTitles: vault.pathTitles,
                                        colors: colors,
                                        isSelected: activeID == memory.id,
                                        onActivate: { openNoteInInspector(memory.id) },
                                        onOpenPopup: { inspecting = memory },
                                        onDelete: { deletingMemory = memory }
                                    )
                                }
                            )
                        }

                        if model.memoryReviewStatus?.running == true {
                            Text("正在整理…")
                                .font(.caption2)
                                .foregroundStyle(colors.secondaryInk)
                                .padding(.horizontal, 6)
                                .padding(.top, 2)
                        }
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .momoScrollEdgeFade(top: 10, surface: v2.canvas)
            .onExitCommand {
                if !searchQuery.isEmpty {
                    searchQuery = ""
                } else {
                    searchFieldFocused = false
                }
            }
        }
        .background(v2.canvas)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Orbit Graph Stage (Aligned with iOS MemoryOrbitGraphView)

    private func graphStage() -> some View {
        let palette = OrbitGraphPalette(dark: scheme == .dark)

        return VStack(spacing: 0) {
            ZStack {
                DesktopWindowDragRegion()
                HStack(spacing: 10) {
                    Button(action: closeGraph) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("返回")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .foregroundStyle(palette.label2)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(palette.fill, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(MemoryTactileScaleButtonStyle(pressedScale: 0.95))
                    .accessibilityLabel(String(localized: "返回"))
                    .accessibilityIdentifier("memoryGraph.backButton")

                    Spacer(minLength: 8)

                    MemoryOrbitWindowMenu(
                        walk: $graphWalk,
                        snapshot: model.memoryGraph,
                        palette: palette,
                        compact: true,
                        onRefresh: {
                            Task { await model.refreshMemoryGraph(force: true) }
                        }
                    )
                }
                .padding(.horizontal, 16)

                MemoryOrbitScopePicker(
                    walk: $graphWalk,
                    snapshot: model.memoryGraph,
                    palette: palette,
                    compact: true
                )
            }
            .frame(height: 44)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(MoMoPalette.borderSubtle)
                    .frame(height: 0.5)
                    .allowsHitTesting(false)
            }

            MemoryOrbitGraphSurface(
                snapshot: model.memoryGraph,
                memories: vault.activeMemories,
                isRefreshing: model.isRefreshingMemoryGraph,
                failure: model.memoryGraphFailure,
                unsupported: false,
                walk: $graphWalk,
                showsTopBar: false,
                onRefresh: {
                    Task { await model.refreshMemoryGraph(force: true) }
                },
                onOpenNote: { targetID in
                    openNoteInInspector(targetID)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.bg)
        .onExitCommand {
            if graphWalk.inspectedEdgeTargetID != nil {
                withAnimation(reducedMotion ? nil : .spring(duration: 0.28, bounce: 0.06)) {
                    graphWalk.clearEdgeInspection()
                }
            } else {
                closeGraph()
            }
        }
    }

    @ViewBuilder
    private func documentWorkspacePane(
        active: ContextMemory?,
        showingLearnedPreferences: Bool,
        colors: MemoryNotebookPalette,
        onClose: (() -> Void)? = nil
    ) -> some View {
        if showingLearnedPreferences {
            VStack(spacing: 0) {
                ZStack {
                    DesktopWindowDragRegion()
                    HStack(spacing: 6) {
                        Text("核心记忆", bundle: AppLanguage.resourceBundle)
                            .font(.system(size: 12.5))
                            .foregroundStyle(MoMoPalette.muted)
                        Text("›")
                            .font(.system(size: 12.5))
                            .foregroundStyle(MoMoPalette.muted.opacity(0.6))
                        Text("学到的偏好", bundle: AppLanguage.resourceBundle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(MoMoPalette.ink)
                        Spacer(minLength: 8)
                        if let onClose {
                            Button(action: onClose) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(colors.secondaryInk)
                                    .frame(width: 26, height: 26)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(String(localized: "关闭", bundle: AppLanguage.resourceBundle))
                            .accessibilityLabel(String(localized: "关闭", bundle: AppLanguage.resourceBundle))
                        }
                    }
                    .padding(.horizontal, 18)
                }
                .frame(height: 44)

                Rectangle()
                    .fill(MoMoPalette.borderSubtle)
                    .frame(height: 0.5)
                    .accessibilityHidden(true)

                LearnedPreferencesView(
                    store: model.taskStore,
                    refreshTrigger: model.learnedPreferencesRefreshToken,
                    onActiveCountChanged: { learnedPreferencesActiveCount = $0 }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(MoMoPalette.pane)
        } else if let memory = active {
            let outgoing = vault.childrenByParentID[memory.id] ?? []
            let incoming = vault.backlinksByTargetID[memory.id] ?? []
            let sourceMap = model.transcriptSnapshot.sourceByIDRevision

            let backAction: (() -> Void)? = readerBackStack.last.map { prevID in
                {
                    _ = readerBackStack.popLast()
                    readerForwardStack.append(memory.id)
                    if let prev = vault.byID[prevID] {
                        expandAncestorsIfNeeded(for: prev)
                    }
                    selectedMemoryID = prevID
                }
            }
            let forwardAction: (() -> Void)? = (!readerBackStack.isEmpty || !readerForwardStack.isEmpty) ? {
                guard let nextID = readerForwardStack.popLast() else { return }
                readerBackStack.append(memory.id)
                if let next = vault.byID[nextID] {
                    expandAncestorsIfNeeded(for: next)
                }
                selectedMemoryID = nextID
            } : nil
            let backText: String? = readerBackStack.isEmpty ? nil : String(localized: "后退")

            VStack(spacing: 0) {
                DesktopNoteTopBar(
                    memory: memory,
                    backLabel: backText,
                    onBack: backAction,
                    canGoForward: !readerForwardStack.isEmpty,
                    onForward: forwardAction,
                    onDelete: { deletingMemory = memory },
                    onInstruct: model.taskStore != nil ? { prompt in
                        try await Self.dispatchInstruction(prompt, model: model)
                    } : nil,
                    onClose: onClose,
                    colors: colors
                )

                Rectangle()
                    .fill(MoMoPalette.borderSubtle)
                    .frame(height: 0.5)
                    .accessibilityHidden(true)

                MacNoteDocumentReaderHost(
                    memory: memory,
                    outgoingMemories: outgoing,
                    incomingMemories: incoming,
                    onOpenLink: { url in
                        if url.scheme?.lowercased() == "momoagent", url.host?.lowercased() == "evidence" {
                            if let idx = Int(url.lastPathComponent),
                               memory.evidence.indices.contains(idx) {
                                let ev = memory.evidence[idx]
                                if let src = sourceMap["\(ev.sourceId)|\(ev.sourceRevision)"] {
                                    readingSource = src
                                }
                            }
                            return
                        }
                        if url.scheme?.lowercased() == "momoagent", url.host?.lowercased() == "memory-id" {
                            let targetID = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
                            if vault.byID[targetID] != nil, targetID != memory.id {
                                navigateToNote(targetID, currentID: memory.id)
                            }
                            return
                        }
                        if let next = DreamMemoryLinkResolver.resolve(url: url, in: vault.activeMemories), next.id != memory.id {
                            navigateToNote(next.id, currentID: memory.id)
                            return
                        }
                        NSWorkspace.shared.open(url)
                    }
                )
                .momoScrollEdgeFade(top: 12, surface: MoMoPalette.pane)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(MoMoPalette.pane)
        } else {
            VStack(spacing: 0) {
                DesktopWindowDragRegion().frame(height: 44)
                ContentUnavailableView("选择一篇笔记", systemImage: "doc.text", description: Text("从左侧目录点击任一笔记或日志即可阅读。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(MoMoPalette.pane)
        }
    }
}

// MARK: - Mac Memory Subviews (Leaf Hover Isolation & Category Detail)

private struct MacGraphEntryPillButton: View {
    let title: String
    let accessibilityID: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 11.5, weight: .medium))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(hovered ? MoMoPalette.ink : MoMoPalette.muted)
            .padding(.horizontal, 10)
            .frame(height: 27)
            .background(
                hovered ? MoMoPalette.activeFill : MoMoPalette.ink.opacity(0.055),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(MemoryTactileScaleButtonStyle(pressedScale: 0.95))
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(accessibilityID)
    }
}

private struct MacMemoryDirectoryRow: View {
    let memory: ContextMemory
    let query: String
    let pathTitles: [String: String]
    let colors: MemoryNotebookPalette
    let isSelected: Bool
    let onActivate: () -> Void
    let onOpenPopup: () -> Void
    let onDelete: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onActivate) {
            MemoryDirectoryNoteRowContent(
                memory: memory,
                query: query,
                pathTitles: pathTitles,
                colors: colors,
                isSelected: isSelected,
                isHovered: isHovered
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityIdentifier("remote.memoryRow." + memory.id)
        .contextMenu {
            Button("复制 Markdown", systemImage: "doc.on.doc") {
                MemoryCardDigest.copyToPasteboard(memory.text)
            }
            Button("在独立窗口预览", systemImage: "macwindow") {
                onOpenPopup()
            }
            Divider()
            Button(memory.kind == "person" ? String(localized: "删除该人物") : String(localized: "忘记这条记忆"), role: .destructive) {
                onDelete()
            }
        }
    }
}

private struct MacLearnedPreferencesRow: View {
    let activeCount: Int?
    let isSelected: Bool
    let colors: MemoryNotebookPalette
    let onActivate: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onActivate) {
            MemoryLearnedPreferencesRowContent(
                activeCount: activeCount,
                colors: colors,
                isSelected: isSelected,
                isHovered: isHovered
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityIdentifier("remote.memoryRow.learnedPreferences")
    }
}

private struct MacMemoryCategoryDetailStage: View {
    let categoryID: String
    let vault: MemoryVaultSnapshot
    let activeID: String?
    let hasTaskStore: Bool
    let learnedPreferencesActiveCount: Int?
    let colors: MemoryNotebookPalette
    let v2: MemoryV2Palette
    let onBack: () -> Void
    let onOpenGraph: (MemoryGraphScope) -> Void
    let onActivateNote: (ContextMemory) -> Void
    let onActivateLearnedPreferences: () -> Void
    let onOpenPopup: (ContextMemory) -> Void
    let onDelete: (ContextMemory) -> Void

    @State private var searchQuery = ""
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var scheme

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var sourceFolder: MemoryVaultFolderNode? {
        vault.tree.rootFolders.first {
            $0.id.caseInsensitiveCompare(categoryID) == .orderedSame
        }
    }

    private var displayedFolder: MemoryVaultFolderNode? {
        guard let sourceFolder else { return nil }
        guard !trimmedQuery.isEmpty else { return sourceFolder }
        return MemoryPresentationHelper.filterFolder(sourceFolder, matching: trimmedQuery)
    }

    var body: some View {
        let kind = MemoryOverviewSnapshot.categoryKind(forRootSegment: categoryID)
        let tone = MemoryCategoryVisualTone.tone(for: kind).tokens(dark: scheme == .dark)
        let title = MemoryPresentationHelper.categoryDisplayTitle(for: kind, rawFolderSegment: sourceFolder?.name ?? categoryID)
        let symbol = MemoryPresentationHelper.categorySymbol(for: kind)
        let totalCount = sourceFolder?.totalItemCount ?? 0
        let unit = MemoryPresentationHelper.categoryDisplayUnit(for: kind, count: totalCount)
        let showsGraphButton = kind == .people || kind == .projects || kind == .life || kind == .topics || kind == .custom

        VStack(spacing: 0) {
            ZStack {
                DesktopWindowDragRegion()
                HStack(spacing: 8) {
                    Button(action: onBack) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("记忆")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .foregroundStyle(colors.secondaryInk)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(v2.subbarSurface, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(MemoryTactileScaleButtonStyle(pressedScale: 0.95))
                    .accessibilityLabel(String(localized: "返回"))

                    HStack(spacing: 6) {
                        Image(systemName: symbol)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(tone.accentInk.swiftUIColor)
                            .accessibilityHidden(true)
                        Text(title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(colors.ink)
                            .lineLimit(1)
                        if totalCount > 0 {
                            Text("\(totalCount) \(unit)")
                                .font(.system(size: 11.5, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(colors.secondaryInk)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(v2.subbarSurface, in: Capsule())
                        }
                    }

                    Spacer(minLength: 8)

                    if showsGraphButton {
                        let scope: MemoryGraphScope = (kind == .people) ? .people : .threads
                        MacGraphEntryPillButton(
                            title: kind == .people ? String(localized: "人物图谱") : String(localized: "主线图谱"),
                            accessibilityID: kind == .people
                                ? "remote.memoryCategoryGraphButton.people"
                                : "remote.memoryCategoryGraphButton.threads"
                        ) {
                            onOpenGraph(scope)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .frame(height: 44)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(MoMoPalette.borderSubtle)
                    .frame(height: 0.5)
                    .allowsHitTesting(false)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if totalCount > 6 || !searchQuery.isEmpty {
                        MemorySearchBarView(
                            query: $searchQuery,
                            isFocused: $searchFocused,
                            colors: colors,
                            v2: v2,
                            showsCancelButton: false
                        )
                    }

                    let showLearnedHere = hasTaskStore
                        && sourceFolder?.id == "core"
                        && (trimmedQuery.isEmpty
                            || String(localized: "学到的偏好", bundle: AppLanguage.resourceBundle).localizedStandardContains(trimmedQuery))

                    if showLearnedHere {
                        MacLearnedPreferencesRow(
                            activeCount: learnedPreferencesActiveCount,
                            isSelected: activeID == DesktopMemory.learnedPreferencesSelectionID,
                            colors: colors,
                            onActivate: onActivateLearnedPreferences
                        )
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
                            MacMemoryDirectoryRow(
                                memory: memory,
                                query: trimmedQuery,
                                pathTitles: vault.pathTitles,
                                colors: colors,
                                isSelected: activeID == memory.id,
                                onActivate: { onActivateNote(memory) },
                                onOpenPopup: { onOpenPopup(memory) },
                                onDelete: { onDelete(memory) }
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
                .frame(maxWidth: 720, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .momoScrollEdgeFade(top: 10, surface: v2.canvas)
        }
        .background(v2.canvas)
        .onExitCommand {
            if !searchQuery.isEmpty {
                searchQuery = ""
            } else if searchFocused {
                searchFocused = false
            } else {
                onBack()
            }
        }
    }
}

// MARK: - Pinned Top Breadcrumb & Action Bar (Outside ScrollView)

private struct DesktopNoteTopBar: View {
    let memory: ContextMemory
    let backLabel: String?
    let onBack: (() -> Void)?
    let canGoForward: Bool
    let onForward: (() -> Void)?
    let onDelete: () -> Void
    let onInstruct: ((String) async throws -> Void)?
    var onClose: (() -> Void)? = nil
    let colors: MemoryNotebookPalette

    @State private var copied = false
    @State private var showingInstructionBar = false
    @State private var instructionDraft = ""
    @State private var submittingInstruction = false
    @State private var instructionReceipt: String? = nil
    @State private var instructionError: String? = nil

    private func submitInstruction(using handler: @escaping (String) async throws -> Void) {
        let trimmed = instructionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !submittingInstruction else { return }
        let fullPrompt = MemoryCardDigest.buildInstructionPrompt(for: memory, instruction: trimmed)
        submittingInstruction = true
        instructionError = nil
        Task {
            defer { submittingInstruction = false }
            do {
                try await handler(fullPrompt)
                instructionDraft = ""
                showingInstructionBar = false
                instructionReceipt = String(localized: "已交给 MoMo 修正记忆与说话人（可在对话页查看进度，完成后自动同步）")
            } catch {
                instructionError = error.localizedDescription
            }
        }
    }

    var body: some View {
        let digest = MemoryCardDigest.cached(for: memory)

        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                DesktopWindowDragRegion()
                HStack(alignment: .center, spacing: 8) {
                    if onBack != nil || onForward != nil {
                        HStack(spacing: 1) {
                            Button {
                                onBack?()
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(onBack != nil ? colors.ink : colors.secondaryInk.opacity(0.35))
                                    .frame(width: 24, height: 24)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(onBack == nil)
                            .help(backLabel ?? String(localized: "后退"))
                            .accessibilityLabel(backLabel ?? String(localized: "返回"))

                            if onForward != nil {
                                Button {
                                    onForward?()
                                } label: {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(canGoForward ? colors.ink : colors.secondaryInk.opacity(0.35))
                                        .frame(width: 24, height: 24)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .disabled(!canGoForward)
                                .help("前进")
                                .accessibilityLabel("前进")
                            }
                        }
                        .padding(2)
                        .momoElevatedCard(cornerRadius: 999, shadowStrength: 0.4)
                    }

                    let crumb = MemoryVaultTree.breadcrumbText(for: memory)
                    HStack(spacing: 5) {
                        Image(systemName: DreamMemoryCategory.folderSymbol(for: memory.kind))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(colors.secondaryInk)
                        if crumb != digest.title && !crumb.hasSuffix(digest.title) {
                            Text(crumb)
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(colors.secondaryInk)
                                .lineLimit(1)
                                .truncationMode(.head)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(colors.secondaryInk.opacity(0.5))
                        }
                        Text(digest.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(colors.ink)
                            .lineLimit(1)
                    }
                    .accessibilityHidden(true)

                    Spacer(minLength: 8)

                    if onInstruct != nil {
                        Button {
                            showingInstructionBar.toggle()
                            instructionError = nil
                        } label: {
                            HStack(spacing: 4.5) {
                                Image(systemName: "wand.and.stars")
                                    .font(.system(size: 11, weight: .medium))
                                Text("指令修改")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(showingInstructionBar ? colors.ink : colors.secondaryInk)
                            .padding(.horizontal, 10)
                            .frame(height: 27)
                            .momoElevatedCard(cornerRadius: 999, isFocused: showingInstructionBar, shadowStrength: 0.45)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(MoMoPressableButtonStyle(scale: 0.96))
                        .help("通过自然语言指令让 MoMo 修改这篇记忆或纠正说话人")
                        .accessibilityIdentifier("remote.memoryInstructToggle")
                    }

                    Menu {
                        Button {
                            MemoryCardDigest.copyToPasteboard(memory.text)
                            copied = true
                        } label: {
                            Label(copied ? "已复制 Markdown" : "复制 Markdown", systemImage: "doc.on.doc")
                        }
                        Button {
                            MemoryCardDigest.shareText(memory.text)
                        } label: {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        Divider()
                        Button(role: .destructive, action: onDelete) {
                            Label(memory.kind == "person" ? "删除该人物" : "忘记这条记忆", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(colors.secondaryInk)
                            .frame(width: 27, height: 27)
                            .momoElevatedCard(cornerRadius: 999, shadowStrength: 0.45)
                            .contentShape(Circle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("更多操作")
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("remote.inlineMemoryMore")

                    if let onClose {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(colors.secondaryInk)
                                .frame(width: 26, height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("收起记忆详情")
                        .accessibilityLabel("收起记忆详情")
                    }
                }
                .padding(.horizontal, 14)
            }
            .frame(height: 44)

            if showingInstructionBar, let onInstruct {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(colors.secondaryInk)
                        TextField("告诉 MoMo 怎么改（如：这个 OKR 是 shengli 说的，帮我纠正说话人和相关记忆）…", text: $instructionDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .disabled(submittingInstruction)
                            .onSubmit {
                                submitInstruction(using: onInstruct)
                            }
                            .accessibilityIdentifier("remote.memoryInstructInput")

                        if submittingInstruction {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button {
                                submitInstruction(using: onInstruct)
                            } label: {
                                Text("发送")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(instructionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? colors.secondaryInk : MoMoPalette.canvas)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 4.5)
                                    .background(
                                        instructionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                            ? colors.surface
                                            : colors.ink,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(instructionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("remote.memoryInstructSend")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .momoElevatedCard(cornerRadius: 999, shadowStrength: 0.5)

                    if let instructionError {
                        Text(instructionError)
                            .font(.system(size: 11.5))
                            .foregroundStyle(MoMoPalette.failure)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            } else if let receipt = instructionReceipt {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MoMoPalette.success)
                    Text(receipt)
                        .font(.system(size: 12))
                        .foregroundStyle(colors.secondaryInk)
                    Spacer()
                    Button {
                        instructionReceipt = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(colors.secondaryInk)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(colors.surface.opacity(0.55), in: Capsule())
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            }
        }
        .onChange(of: memory.id) {
            instructionError = nil
            instructionReceipt = nil
        }
    }
}

// MARK: - Native AppKit 120fps Tiled Note Document Reader (NSTextView as NSScrollView.documentView)

private enum MacVaultPalette {
    nonisolated static var ink: NSColor { NSColor(named: "PhoneInk") ?? .labelColor }
    nonisolated static var muted: NSColor { NSColor(named: "PhoneMuted") ?? .secondaryLabelColor }
}

private enum MacFullNoteComposer {
    final class ComposedNote: NSObject, @unchecked Sendable {
        let key: String
        let memoryID: String
        let attributedString: NSAttributedString
        let quoteCharRanges: [NSRange]
        let ruleCharIndices: [Int]

        init(
            key: String,
            memoryID: String,
            attributedString: NSAttributedString,
            quoteCharRanges: [NSRange],
            ruleCharIndices: [Int]
        ) {
            self.key = key
            self.memoryID = memoryID
            self.attributedString = attributedString
            self.quoteCharRanges = quoteCharRanges
            self.ruleCharIndices = ruleCharIndices
        }
    }

    private nonisolated(unsafe) static let cache: NSCache<NSString, ComposedNote> = {
        let c = NSCache<NSString, ComposedNote>()
        c.countLimit = 256
        return c
    }()

    private nonisolated static let linkColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
            : NSColor(srgbRed: 0.11, green: 0.11, blue: 0.11, alpha: 1.0)
    }

    private nonisolated static let linkUnderlineColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(white: 1.0, alpha: 0.24)
            : NSColor(white: 0.0, alpha: 0.20)
    }

    nonisolated static func makeCacheKey(
        memory: ContextMemory,
        outgoing: [ContextMemory],
        incoming: [ContextMemory]
    ) -> String {
        var hasher = Hasher()
        hasher.combine(memory.id)
        hasher.combine(memory.revision)
        hasher.combine(memory.text.utf8.count)
        hasher.combine(outgoing.map(\.id))
        hasher.combine(incoming.map(\.id))
        return "v4|\(memory.id)|\(memory.revision)|\(outgoing.count)|\(incoming.count)|\(hasher.finalize())"
    }

    nonisolated static func cached(
        memory: ContextMemory,
        outgoing: [ContextMemory],
        incoming: [ContextMemory]
    ) -> ComposedNote? {
        let key = makeCacheKey(memory: memory, outgoing: outgoing, incoming: incoming)
        return cache.object(forKey: key as NSString)
    }

    nonisolated static func compose(
        memory: ContextMemory,
        outgoing: [ContextMemory],
        incoming: [ContextMemory]
    ) -> ComposedNote {
        let key = makeCacheKey(memory: memory, outgoing: outgoing, incoming: incoming)
        let nsKey = key as NSString
        if let hit = cache.object(forKey: nsKey) {
            return hit
        }

        let digest = MemoryCardDigest.cached(for: memory)
        let ink = MacVaultPalette.ink
        let muted = MacVaultPalette.muted

        let result = NSMutableAttributedString()
        var shiftedQuotes: [NSRange] = []
        var ruleIndices: [Int] = []

        // 1. Editorial H1 Title + Quiet Optional Date (no top strikethrough rule)
        let hasSeparateDate = (digest.dateBadge != nil) && !digest.title.contains(digest.dateBadge!)
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.lineSpacing = 3
        titleStyle.paragraphSpacing = hasSeparateDate ? 5 : 22
        result.append(NSAttributedString(
            string: digest.title + "\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: 19, weight: .semibold),
                .kern: -0.35,
                .foregroundColor: ink,
                .paragraphStyle: titleStyle
            ]
        ))

        if let date = digest.dateBadge, hasSeparateDate {
            let dateStyle = NSMutableParagraphStyle()
            dateStyle.lineSpacing = 3
            dateStyle.paragraphSpacing = 22
            result.append(NSAttributedString(
                string: date + "\n",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: muted,
                    .paragraphStyle: dateStyle
                ]
            ))
        }

        // 2. Main Markdown Body
        let bodyMarkdown = digest.isNotebookMarkdown ? digest.cleanedNotebookMarkdown : memory.text
        let bodyRendered = MacMarkdownRenderer.render(
            markdown: bodyMarkdown,
            handwriting: true,
            plainTextOnly: !digest.isNotebookMarkdown
        )
        let bodyOffset = result.length
        result.append(bodyRendered.attributedString)
        for qr in bodyRendered.quoteCharRanges {
            shiftedQuotes.append(NSRange(location: qr.location + bodyOffset, length: qr.length))
        }

        // 3. Bidirectional Links & Evidence Footer
        let hasFooter = !outgoing.isEmpty || !digest.linkedPaths.isEmpty || !incoming.isEmpty || !memory.evidence.isEmpty
        if hasFooter {
            if !result.string.hasSuffix("\n") {
                result.append(NSAttributedString(string: "\n"))
            }
            let sepStyle = NSMutableParagraphStyle()
            sepStyle.paragraphSpacingBefore = 24
            sepStyle.paragraphSpacing = 20
            let sepCharIndex = result.length
            result.append(NSAttributedString(
                string: "\u{200B}\n",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 4),
                    .paragraphStyle: sepStyle
                ]
            ))
            ruleIndices.append(sepCharIndex)

            let secHeaderStyle = NSMutableParagraphStyle()
            secHeaderStyle.paragraphSpacingBefore = 6
            secHeaderStyle.paragraphSpacing = 8

            let rowStyle = NSMutableParagraphStyle()
            rowStyle.firstLineHeadIndent = 0
            rowStyle.headIndent = 18
            rowStyle.lineSpacing = 4
            rowStyle.paragraphSpacing = 6

            // Outgoing Links
            if !outgoing.isEmpty {
                result.append(NSAttributedString(
                    string: String(localized: "关联笔记 · \(outgoing.count)") + "\n",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                        .kern: 0.2,
                        .foregroundColor: muted,
                        .paragraphStyle: secHeaderStyle
                    ]
                ))
                for (idx, item) in outgoing.enumerated() {
                    let isLastItem = idx == outgoing.count - 1
                    let itemStyle = rowStyle.mutableCopy() as! NSMutableParagraphStyle
                    if isLastItem { itemStyle.paragraphSpacing = 14 }
                    let targetTitle = MemoryCardDigest.cached(for: item).title
                    let encodedID = item.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.id
                    let line = NSMutableAttributedString()
                    line.append(NSAttributedString(
                        string: "↗  ",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                            .foregroundColor: muted,
                            .paragraphStyle: itemStyle
                        ]
                    ))
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                        .foregroundColor: linkColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .underlineColor: linkUnderlineColor,
                        .paragraphStyle: itemStyle
                    ]
                    if let url = URL(string: "momoagent://memory-id/\(encodedID)") {
                        attrs[.link] = url
                        attrs[.cursor] = NSCursor.pointingHand
                    }
                    line.append(NSAttributedString(string: targetTitle, attributes: attrs))
                    line.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 13), .paragraphStyle: itemStyle]))
                    result.append(line)
                }
            } else if !digest.linkedPaths.isEmpty {
                result.append(NSAttributedString(
                    string: String(localized: "关联笔记 · \(digest.linkedPaths.count)") + "\n",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                        .kern: 0.2,
                        .foregroundColor: muted,
                        .paragraphStyle: secHeaderStyle
                    ]
                ))
                for (idx, relPath) in digest.linkedPaths.enumerated() {
                    let isLastItem = idx == digest.linkedPaths.count - 1
                    let itemStyle = rowStyle.mutableCopy() as! NSMutableParagraphStyle
                    if isLastItem { itemStyle.paragraphSpacing = 14 }
                    let friendly = MemoryCardDigest.humanizeNotebookPath(relPath)
                    let encoded = relPath
                        .split(separator: "/")
                        .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
                        .joined(separator: "/")
                    let line = NSMutableAttributedString()
                    line.append(NSAttributedString(
                        string: "↗  ",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                            .foregroundColor: muted,
                            .paragraphStyle: itemStyle
                        ]
                    ))
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                        .foregroundColor: linkColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .underlineColor: linkUnderlineColor,
                        .paragraphStyle: itemStyle
                    ]
                    if let url = URL(string: "momoagent://memory/\(encoded)") {
                        attrs[.link] = url
                        attrs[.cursor] = NSCursor.pointingHand
                    }
                    line.append(NSAttributedString(string: friendly, attributes: attrs))
                    line.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 13), .paragraphStyle: itemStyle]))
                    result.append(line)
                }
            }

            // Backlinks (Linked Mentions)
            if !incoming.isEmpty {
                result.append(NSAttributedString(
                    string: String(localized: "被以下笔记提及 · \(incoming.count)") + "\n",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                        .kern: 0.2,
                        .foregroundColor: muted,
                        .paragraphStyle: secHeaderStyle
                    ]
                ))
                for backlink in incoming {
                    let bDigest = MemoryCardDigest.cached(for: backlink)
                    let encodedID = backlink.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? backlink.id
                    let titleRowStyle = NSMutableParagraphStyle()
                    titleRowStyle.paragraphSpacingBefore = 4
                    titleRowStyle.paragraphSpacing = bDigest.highlights.isEmpty ? 8 : 3

                    let itemStr = NSMutableAttributedString()
                    itemStr.append(NSAttributedString(
                        string: "↩  ",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                            .foregroundColor: muted,
                            .paragraphStyle: titleRowStyle
                        ]
                    ))
                    var linkAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                        .foregroundColor: linkColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .underlineColor: linkUnderlineColor,
                        .paragraphStyle: titleRowStyle
                    ]
                    if let url = URL(string: "momoagent://memory-id/\(encodedID)") {
                        linkAttrs[.link] = url
                        linkAttrs[.cursor] = NSCursor.pointingHand
                    }
                    itemStr.append(NSAttributedString(string: bDigest.title, attributes: linkAttrs))
                    itemStr.append(NSAttributedString(
                        string: "   \(bDigest.badge.title)\n",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                            .foregroundColor: muted,
                            .paragraphStyle: titleRowStyle
                        ]
                    ))
                    result.append(itemStr)

                    if let snippet = bDigest.highlights.first, !snippet.isEmpty {
                        let snipStyle = NSMutableParagraphStyle()
                        snipStyle.firstLineHeadIndent = 18
                        snipStyle.headIndent = 18
                        snipStyle.lineSpacing = 3.5
                        snipStyle.paragraphSpacing = 10
                        let clipped = snippet.count > 120 ? String(snippet.prefix(120)) + "…" : snippet
                        result.append(NSAttributedString(
                            string: clipped + "\n",
                            attributes: [
                                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                                .foregroundColor: muted,
                                .paragraphStyle: snipStyle
                            ]
                        ))
                    }
                }
            }

            // Evidence links
            if !memory.evidence.isEmpty {
                result.append(NSAttributedString(
                    string: String(localized: "原音证据 · \(memory.evidence.count)") + "\n",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                        .kern: 0.2,
                        .foregroundColor: muted,
                        .paragraphStyle: secHeaderStyle
                    ]
                ))
                let evStyle = NSMutableParagraphStyle()
                evStyle.firstLineHeadIndent = 0
                evStyle.headIndent = 18
                evStyle.lineSpacing = 4.5
                evStyle.paragraphSpacing = 7
                for (idx, ev) in memory.evidence.enumerated() {
                    let quoteSnippet = ev.quote.trimmingCharacters(in: .whitespacesAndNewlines)
                    let shortQuote = quoteSnippet.count > 80 ? String(quoteSnippet.prefix(80)) + "…" : quoteSnippet
                    let line = NSMutableAttributedString()
                    line.append(NSAttributedString(
                        string: "⏱  「\(shortQuote)」  ",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                            .foregroundColor: muted,
                            .paragraphStyle: evStyle
                        ]
                    ))
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                        .foregroundColor: linkColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .underlineColor: linkUnderlineColor,
                        .paragraphStyle: evStyle
                    ]
                    if let url = URL(string: "momoagent://evidence/\(idx)") {
                        attrs[.link] = url
                        attrs[.cursor] = NSCursor.pointingHand
                    }
                    line.append(NSAttributedString(string: String(localized: "查看原音"), attributes: attrs))
                    line.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 12), .paragraphStyle: evStyle]))
                    result.append(line)
                }
            }
        }

        let composed = ComposedNote(
            key: key,
            memoryID: memory.id,
            attributedString: result,
            quoteCharRanges: shiftedQuotes,
            ruleCharIndices: ruleIndices
        )
        cache.setObject(composed, forKey: nsKey)
        return composed
    }
}

private final class MacNoteDocumentTextView: NSTextView {
    var currentComposedKey: String = ""
    var currentMemoryID: String = ""
    var quoteCharRanges: [NSRange] = []
    var ruleCharIndices: [Int] = []

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let lm = layoutManager, let tc = textContainer, let ts = textStorage else { return }
        let origin = textContainerOrigin
        let totalLen = ts.length
        let containerDirty = dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let visibleGlyphs = lm.glyphRange(forBoundingRectWithoutAdditionalLayout: containerDirty, in: tc)
        guard visibleGlyphs.length > 0 else { return }
        let visibleChars = lm.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        let ink = MacVaultPalette.ink

        if !ruleCharIndices.isEmpty {
            ink.withAlphaComponent(0.085).setFill()
            for charIdx in ruleCharIndices where charIdx >= visibleChars.location && charIdx < min(totalLen, NSMaxRange(visibleChars)) {
                let gIdx = lm.glyphIndexForCharacter(at: charIdx)
                let lineRect = lm.lineFragmentRect(forGlyphAt: gIdx, effectiveRange: nil)
                let y = origin.y + floor(lineRect.midY)
                let ruleRect = NSRect(x: origin.x, y: y, width: tc.containerSize.width, height: 0.5)
                if ruleRect.intersects(dirtyRect) {
                    ruleRect.fill()
                }
            }
        }

        if !quoteCharRanges.isEmpty {
            ink.withAlphaComponent(0.18).setFill()
            for charRange in quoteCharRanges where charRange.location >= 0 && NSMaxRange(charRange) <= totalLen {
                guard NSIntersectionRange(charRange, visibleChars).length > 0 else { continue }
                let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
                let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                guard rect.height > 1 else { continue }
                let barRect = NSRect(
                    x: origin.x + 0.5,
                    y: origin.y + rect.minY + 1,
                    width: 2,
                    height: max(4, rect.height - 2)
                )
                if barRect.intersects(dirtyRect) {
                    NSBezierPath(roundedRect: barRect, xRadius: 1, yRadius: 1).fill()
                }
            }
        }
    }
}

private final class MacNoteDocumentScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let tv = documentView as? MacNoteDocumentTextView else { return }
        let vw = max(220, contentView.bounds.width)
        let readableWidth = max(180, min(740, floor(vw - 88)))
        let sideInset = max(28, floor((vw - readableWidth) * 0.5))
        if abs(tv.textContainerInset.width - sideInset) >= 0.5 || abs(tv.textContainerInset.height - 26) >= 0.5 {
            tv.textContainerInset = NSSize(width: sideInset, height: 26)
        }
        if abs(tv.frame.width - vw) >= 0.5 {
            tv.setFrameSize(NSSize(width: vw, height: tv.frame.height))
        }
    }
}

private struct MacNoteDocumentReaderHost: View {
    let memory: ContextMemory
    let outgoingMemories: [ContextMemory]
    let incomingMemories: [ContextMemory]
    let onOpenLink: (URL) -> Void
    @State private var composedNote: MacFullNoteComposer.ComposedNote?

    private var triggerKey: String {
        MacFullNoteComposer.makeCacheKey(
            memory: memory,
            outgoing: outgoingMemories,
            incoming: incomingMemories
        )
    }

    var body: some View {
        MacNoteDocumentReader(
            composed: composedNote ?? MacFullNoteComposer.cached(
                memory: memory,
                outgoing: outgoingMemories,
                incoming: incomingMemories
            ),
            onOpenLink: onOpenLink
        )
        .task(id: triggerKey) {
            let mem = memory
            let out = outgoingMemories
            let inc = incomingMemories
            if let hit = MacFullNoteComposer.cached(memory: mem, outgoing: out, incoming: inc) {
                composedNote = hit
                return
            }
            let built = await Task.detached(priority: .userInitiated) {
                MacFullNoteComposer.compose(memory: mem, outgoing: out, incoming: inc)
            }.value
            guard !Task.isCancelled else { return }
            composedNote = built
        }
    }
}

private struct MacNoteDocumentReader: NSViewRepresentable {
    let composed: MacFullNoteComposer.ComposedNote?
    let onOpenLink: (URL) -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onOpenLink: (URL) -> Void
        weak var textView: MacNoteDocumentTextView?

        init(onOpenLink: @escaping (URL) -> Void) {
            self.onOpenLink = onOpenLink
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = link as? URL {
                onOpenLink(url)
                return true
            }
            if let str = link as? String, let url = URL(string: str) {
                onOpenLink(url)
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onOpenLink: onOpenLink)
    }

    func makeNSView(context: Context) -> MacNoteDocumentScrollView {
        let scrollView = MacNoteDocumentScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder

        let textView = MacNoteDocumentTextView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.drawsBackground = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.usesFontPanel = false
        textView.usesFindBar = true
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView.textContainerInset = NSSize(width: 44, height: 26)
        textView.textContainer?.containerSize = NSSize(width: 552, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.setAccessibilityIdentifier("remote.memoryText")
        textView.delegate = context.coordinator

        context.coordinator.textView = textView
        scrollView.documentView = textView
        apply(to: textView, in: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: MacNoteDocumentScrollView, context: Context) {
        context.coordinator.onOpenLink = onOpenLink
        guard let textView = context.coordinator.textView else { return }
        apply(to: textView, in: scrollView)
    }

    private func apply(to textView: MacNoteDocumentTextView, in scrollView: MacNoteDocumentScrollView) {
        guard let composed else { return }
        guard textView.currentComposedKey != composed.key else { return }
        let noteChanged = textView.currentMemoryID != composed.memoryID
        textView.currentComposedKey = composed.key
        textView.currentMemoryID = composed.memoryID
        textView.quoteCharRanges = composed.quoteCharRanges
        textView.ruleCharIndices = composed.ruleCharIndices
        if textView.selectedRange().length > 0 {
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }
        textView.textStorage?.setAttributedString(composed.attributedString)
        textView.needsDisplay = true
        if noteChanged {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
}

// MARK: - Secondary Popup Detail Sheet

private struct DesktopMemoryDetail: View {
    let model: DesktopModel
    @State var memory: ContextMemory
    @State private var navigationStack: [ContextMemory] = []
    @State private var forwardStack: [ContextMemory] = []
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var forgetting = false
    @State private var error: String?
    @State private var source: ContextSource?

    private var vault: MemoryVaultSnapshot {
        model.vaultSnapshot
    }

    private func push(_ next: ContextMemory) {
        guard next.id != memory.id else { return }
        navigationStack.append(memory)
        forwardStack.removeAll()
        memory = next
    }

    var body: some View {
        let backAction: (() -> Void)? = navigationStack.last.map { prev in
            {
                _ = navigationStack.popLast()
                forwardStack.append(memory)
                memory = prev
            }
        }
        let forwardAction: (() -> Void)? = (!navigationStack.isEmpty || !forwardStack.isEmpty) ? {
            guard let next = forwardStack.popLast() else { return }
            navigationStack.append(memory)
            memory = next
        } : nil
        let siblings = vault.siblingsByMemoryID[memory.id] ?? [memory]
        let outgoing = vault.childrenByParentID[memory.id] ?? []
        let incoming = vault.backlinksByTargetID[memory.id] ?? []
        let sourceMap = model.transcriptSnapshot.sourceByIDRevision

        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ClientMemoryContent(
                    memory: memory,
                    allMemories: vault.activeMemories,
                    siblingItems: siblings,
                    precomputedOutgoing: outgoing,
                    precomputedIncoming: incoming,
                    onSelectSibling: {
                        navigationStack.removeAll()
                        forwardStack.removeAll()
                        memory = $0
                    },
                    onSelectLinkedMemory: { push($0) },
                    backLabel: String(localized: "后退"),
                    onBack: backAction,
                    canGoForward: !forwardStack.isEmpty,
                    onForward: forwardAction,
                    onDelete: { confirming = true },
                    onClose: { dismiss() },
                    borderless: true,
                    sourceLookup: { ev in
                        sourceMap["\(ev.sourceId)|\(ev.sourceRevision)"]
                    },
                    onOpenSource: { rec in
                        source = rec
                    },
                    onInstruct: model.taskStore != nil ? { prompt in
                        try await DesktopMemory.dispatchInstruction(prompt, model: model)
                    } : nil
                )

                if let error {
                    Text(error).foregroundStyle(MoMoPalette.failure).padding(.horizontal, 6)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .frame(width: 560, height: 480)
        .background(MoMoPalette.paper)
        .environment(\.openURL, OpenURLAction { url in
            if let next = DreamMemoryLinkResolver.resolve(url: url, in: vault.activeMemories), next.id != memory.id {
                push(next)
                return .handled
            }
            return .systemAction
        })
        .confirmationDialog(
            memory.kind == "person" ? "删除该人物档案？" : "忘记这条记忆？",
            isPresented: $confirming,
            titleVisibility: .visible
        ) {
            Button(memory.kind == "person" ? "删除" : "忘记", role: .destructive) {
                forgetting = true
                Task {
                    defer { forgetting = false }
                    do { try await model.forgetMemory(memory); dismiss() } catch { self.error = error.localizedDescription }
                }
            }
        } message: {
            Text(memory.kind == "person" ? "删除人物笔记和 Mac 上明确关联的非本人声纹。未关联的声纹保留。" : "原始录音和聊天记录仍保留。")
        }
        .sheet(item: $source) { source in
            DesktopSourceReader(model: model, source: source, close: { self.source = nil }, onDiscuss: { self.source = nil; dismiss() })
                .frame(width: 600, height: 520)
                .background(MoMoPalette.canvas)
        }
    }
}
