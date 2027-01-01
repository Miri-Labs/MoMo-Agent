import SwiftUI
import MoMoAgentClient
import MoMoContracts
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Space Primary Gallery View

enum SpaceScopeFilter: String, CaseIterable {
    case all
    case starred

    var title: String {
        switch self {
        case .all: String(localized: "全部")
        case .starred: String(localized: "收藏")
        }
    }
}

enum SpaceTypeFilter: String, CaseIterable, Identifiable {
    case all
    case html
    case image
    case video
    case doc
    case note

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: String(localized: "全部类型")
        case .html: String(localized: "交互页")
        case .image: String(localized: "图片")
        case .video: String(localized: "视频")
        case .doc: String(localized: "文档")
        case .note: String(localized: "摘录")
        }
    }

    func matches(_ type: SpaceItemType) -> Bool {
        switch self {
        case .all: true
        case .html: type == .html
        case .image: type == .image
        case .video: type == .video
        case .doc: type == .doc
        case .note: type == .note
        }
    }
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
    @State private var searchQuery = ""
    @State private var scope: SpaceScopeFilter = .all
    @State private var typeFilter: SpaceTypeFilter = .all
    @State private var showingAddSheet = false
    @State private var previewAttachment: AgentAttachment?
    @State private var previewSourceItem: SpaceItem?
    @State private var previewNoteItem: SpaceItem?

    private var filteredItems: [SpaceItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return spaceStore.items.filter { item in
            if scope == .starred && !spaceStore.isStarred(item.id) { return false }
            if !typeFilter.matches(item.itemType) { return false }
            if !q.isEmpty {
                let hayTitle = item.title.lowercased()
                let hayExcerpt = item.excerpt.lowercased()
                if !hayTitle.contains(q) && !hayExcerpt.contains(q) { return false }
            }
            return true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView {
                VStack(spacing: 12) {
                    searchBar
                    scopeSegment
                    typeFilterStrip

                    if spaceStore.isLoading && spaceStore.items.isEmpty {
                        ProgressView()
                            .padding(.top, 56)
                    } else if filteredItems.isEmpty {
                        emptyState
                    } else {
                        masonryGrid
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .refreshable {
                await spaceStore.refresh(force: true)
            }
        }
        .background(MoMoPalette.canvas)
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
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
                scope = .all
                typeFilter = .all
            }
            #if os(iOS)
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
            .presentationBackground(MoMoPalette.sheetBackdrop)
            #endif
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center) {
            Text("Space")
                .font(.system(size: 26, weight: .bold))
                .tracking(-0.5)
                .foregroundStyle(MoMoPalette.ink)
            Spacer()
            Button {
                showingAddSheet = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(MoMoPalette.ink)
                    .frame(width: 36, height: 36)
                    .background(MoMoPalette.sheetPill, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("新建笔记到 Space")
            .accessibilityIdentifier("space.add")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(MoMoPalette.muted)
            TextField("搜索所有对话素材与收藏", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(MoMoPalette.ink)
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
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(MoMoPalette.line, lineWidth: 0.5)
        }
    }

    private var scopeSegment: some View {
        HStack(spacing: 3) {
            ForEach(SpaceScopeFilter.allCases, id: \.self) { option in
                let selected = scope == option
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        scope = option
                    }
                } label: {
                    Text(option.title)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? MoMoPalette.ink : MoMoPalette.muted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            selected ? MoMoPalette.sheetSegmentActive : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        )
                        .shadow(color: selected && colorScheme != .dark ? .black.opacity(0.06) : .clear, radius: 2, y: 1)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("space.scope.\(option.rawValue)")
            }
        }
        .padding(3)
        .background(MoMoPalette.sheetPill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var typeFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(SpaceTypeFilter.allCases) { option in
                    let selected = typeFilter == option
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                            typeFilter = option
                        }
                    } label: {
                        Text(option.title)
                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? MoMoPalette.canvas : MoMoPalette.muted)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                selected ? MoMoPalette.ink : MoMoPalette.paper,
                                in: Capsule()
                            )
                            .overlay {
                                Capsule().strokeBorder(selected ? MoMoPalette.ink : MoMoPalette.line, lineWidth: 0.5)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("space.type.\(option.rawValue)")
                }
            }
            .padding(.vertical, 1)
        }
    }

    @ViewBuilder
    private var masonryGrid: some View {
        #if os(macOS)
        let columns = 3
        #else
        let columns = 2
        #endif
        let buckets = Self.distributeIntoColumns(filteredItems, count: columns)
        HStack(alignment: .top, spacing: 10) {
            ForEach(0..<columns, id: \.self) { colIdx in
                LazyVStack(spacing: 10) {
                    ForEach(buckets[colIdx]) { item in
                        SpaceGalleryCard(
                            item: item,
                            starred: spaceStore.isStarred(item.id),
                            onOpen: { openItemDirectly(item) },
                            onToggleStar: {
                                Task {
                                    await spaceStore.toggleStar(
                                        itemID: item.id,
                                        messageID: item.messageID,
                                        title: item.title,
                                        content: item.content ?? item.excerpt,
                                        source: item.source
                                    )
                                }
                            },
                            onAskMoMo: { onAskMoMo(item) },
                            onJumpToMessage: item.messageID.map { mid in { onJumpToMessage(mid) } },
                            onDeleteManualNote: item.isManualNote ? {
                                Task { await spaceStore.deleteManualNote(itemID: item.id) }
                            } : nil
                        )
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: scope == .starred ? "bookmark" : "square.grid.2x2")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(MoMoPalette.tertiaryInk)
            Text(scope == .starred ? "还没有收藏的素材" : "当前筛选下还没有素材")
                .font(.system(size: 13.5))
                .foregroundStyle(MoMoPalette.muted)
            if scope == .all && typeFilter == .all && searchQuery.isEmpty {
                Text("你在对话里收发的网页、文档、图片和视频都会自动收纳到这里。")
                    .font(.system(size: 12))
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        }
        .padding(.top, 64)
    }

    private func openItemDirectly(_ item: SpaceItem) {
        if let attachment = item.attachment {
            previewSourceItem = item
            previewAttachment = attachment
        } else {
            previewNoteItem = item
        }
    }

    private static func distributeIntoColumns(_ items: [SpaceItem], count: Int) -> [[SpaceItem]] {
        var cols = Array(repeating: [SpaceItem](), count: max(1, count))
        for (idx, item) in items.enumerated() {
            cols[idx % cols.count].append(item)
        }
        return cols
    }
}

// MARK: - Light Visual Gallery Card (Zero Format Badges, Clean Monochrome Aesthetic)

private struct SpaceGalleryCard: View {
    let item: SpaceItem
    let starred: Bool
    let onOpen: () -> Void
    let onToggleStar: () -> Void
    let onAskMoMo: () -> Void
    let onJumpToMessage: (() -> Void)?
    let onDeleteManualNote: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    private var sourceLabel: String {
        item.source == .momo ? "MoMo" : String(localized: "我发出的")
    }

    private var timeLabel: String {
        Self.relativeDateString(item.createdAt)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 0) {
                switch item.itemType {
                case .image:
                    imageCover
                    cardFooter(kindCue: nil)
                case .video:
                    videoCover
                    cardFooter(kindCue: nil)
                case .html:
                    htmlCover
                    cardFooter(kindCue: item.badge.isEmpty ? String(localized: "交互页") : item.badge)
                case .doc, .note:
                    editorialTextBody
                }
            }
            .background(MoMoPalette.paper)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(MoMoPalette.line, lineWidth: 0.5)
            }
            .shadow(
                color: colorScheme == .dark ? .clear : .black.opacity(0.032),
                radius: 8,
                y: 2
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(action: onToggleStar) {
                Label(starred ? "取消收藏" : "收藏", systemImage: starred ? "bookmark.slash" : "bookmark")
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
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.title)
        .accessibilityIdentifier("space.card.\(item.id)")
    }

    private var imageCover: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let previewData = item.attachment?.preview ?? item.attachment?.data,
                   let img = spacePlatformImage(from: previewData) {
                    img.resizable().scaledToFill()
                } else {
                    ZStack {
                        MoMoPalette.surface
                        Image(systemName: "photo")
                            .font(.system(size: 22, weight: .light))
                            .foregroundStyle(MoMoPalette.tertiaryInk)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 142)
            .clipped()

            if starred {
                quietStarBadge.padding(8)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
        }
    }

    private var videoCover: some View {
        ZStack {
            Group {
                if let previewData = item.attachment?.preview,
                   let img = spacePlatformImage(from: previewData) {
                    img.resizable().scaledToFill()
                } else {
                    Color(red: 24/255, green: 25/255, blue: 28/255)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 148)
            .clipped()

            LinearGradient(
                colors: [.clear, .black.opacity(0.44)],
                startPoint: .center,
                endPoint: .bottom
            )

            // Soft frosted circular play glyph (zero technical format badges)
            Image(systemName: "play.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .offset(x: 1)
                .frame(width: 34, height: 34)
                .background(.ultraThinMaterial, in: Circle())
                .overlay {
                    Circle().strokeBorder(.white.opacity(0.36), lineWidth: 0.75)
                }

            if let dur = item.attachment?.displayDuration {
                Text(dur)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.94))
                    .shadow(color: .black.opacity(0.65), radius: 3, y: 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.trailing, 9)
                    .padding(.bottom, 7)
            }

            if starred {
                quietStarBadge
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(8)
            }
        }
        .frame(height: 148)
        .clipped()
        .overlay(alignment: .bottom) {
            Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
        }
    }

    private var htmlCover: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 6) {
                if !item.previewLines.isEmpty {
                    ForEach(Array(item.previewLines.prefix(3).enumerated()), id: \.offset) { idx, line in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(idx == 0 ? MoMoPalette.ink : Color.clear)
                                .overlay {
                                    if idx > 0 { Circle().stroke(MoMoPalette.ink, lineWidth: 1.2) }
                                }
                                .frame(width: 5.5, height: 5.5)
                            Text(line)
                                .font(.system(size: 11, weight: idx == 0 ? .semibold : .medium))
                                .foregroundStyle(idx == 0 ? MoMoPalette.ink : MoMoPalette.muted)
                                .lineLimit(1)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 5) {
                            Circle().fill(MoMoPalette.ink.opacity(0.68)).frame(width: 7, height: 7)
                            Capsule().fill(MoMoPalette.ink.opacity(0.16)).frame(height: 5)
                        }
                        HStack(spacing: 5) {
                            Circle().fill(MoMoPalette.ink.opacity(0.40)).frame(width: 7, height: 7)
                            Capsule().fill(MoMoPalette.ink.opacity(0.13)).frame(maxWidth: 92).frame(height: 5)
                        }
                        HStack(spacing: 5) {
                            Circle().fill(MoMoPalette.ink.opacity(0.22)).frame(width: 7, height: 7)
                            Capsule().fill(MoMoPalette.ink.opacity(0.11)).frame(maxWidth: 112).frame(height: 5)
                        }
                    }
                    .padding(10)
                    .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(MoMoPalette.line, lineWidth: 0.5)
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 114, alignment: .leading)
            .background(MoMoPalette.surface)

            if starred {
                quietStarBadge.padding(8)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
        }
    }

    private var editorialTextBody: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.badge.isEmpty ? String(localized: "文档") : item.badge)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.tertiaryInk)
                        .padding(.trailing, starred ? 24 : 0)
                    Text(item.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !item.excerpt.isEmpty {
                        Text(item.excerpt)
                            .font(.system(size: 12))
                            .foregroundStyle(MoMoPalette.muted)
                            .lineLimit(4)
                            .multilineTextAlignment(.leading)
                            .lineSpacing(2)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 13)
                .padding(.bottom, 10)

                HStack {
                    Text(sourceLabel)
                    Spacer(minLength: 4)
                    Text(timeLabel)
                }
                .font(.system(size: 10.5))
                .foregroundStyle(MoMoPalette.tertiaryInk)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .overlay(alignment: .top) {
                    Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
                }
            }

            if starred {
                quietStarBadge.padding(8)
            }
        }
    }

    private func cardFooter(kindCue: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MoMoPalette.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            HStack(spacing: 4) {
                if let kindCue {
                    HStack(spacing: 3) {
                        Image(systemName: "macwindow")
                            .font(.system(size: 9.5, weight: .medium))
                        Text(kindCue)
                    }
                } else {
                    Text(sourceLabel)
                }
                Spacer(minLength: 4)
                Text(timeLabel)
            }
            .font(.system(size: 10.5))
            .foregroundStyle(MoMoPalette.tertiaryInk)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
    }

    private var quietStarBadge: some View {
        Image(systemName: "bookmark.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(MoMoPalette.ink)
            .frame(width: 22, height: 22)
            .background(.ultraThinMaterial, in: Circle())
            .overlay { Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
    }

    @MainActor
    private static let timeHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    @MainActor
    private static let cnMonthDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    @MainActor
    private static let localizedMonthDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = AppLanguage.current.locale
        f.setLocalizedDateFormatFromTemplate("MMMd")
        return f
    }()

    private static func relativeDateString(_ epoch: Double) -> String {
        guard epoch > 0 else { return "" }
        let date = Date(timeIntervalSince1970: epoch)
        let cal = Calendar.autoupdatingCurrent
        if cal.isDateInToday(date) {
            return "\(String(localized: "今天")) \(timeHMFormatter.string(from: date))"
        }
        if cal.isDateInYesterday(date) {
            return "\(String(localized: "昨天")) \(timeHMFormatter.string(from: date))"
        }
        let isChinese = AppLanguage.current.locale.language.languageCode?.identifier == "zh"
        return (isChinese ? cnMonthDayFormatter : localizedMonthDayFormatter).string(from: date)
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

                    MarkdownReadingView(markdown: bodyText, accessibilityID: "space.note.markdown")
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
                            Label("拷贝内容", systemImage: "doc.on.doc")
                        }

                        if item.isManualNote {
                            Divider()
                            Button(role: .destructive) {
                                Task {
                                    if await spaceStore.deleteManualNote(itemID: item.id) {
                                        dismiss()
                                    }
                                }
                            } label: {
                                Label("删除笔记", systemImage: "trash")
                            }
                        }
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 30, height: 30)
                            if isStarred {
                                Circle()
                                    .fill(MoMoPalette.ink)
                                    .frame(width: 5.5, height: 5.5)
                                    .offset(x: -2, y: 4)
                            }
                        }
                    }
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("space.viewer.more")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 620, minHeight: 420, idealHeight: 540)
        #endif
    }
}

// MARK: - Quick Add Note Sheet

private struct SpaceQuickAddSheet: View {
    let spaceStore: SpaceStore
    let onCreated: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var kind: SpaceItemType = .note
    @State private var title = ""
    @State private var content = ""
    @State private var saving = false
    @State private var saveError: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Picker("类型", selection: $kind) {
                    Text("想法 / 摘录").tag(SpaceItemType.note)
                    Text("文档 / 清单").tag(SpaceItemType.doc)
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 6) {
                    Text("标题")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted)
                    TextField("例如：实地看场要点", text: $title)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .padding(11)
                        .background(MoMoPalette.sheetCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(MoMoPalette.line, lineWidth: 0.5)
                        }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("内容")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted)
                    TextEditor(text: $content)
                        .font(.system(size: 14))
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 110)
                        .padding(9)
                        .background(MoMoPalette.sheetCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(MoMoPalette.line, lineWidth: 0.5)
                        }
                }

                if let saveError {
                    Text(saveError)
                        .font(.footnote)
                        .foregroundStyle(MoMoPalette.failure)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("space.quickAdd.error")
                }

                Button {
                    Task { await save() }
                } label: {
                    Group {
                        if saving {
                            ProgressView().tint(MoMoPalette.canvas)
                        } else {
                            Text("保存到 Space")
                                .font(.system(size: 14.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(MoMoPalette.canvas)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(MoMoPalette.ink, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer(minLength: 0)
            }
            .padding(18)
            .navigationTitle("新建笔记到 Space")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 390)
        #endif
    }

    private func save() async {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }
        saving = true
        saveError = nil
        defer { saving = false }
        if await spaceStore.createNote(kind: kind, title: trimmedTitle, content: content) != nil {
            onCreated()
            dismiss()
        } else {
            saveError = spaceStore.lastError ?? String(localized: "保存失败，请检查连接后重试。")
        }
    }
}

// MARK: - Helpers

private func spacePlatformImage(from data: Data) -> Image? {
    #if os(macOS)
    guard let nsImage = NSImage(data: data) else { return nil }
    return Image(nsImage: nsImage)
    #else
    guard let uiImage = UIImage(data: data) else { return nil }
    return Image(uiImage: uiImage)
    #endif
}

private func copyStringToClipboard(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}
