import SwiftUI
import MoMoAgentClient
import MoMoContracts
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Library ("资源库") Primary View

enum SpaceContentSegment: String, CaseIterable, Identifiable {
    case files
    case media

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: String(localized: "文件")
        case .media: String(localized: "影音")
        }
    }
}

private struct SpaceMediaSection: Identifiable, Equatable {
    let id: String
    let title: String
    let items: [SpaceItem]
}

struct SpaceGalleryView: View {
    let spaceStore: SpaceStore
    let taskStore: RemoteTaskStore?
    var isTabSelected: Bool = true
    var allowsAutoRefresh: () -> Bool = { true }
    let onAskMoMo: (SpaceItem) -> Void
    let onJumpToMessage: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var segmentNamespace

    @State private var segment: SpaceContentSegment
    @State private var onlyStarred = false
    @State private var showingSearch: Bool
    @State private var searchQuery: String
    @State private var showingAddSheet = false
    @State private var previewAttachment: AgentAttachment?
    @State private var previewSourceItem: SpaceItem?
    @State private var previewNoteItem: SpaceItem?
    @State private var derivedFiles: [SpaceItem] = []
    @State private var derivedMediaSections: [SpaceMediaSection] = []
    @State private var derivedMediaCount = 0
    @FocusState private var searchFieldFocused: Bool

    init(
        spaceStore: SpaceStore,
        taskStore: RemoteTaskStore?,
        isTabSelected: Bool = true,
        initialSegment: SpaceContentSegment = .files,
        initialSearchQuery: String = "",
        allowsAutoRefresh: @escaping () -> Bool = { true },
        onAskMoMo: @escaping (SpaceItem) -> Void,
        onJumpToMessage: @escaping (String) -> Void
    ) {
        self.spaceStore = spaceStore
        self.taskStore = taskStore
        self.isTabSelected = isTabSelected
        self.allowsAutoRefresh = allowsAutoRefresh
        self.onAskMoMo = onAskMoMo
        self.onJumpToMessage = onJumpToMessage
        let trimmed = initialSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        _segment = State(initialValue: initialSegment)
        _searchQuery = State(initialValue: trimmed)
        _showingSearch = State(initialValue: !trimmed.isEmpty)
    }

    private var activeVisibleCount: Int {
        segment == .files ? derivedFiles.count : derivedMediaCount
    }

    var body: some View {
        Group {
            #if os(macOS)
            VStack(spacing: 0) {
                macHeaderBar
                Divider().overlay(MoMoPalette.line)
                mainScrollContent
            }
            .background(MoMoPalette.canvas)
            #else
            mainScrollContent
                .background(MoMoPalette.paper.ignoresSafeArea())
                .navigationTitle(String(localized: "资源库"))
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84)) {
                                onlyStarred.toggle()
                            }
                        } label: {
                            Image(systemName: onlyStarred ? "bookmark.fill" : "bookmark")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .accessibilityLabel(onlyStarred ? "取消仅看收藏" : "只看收藏")
                        .accessibilityIdentifier("space.scope.starred")

                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                                showingSearch.toggle()
                                if !showingSearch {
                                    searchQuery = ""
                                    searchFieldFocused = false
                                } else {
                                    searchFieldFocused = true
                                }
                            }
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .accessibilityLabel("搜索资源库")
                        .accessibilityIdentifier("space.search.toggle")

                        Button {
                            showingAddSheet = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 16, weight: .medium))
                        }
                        .accessibilityLabel("新建笔记到资源库")
                        .accessibilityIdentifier("space.add")
                    }
                }
            #endif
        }
        .onAppear {
            rebuildDerivedLists()
        }
        .onChange(of: spaceStore.items) { _, _ in
            rebuildDerivedLists()
        }
        .onChange(of: spaceStore.starredIDs) { _, _ in
            rebuildDerivedLists()
        }
        .onChange(of: onlyStarred) { _, _ in
            rebuildDerivedLists()
        }
        .onChange(of: searchQuery) { _, _ in
            rebuildDerivedLists()
        }
        .task(id: isTabSelected) {
            guard isTabSelected else { return }
            spaceStore.markSpaceSeen()
            guard allowsAutoRefresh() else { return }
            await spaceStore.refresh(minimumInterval: 10)
        }
        .onChange(of: previewAttachment == nil) { _, cleared in
            if cleared { previewSourceItem = nil }
        }
        .clientAttachmentPreviewPresenter(
            $previewAttachment,
            initialAction: .preview,
            store: taskStore,
            spaceContext: previewSourceItem.map { item in
                AttachmentSpaceContext(
                    spaceStore: spaceStore,
                    itemID: item.id,
                    title: item.title,
                    messageID: item.messageID,
                    onAskMoMo: {
                        previewAttachment = nil
                        onAskMoMo(item)
                    },
                    onJumpToMessage: item.messageID.map { mid in
                        {
                            previewAttachment = nil
                            onJumpToMessage(mid)
                        }
                    }
                )
            }
        )
        .sheet(item: $previewNoteItem) { item in
            SpaceNoteDirectViewer(
                item: item,
                spaceStore: spaceStore,
                onAskMoMo: {
                    previewNoteItem = nil
                    onAskMoMo(item)
                },
                onJumpToMessage: item.messageID.map { mid in
                    {
                        previewNoteItem = nil
                        onJumpToMessage(mid)
                    }
                }
            )
        }
        .sheet(isPresented: $showingAddSheet) {
            SpaceQuickAddSheet(spaceStore: spaceStore) {
                onlyStarred = false
                segment = .files
            }
            #if os(iOS)
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
            .presentationBackground(MoMoPalette.sheetBackdrop)
            #endif
        }
    }

    // MARK: - Main Scroll Area

    private var mainScrollContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                topControlsArea

                if spaceStore.needsServerUpgrade && spaceStore.items.isEmpty {
                    legacyUpgradeState
                } else if spaceStore.isLoading && spaceStore.items.isEmpty {
                    ProgressView()
                        .padding(.top, 64)
                } else if activeVisibleCount == 0 {
                    emptyState
                } else if segment == .files {
                    filesListSection
                } else {
                    mediaGridSections
                }

                if spaceStore.isLoadingMore {
                    ProgressView()
                        .padding(.vertical, 18)
                } else if spaceStore.hasMore && activeVisibleCount > 0 && (onlyStarred || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    Button("加载更早内容") {
                        Task { await spaceStore.loadMore() }
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MoMoPalette.muted)
                    .padding(.vertical, 16)
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 32)
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.immediately)
        #endif
        .refreshable {
            await spaceStore.refresh(force: true)
        }
    }

    private var topControlsArea: some View {
        VStack(spacing: 10) {
            #if os(iOS)
            if showingSearch {
                searchInputPill
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            liquidGlassSegmentBar
            #endif

            if onlyStarred {
                HStack {
                    Text("仅看收藏 · \(activeVisibleCount) 项")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MoMoPalette.muted)
                    Spacer()
                    Button("查看全部") {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            onlyStarred = false
                        }
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MoMoPalette.ink)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    #if os(macOS)
    private var macHeaderBar: some View {
        HStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("资源库")
                    .font(.system(size: 20, weight: .bold))
                    .tracking(-0.3)
                    .foregroundStyle(MoMoPalette.ink)
                if let total = spaceStore.totalCount, total > 0 {
                    Text("\(total)")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(MoMoPalette.tertiaryInk)
                }
            }

            liquidGlassSegmentBar
                .frame(width: 176)

            Spacer(minLength: 8)

            searchInputPill
                .frame(maxWidth: 240)

            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    onlyStarred.toggle()
                }
            } label: {
                Image(systemName: onlyStarred ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(onlyStarred ? MoMoPalette.canvas : MoMoPalette.ink)
                    .frame(width: 32, height: 32)
                    .background(onlyStarred ? MoMoPalette.ink : MoMoPalette.sheetPill, in: Circle())
            }
            .buttonStyle(.plain)
            .help(onlyStarred ? "查看全部" : "只看收藏")
            .accessibilityIdentifier("space.scope.starred")

            Button {
                showingAddSheet = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(MoMoPalette.ink)
                    .frame(width: 32, height: 32)
                    .background(MoMoPalette.sheetPill, in: Circle())
            }
            .buttonStyle(.plain)
            .help("新建笔记到资源库")
            .accessibilityIdentifier("space.add")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }
    #endif

    // MARK: - Liquid Glass Segmented Capsule ("文件" | "影音")

    private var liquidGlassSegmentBar: some View {
        let track = HStack(spacing: 0) {
            ForEach(SpaceContentSegment.allCases) { option in
                let selected = segment == option
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84)) {
                        segment = option
                    }
                } label: {
                    Text(option.title)
                        .font(.system(size: 14, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? MoMoPalette.ink : MoMoPalette.muted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(activeThumbFill)
                                    .shadow(
                                        color: colorScheme == .dark ? .black.opacity(0.32) : .black.opacity(0.08),
                                        radius: 4,
                                        y: 1.5
                                    )
                                    .matchedGeometryEffect(id: "space.segment.thumb", in: segmentNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("space.segment.\(option.rawValue)")
            }
        }
        .padding(4)

        return Group {
            if reduceTransparency {
                track
                    .background(MoMoPalette.sheetPill, in: Capsule())
                    .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
            } else {
                #if os(iOS)
                if #available(iOS 26, *) {
                    track.glassEffect(.regular, in: .capsule)
                } else {
                    track
                        .background(.regularMaterial, in: Capsule())
                        .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
                }
                #else
                track
                    .background(MoMoPalette.sheetPill, in: Capsule())
                    .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
                #endif
            }
        }
    }

    private var activeThumbFill: Color {
        colorScheme == .dark
            ? Color(.sRGB, red: 66/255, green: 66/255, blue: 72/255, opacity: 0.94)
            : Color.white.opacity(0.96)
    }

    private var searchInputPill: some View {
        let field = HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(MoMoPalette.muted)
            TextField("搜索标题、文档或笔记", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(MoMoPalette.ink)
                .focused($searchFieldFocused)
                .accessibilityIdentifier("space.search")
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(MoMoPalette.muted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)

        return Group {
            #if os(iOS)
            if !reduceTransparency, #available(iOS 26, *) {
                field.glassEffect(.regular, in: .capsule)
            } else {
                field
                    .background(MoMoPalette.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
            }
            #else
            field
                .background(MoMoPalette.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
            #endif
        }
    }

    // MARK: - Files Single-Column Editorial List

    private var filesListSection: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(derivedFiles.enumerated()), id: \.element.id) { idx, item in
                SpaceFileRowView(
                    item: item,
                    isStarred: item.starred,
                    showsTopDivider: idx > 0,
                    onOpen: { openItemDirectly(item) },
                    onToggleStar: { toggleStar(for: item) },
                    onAskMoMo: { onAskMoMo(item) },
                    onJumpToMessage: item.messageID.map { mid in { onJumpToMessage(mid) } },
                    onDeleteManualNote: item.isManualNote && !item.isOptimisticPending ? {
                        Task { await spaceStore.deleteManualNote(itemID: item.id) }
                    } : nil
                )
                .onAppear {
                    triggerLoadMoreIfNeeded(for: item)
                }
            }
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Media 3-Column Pure Visual Grid (Zero Horizontal Overflow / Zero Overlap)

    private var mediaGridColumns: [GridItem] {
        #if os(macOS)
        let count = 4
        #else
        let count = 3
        #endif
        return Array(repeating: GridItem(.flexible(minimum: 0, maximum: .infinity), spacing: 4), count: count)
    }

    private var mediaGridSections: some View {
        LazyVStack(alignment: .leading, spacing: 18) {
            ForEach(derivedMediaSections) { section in
                VStack(alignment: .leading, spacing: 8) {
                    Text(section.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted)
                        .padding(.horizontal, 4)

                    LazyVGrid(columns: mediaGridColumns, spacing: 4) {
                        ForEach(section.items) { item in
                            SpaceMediaTileView(
                                item: item,
                                isStarred: item.starred,
                                spaceStore: spaceStore,
                                onOpen: { openItemDirectly(item) },
                                onToggleStar: { toggleStar(for: item) },
                                onAskMoMo: { onAskMoMo(item) },
                                onJumpToMessage: item.messageID.map { mid in { onJumpToMessage(mid) } }
                            )
                            .onAppear {
                                triggerLoadMoreIfNeeded(for: item)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: 880)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Empty & Legacy Upgrade States

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: onlyStarred ? "bookmark" : (segment == .media ? "photo.on.rectangle.angled" : "doc.text"))
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(MoMoPalette.tertiaryInk)
            Text(emptyTitle)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(MoMoPalette.muted)
            if !onlyStarred && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(segment == .media
                     ? "你在对话里收发的照片与视频会自动整理成画廊。"
                     : "你在对话里收发的网页原型、文档和收藏摘录都会自动收纳在这里。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            if spaceStore.hasMore && !spaceStore.isLoadingMore {
                Button("加载更早素材") {
                    Task { await spaceStore.loadMore() }
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(MoMoPalette.ink)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(MoMoPalette.sheetPill, in: Capsule())
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
        }
        .padding(.top, 76)
    }

    private var emptyTitle: LocalizedStringKey {
        if onlyStarred {
            return "还没有收藏的素材"
        }
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "没有找到匹配的内容"
        }
        return segment == .media ? "还没有照片或视频" : "还没有文件或笔记"
    }

    private var legacyUpgradeState: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(MoMoPalette.tertiaryInk)
            Text("升级 Mac 端后即可使用新版资源库")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(MoMoPalette.ink)
            Text("当前连接的 Mac 端版本较旧，更新到最新版后即可自动同步全部文件与影音画廊。")
                .font(.system(size: 13))
                .foregroundStyle(MoMoPalette.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重新检查") {
                Task { await spaceStore.refresh(force: true) }
            }
            .buttonStyle(ClientPrimaryButton(fillsWidth: false))
            .padding(.top, 4)
        }
        .padding(.top, 72)
        .accessibilityIdentifier("space.legacyUpgrade")
    }

    // MARK: - Actions & Derived Projections

    private func rebuildDerivedLists() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var files: [SpaceItem] = []
        var media: [SpaceItem] = []
        files.reserveCapacity(spaceStore.items.count)

        for var item in spaceStore.items {
            let starred = spaceStore.isStarred(item.id)
            item.starred = starred
            if onlyStarred && !starred { continue }
            if !q.isEmpty {
                let titleHit = item.title.lowercased().contains(q)
                let excerptHit = item.excerpt.lowercased().contains(q)
                if !titleHit && !excerptHit { continue }
            }
            if item.itemType == .image || item.itemType == .video {
                media.append(item)
            } else {
                files.append(item)
            }
        }

        derivedFiles = files
        derivedMediaCount = media.count
        derivedMediaSections = Self.groupMediaByDate(media)
    }

    private static func groupMediaByDate(_ media: [SpaceItem]) -> [SpaceMediaSection] {
        var order: [String] = []
        var buckets: [String: [SpaceItem]] = [:]
        for item in media {
            let label = SpaceDateFormatting.sectionLabel(for: item.createdAt)
            if buckets[label] == nil {
                order.append(label)
            }
            buckets[label, default: []].append(item)
        }
        return order.compactMap { label in
            guard let items = buckets[label], !items.isEmpty else { return nil }
            return SpaceMediaSection(id: label, title: label, items: items)
        }
    }

    private func triggerLoadMoreIfNeeded(for item: SpaceItem) {
        guard spaceStore.hasMore, !spaceStore.isLoadingMore else { return }
        let shouldPrefetch: Bool
        if segment == .files {
            shouldPrefetch = derivedFiles.suffix(4).contains(where: { $0.id == item.id })
        } else {
            shouldPrefetch = derivedMediaSections.last?.items.suffix(6).contains(where: { $0.id == item.id }) == true
        }
        guard shouldPrefetch || item.id == spaceStore.items.last?.id else { return }
        Task { await spaceStore.loadMore() }
    }

    private func toggleStar(for item: SpaceItem) {
        guard !item.isOptimisticPending else { return }
        Task {
            await spaceStore.toggleStar(
                itemID: item.id,
                messageID: item.messageID,
                title: item.title,
                content: item.content ?? item.excerpt,
                source: item.source
            )
        }
    }

    private func openItemDirectly(_ item: SpaceItem) {
        if let attachment = item.attachment {
            previewSourceItem = item
            // Seed instant frame-1 preview from cached L2 thumbnail JPEG when server stripped inline Base64.
            if attachment.preview == nil,
               let sha = item.thumbSHA256,
               let cachedThumb = SpaceThumbnailCache.shared.cachedJPEGData(for: sha) {
                previewAttachment = AgentAttachment(
                    id: attachment.id,
                    name: attachment.name,
                    kind: attachment.kind,
                    mediaType: attachment.mediaType,
                    byteCount: attachment.byteCount,
                    data: attachment.data,
                    text: attachment.text,
                    preview: cachedThumb,
                    recording: attachment.recording,
                    assetSHA256: attachment.assetSHA256,
                    durationSeconds: attachment.durationSeconds,
                    presentation: attachment.presentation
                )
            } else {
                previewAttachment = attachment
            }
        } else {
            previewNoteItem = item
        }
    }
}

// MARK: - Editorial Single-Column File Row

private struct SpaceFileRowView: View {
    let item: SpaceItem
    let isStarred: Bool
    let showsTopDivider: Bool
    let onOpen: () -> Void
    let onToggleStar: () -> Void
    let onAskMoMo: () -> Void
    let onJumpToMessage: (() -> Void)?
    let onDeleteManualNote: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    private var sourceLabel: String {
        item.source == .momo ? "MoMo" : String(localized: "我发出的")
    }

    private var kindLabel: String {
        if !item.badge.isEmpty { return item.badge }
        switch item.itemType {
        case .html: return String(localized: "交互页")
        case .note: return String(localized: "笔记")
        default: return String(localized: "文档")
        }
    }

    private var timeLabel: String {
        SpaceDateFormatting.relativeTime(item.createdAt)
    }

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onOpen) {
                HStack(spacing: 14) {
                    typeBadge

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(item.title)
                                .font(.system(size: 15.5, weight: .medium))
                                .tracking(-0.15)
                                .foregroundStyle(MoMoPalette.ink)
                                .lineLimit(1)
                            if isStarred {
                                Image(systemName: "bookmark.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Color(.sRGB, red: 196/255, green: 122/255, blue: 30/255))
                            }
                        }

                        HStack(spacing: 5) {
                            Text(kindLabel)
                            Text("·").opacity(0.45)
                            Text(sourceLabel)
                            if !timeLabel.isEmpty {
                                Text("·").opacity(0.45)
                                Text(timeLabel)
                            }
                        }
                        .font(.system(size: 13))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                rowMenuItems
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            #endif
            .accessibilityLabel("更多操作")
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .padding(.vertical, 12)
        .overlay(alignment: .top) {
            if showsTopDivider {
                Rectangle()
                    .fill(MoMoPalette.line)
                    .frame(height: 0.5)
                    .padding(.leading, 74)
                    .padding(.trailing, 18)
            }
        }
        .contextMenu {
            rowMenuItems
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("space.card.\(item.id)")
    }

    @ViewBuilder
    private var rowMenuItems: some View {
        Button(action: onToggleStar) {
            Label(isStarred ? "取消收藏" : "收藏", systemImage: isStarred ? "bookmark.slash" : "bookmark")
        }
        Button(action: onAskMoMo) {
            Label("带去问 MoMo", systemImage: "bubble.left")
        }
        if let onJumpToMessage {
            Button(action: onJumpToMessage) {
                Label("回到原对话", systemImage: "arrowshape.turn.up.left")
            }
        }
        if let onDeleteManualNote {
            Divider()
            Button(role: .destructive, action: onDeleteManualNote) {
                Label("删除笔记", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private var typeBadge: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        switch item.itemType {
        case .html:
            Image(systemName: "macwindow")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color(.sRGB, red: 244/255, green: 245/255, blue: 248/255))
                .frame(width: 42, height: 42)
                .background(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color(.sRGB, red: 50/255, green: 55/255, blue: 71/255), Color(.sRGB, red: 34/255, green: 38/255, blue: 49/255)]
                            : [Color(.sRGB, red: 45/255, green: 50/255, blue: 64/255), Color(.sRGB, red: 28/255, green: 31/255, blue: 39/255)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: shape
                )
                .overlay { shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5) }
        case .note:
            Image(systemName: "note.text")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(
                    colorScheme == .dark
                        ? Color(.sRGB, red: 226/255, green: 184/255, blue: 120/255)
                        : Color(.sRGB, red: 110/255, green: 83/255, blue: 42/255)
                )
                .frame(width: 42, height: 42)
                .background(
                    colorScheme == .dark
                        ? Color(.sRGB, red: 44/255, green: 38/255, blue: 29/255)
                        : Color(.sRGB, red: 244/255, green: 239/255, blue: 230/255),
                    in: shape
                )
                .overlay {
                    shape.strokeBorder(
                        Color(.sRGB, red: 196/255, green: 122/255, blue: 30/255, opacity: 0.18),
                        lineWidth: 0.5
                    )
                }
        default:
            Image(systemName: "doc.text")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(MoMoPalette.ink)
                .frame(width: 42, height: 42)
                .background(MoMoPalette.surface, in: shape)
                .overlay { shape.strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        }
    }
}

// MARK: - 3-Column Square Media Tile (Layout-Decoupled Center Crop, Zero Overflow)

private struct SpaceMediaTileView: View {
    let item: SpaceItem
    let isStarred: Bool
    let spaceStore: SpaceStore
    let onOpen: () -> Void
    let onToggleStar: () -> Void
    let onAskMoMo: () -> Void
    let onJumpToMessage: (() -> Void)?

    @State private var thumbnail: SpacePlatformImage?

    private var cacheLookupKey: String {
        item.thumbSHA256 ?? item.id
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: onOpen) {
            // Ironclad SwiftUI rule: lock 1:1 cell geometry on Color.clear so `.scaledToFill()`
            // inside `.overlay` never inflates wide 16:9 images past the grid column width.
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let img = thumbnail ?? SpaceThumbnailCache.shared.cachedImage(for: cacheLookupKey) {
                        spaceSwiftUIImage(img)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            MoMoPalette.surface
                            Image(systemName: item.itemType == .video ? "video" : "photo")
                                .font(.system(size: 18, weight: .light))
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                        }
                    }
                }
                .overlay {
                    mediaChromeOverlay
                }
                .clipShape(shape)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(action: onToggleStar) {
                Label(isStarred ? "取消收藏" : "收藏", systemImage: isStarred ? "bookmark.slash" : "bookmark")
            }
            Button(action: onAskMoMo) {
                Label("带去问 MoMo", systemImage: "bubble.left")
            }
            if let onJumpToMessage {
                Button(action: onJumpToMessage) {
                    Label("回到原对话", systemImage: "arrowshape.turn.up.left")
                }
            }
        }
        .task(id: cacheLookupKey) {
            if let hit = SpaceThumbnailCache.shared.cachedImage(for: cacheLookupKey) {
                thumbnail = hit
                return
            }
            thumbnail = nil
            if let sha = item.thumbSHA256 {
                let loaded = await SpaceThumbnailCache.shared.loadThumbnail(sha256: sha) {
                    try await spaceStore.fetchThumbnailData(sha256: sha)
                }
                if !Task.isCancelled, let loaded {
                    thumbnail = loaded
                }
            } else if let inlineData = item.attachment?.preview ?? item.attachment?.data {
                let loaded = await SpaceThumbnailCache.shared.loadInlinePreview(cacheKey: item.id, data: inlineData)
                if !Task.isCancelled, let loaded {
                    thumbnail = loaded
                }
            }
        }
        .accessibilityLabel(item.title)
        .accessibilityIdentifier("space.card.\(item.id)")
    }

    @ViewBuilder
    private var mediaChromeOverlay: some View {
        ZStack {
            if item.itemType == .video {
                LinearGradient(
                    colors: [.clear, .black.opacity(0.38)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)

                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .offset(x: 1)
                    .frame(width: 32, height: 32)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.36), lineWidth: 0.75) }
                    .allowsHitTesting(false)

                if let dur = item.attachment?.displayDuration {
                    Text(dur)
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.46), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }

            if isStarred {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(MoMoPalette.ink)
                    .frame(width: 22, height: 22)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay { Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Date Formatting Helpers

@MainActor
private enum SpaceDateFormatting {
    private static let timeHM: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let cnMonthDay: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    private static let enMonthDay: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d"
        return f
    }()

    static func relativeTime(_ epoch: Double) -> String {
        guard epoch > 0 else { return "" }
        let date = Date(timeIntervalSince1970: epoch)
        let cal = Calendar.autoupdatingCurrent
        if cal.isDateInToday(date) {
            return "\(String(localized: "今天")) \(timeHM.string(from: date))"
        }
        if cal.isDateInYesterday(date) {
            return "\(String(localized: "昨天")) \(timeHM.string(from: date))"
        }
        let isChinese = AppLanguage.current.locale.language.languageCode?.identifier == "zh"
        return (isChinese ? cnMonthDay : enMonthDay).string(from: date)
    }

    static func sectionLabel(for epoch: Double) -> String {
        guard epoch > 0 else { return String(localized: "更早") }
        let date = Date(timeIntervalSince1970: epoch)
        let cal = Calendar.autoupdatingCurrent
        if cal.isDateInToday(date) { return String(localized: "今天") }
        if cal.isDateInYesterday(date) { return String(localized: "昨天") }
        let isChinese = AppLanguage.current.locale.language.languageCode?.identifier == "zh"
        return (isChinese ? cnMonthDay : enMonthDay).string(from: date)
    }
}

// MARK: - Direct Full-Bleed Note / Snippet Viewer (With Top-Right ••• Menu)

struct SpaceNoteDirectViewer: View {
    let item: SpaceItem
    let spaceStore: SpaceStore
    let onAskMoMo: () -> Void
    let onJumpToMessage: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private var isStarred: Bool {
        spaceStore.isStarred(item.id)
    }

    private var bodyText: String {
        let raw = item.content ?? item.excerpt
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(item.badge.isEmpty ? String(localized: "笔记") : item.badge)
                        Spacer()
                        Text(item.source == .momo ? "MoMo" : String(localized: "我发出的"))
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                    .padding(.bottom, 10)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
                    }

                    Text(item.title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(MoMoPalette.ink)

                    MarkdownReadingView(markdown: bodyText, accessibilityID: "space.note.markdown", lazyBlocks: true)
                }
                .padding(18)
                .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(MoMoPalette.line, lineWidth: 0.5)
                }
                .padding(16)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .background(MoMoPalette.canvas)
            .navigationTitle(item.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .accessibilityLabel("关闭")
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            Task {
                                let stillStarred = await spaceStore.toggleStar(
                                    itemID: item.id,
                                    messageID: item.messageID,
                                    title: item.title,
                                    content: bodyText,
                                    source: item.source
                                )
                                if !stillStarred && item.isChatSnippet {
                                    dismiss()
                                }
                            }
                        } label: {
                            Label(isStarred ? "取消收藏" : "收藏", systemImage: isStarred ? "bookmark.fill" : "bookmark")
                        }

                        Button(action: onAskMoMo) {
                            Label("带去问 MoMo", systemImage: "bubble.left")
                        }

                        if let onJumpToMessage {
                            Button(action: onJumpToMessage) {
                                Label("回到原对话", systemImage: "arrowshape.turn.up.left")
                            }
                        }

                        Button {
                            copyStringToClipboard(bodyText)
                        } label: {
                            Label("复制正文", systemImage: "doc.on.doc")
                        }

                        if item.isManualNote && !item.isOptimisticPending {
                            Divider()
                            Button(role: .destructive) {
                                Task {
                                    let deleted = await spaceStore.deleteManualNote(itemID: item.id)
                                    if deleted { dismiss() }
                                }
                            } label: {
                                Label("删除笔记", systemImage: "trash")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .accessibilityLabel("更多操作")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }
}

// MARK: - Quick Add Note Sheet

private struct SpaceQuickAddSheet: View {
    let spaceStore: SpaceStore
    let onCreated: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var content = ""
    @State private var kind: SpaceItemType = .note
    @State private var isSaving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                HStack(spacing: 8) {
                    ForEach([SpaceItemType.note, SpaceItemType.doc], id: \.self) { option in
                        let selected = kind == option
                        Button {
                            kind = option
                        } label: {
                            Text(option == .doc ? "文档" : "笔记")
                                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? MoMoPalette.canvas : MoMoPalette.muted)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(selected ? MoMoPalette.ink : MoMoPalette.surface, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }

                TextField("标题", text: $title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(MoMoPalette.ink)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(MoMoPalette.line, lineWidth: 0.5)
                    }
                    .accessibilityIdentifier("space.add.title")

                TextEditor(text: $content)
                    .font(.system(size: 14))
                    .foregroundStyle(MoMoPalette.ink)
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .frame(minHeight: 140)
                    .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(MoMoPalette.line, lineWidth: 0.5)
                    }
                    .accessibilityIdentifier("space.add.content")

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(MoMoPalette.failure)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Spacer(minLength: 0)
            }
            .padding(16)
            .background(MoMoPalette.canvas)
            .navigationTitle("新建到资源库")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task { await submit() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("space.add.save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
    }

    private func submit() async {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }
        isSaving = true
        errorMessage = nil
        let created = await spaceStore.createNote(kind: kind, title: trimmedTitle, content: content)
        isSaving = false
        if created != nil {
            onCreated()
            dismiss()
        } else {
            errorMessage = spaceStore.lastError ?? String(localized: "保存失败，请检查连接后重试。")
        }
    }
}

private func copyStringToClipboard(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}
