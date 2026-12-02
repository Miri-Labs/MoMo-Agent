import SwiftUI
import MoMoAgentClient
#if os(macOS)
import AppKit
#endif

// MARK: - Editorial Date Formatting Helpers

private enum TodayDateFormatter {
    private static let isoFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let cnFullFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans_CN")
        f.dateFormat = "M月d日 EEEE"
        return f
    }()

    private static let cnShortFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans_CN")
        f.dateFormat = "M月d日 EEE"
        return f
    }()

    private static let cnYearMonthDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans_CN")
        f.dateFormat = "yyyy年M月d日 · EEEE"
        return f
    }()

    static func todayString() -> String {
        isoFormatter.string(from: Date())
    }

    static func parse(_ day: String) -> Date? {
        isoFormatter.date(from: day)
    }

    static func isToday(_ day: String) -> Bool {
        guard let date = parse(day) else { return false }
        return Calendar.current.isDateInToday(date)
    }

    static func isYesterday(_ day: String) -> Bool {
        guard let date = parse(day) else { return false }
        return Calendar.current.isDateInYesterday(date)
    }

    static func pickerLabel(for day: String) -> String {
        guard let date = parse(day) else { return day.isEmpty ? "今日" : day }
        let short = cnShortFormatter.string(from: date)
        if Calendar.current.isDateInToday(date) {
            return "今天 · \(short)"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "昨天 · \(short)"
        }
        return short
    }

    static func mastheadKicker(for day: String) -> String {
        guard let date = parse(day) else { return day }
        return cnYearMonthDayFormatter.string(from: date)
    }

    static func mastheadTitle(for day: String) -> String {
        if day.isEmpty || isToday(day) {
            let hour = Calendar.current.component(.hour, from: Date())
            if hour < 12 { return "早安，今日脉络" }
            if hour < 18 { return "今日脉络" }
            return "今日回顾"
        }
        if isYesterday(day) {
            return "昨日简报"
        }
        if let date = parse(day) {
            return "\(cnFullFormatter.string(from: date))"
        }
        return day
    }
}

// MARK: - Unified "今日" Editorial Magazine View (Mac & iPhone)

struct TodayMagazineView: View {
    let store: InterestReadingStore
    let fallbackBriefing: DreamBriefingDocument?
    var canDispatchAction: Bool = true
    var onSelectActionCard: ((DreamBriefingCard) -> Void)? = nil
    var onDispatchTodo: ((TodayTodoItem) -> Void)? = nil
    var onOpenMemoryURL: ((URL) -> Void)? = nil
    var onRefreshRequested: (() async -> Void)? = nil

    @State private var dismissedCardIDs: Set<String> = DreamDismissedCardsStore.load()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var systemOpenURL

    private var activeDay: String {
        if !store.day.isEmpty { return store.day }
        return TodayDateFormatter.todayString()
    }

    private var isTodayEdition: Bool {
        store.isViewingLatestDay && (TodayDateFormatter.isToday(activeDay) || store.availableDays.first == activeDay)
    }

    private var activeRawMarkdown: String? {
        if let md = store.currentEdition?.briefingMarkdown,
           !md.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return md
        }
        if store.isViewingLatestDay, let fallback = fallbackBriefing,
           !fallback.rawMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return fallback.rawMarkdown
        }
        return nil
    }

    private var parsedDocument: DreamBriefingDocument? {
        if let raw = activeRawMarkdown {
            return DreamBriefingDocument.parse(markdown: raw)
        }
        return store.isViewingLatestDay ? fallbackBriefing : nil
    }

    private var narrativeMarkdown: String? {
        guard let raw = activeRawMarkdown else { return nil }
        return DreamBriefingDocument.narrativeMarkdownWithoutCards(from: raw)
    }

    private var visibleActionCards: [DreamBriefingCard] {
        guard canDispatchAction, let doc = parsedDocument, !doc.cards.isEmpty else { return [] }
        if !store.isViewingLatestDay { return [] }
        let allDismissed = dismissedCardIDs.union(DreamDismissedCardsStore.load())
        return doc.cards.filter { !$0.isDismissed(in: allDismissed, headline: doc.headline) }
    }

    private var hasAnyContent: Bool {
        narrativeMarkdown != nil || !store.todos.isEmpty || store.isTodosGenerating || !store.items.isEmpty || store.isGenerating
    }

    private var summaryByDay: [String: TodayEditionSummary] {
        Dictionary(uniqueKeysWithValues: store.editionSummaries.map { ($0.day, $0) })
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            macEditionTopBar
            Rectangle()
                .fill(MoMoPalette.borderSubtle)
                .frame(height: 0.5)
                .accessibilityHidden(true)

            ScrollView {
                magazineColumn
                    .frame(maxWidth: 740, alignment: .leading)
                    .padding(.horizontal, 44)
                    .padding(.top, 28)
                    .padding(.bottom, 52)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .momoScrollEdgeFade(top: 12, surface: MoMoPalette.pane)
        }
        .background(MoMoPalette.pane)
        .environment(\.openURL, OpenURLAction { url in
            handleURL(url)
        })
        .task {
            await store.refresh(minimumInterval: 20)
        }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if store.availableDays.count > 1 || !store.isViewingLatestDay {
                    editionSwitcherRow
                }
                magazineColumn
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 36)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .refreshable {
            await store.refresh(minimumInterval: 0)
            await onRefreshRequested?()
        }
        .background(MoMoPalette.paper.ignoresSafeArea())
        .navigationTitle("今日")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                refreshMenu
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            handleURL(url)
        })
        .task {
            await store.refresh(minimumInterval: 20)
        }
        #endif
    }

    // MARK: - Top Edition Switcher & Controls

    #if os(macOS)
    private var macEditionTopBar: some View {
        ZStack {
            DesktopWindowDragRegion()
            HStack(spacing: 10) {
                editionSwitcherRow
                Spacer(minLength: 12)
                if store.isLoadingEdition || store.isRegeneratingBriefing {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(store.isRegeneratingBriefing ? "正在重新生成简报…" : "读取中…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MoMoPalette.muted)
                    }
                }
                refreshMenu
            }
            .padding(.horizontal, 20)
        }
        .frame(height: 44)
    }
    #endif

    private var editionSwitcherRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                Button {
                    Task { await store.stepDay(older: true) }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(store.canStepOlder ? MoMoPalette.ink : MoMoPalette.muted.opacity(0.35))
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!store.canStepOlder || store.isLoadingEdition)
                .help("查看前一期")
                .accessibilityLabel("前一期")

                Menu {
                    if store.availableDays.isEmpty {
                        Text(TodayDateFormatter.pickerLabel(for: activeDay))
                    } else {
                        ForEach(store.availableDays, id: \.self) { day in
                            let info = summaryByDay[day]
                            let badge: String = {
                                guard let info else { return "" }
                                if info.readingCount > 0 {
                                    return " · \(info.readingCount) 篇阅读"
                                }
                                return ""
                            }()
                            Button {
                                Task { await store.selectDay(day) }
                            } label: {
                                if day == activeDay {
                                    Label("\(TodayDateFormatter.pickerLabel(for: day))\(badge)", systemImage: "checkmark")
                                } else {
                                    Text("\(TodayDateFormatter.pickerLabel(for: day))\(badge)")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sun.horizon")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.muted)
                        Text(TodayDateFormatter.pickerLabel(for: activeDay))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.ink)
                            .lineLimit(1)
                        if store.availableDays.count > 1 {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(MoMoPalette.muted.opacity(0.7))
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("today.editionPicker")

                Button {
                    Task { await store.stepDay(older: false) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(store.canStepNewer ? MoMoPalette.ink : MoMoPalette.muted.opacity(0.35))
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!store.canStepNewer || store.isLoadingEdition)
                .help("查看后一期")
                .accessibilityLabel("后一期")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(MoMoPalette.hoverFill, in: Capsule())

            if !store.isViewingLatestDay, let latest = store.availableDays.first {
                Button {
                    Task { await store.selectDay(latest) }
                } label: {
                    Text("回到最新")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MoMoPalette.muted)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(MoMoPalette.hoverFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var refreshMenu: some View {
        Menu {
            Button {
                Task { await store.refreshTodos() }
            } label: {
                Label("重新梳理工作与生活待办", systemImage: "checklist")
            }
            .disabled(!store.isConfigured || store.isTodosGenerating)

            Button {
                Task { await store.triggerServerRefresh() }
            } label: {
                Label("重新挑选「与你关心有关」", systemImage: "sparkles")
            }
            .disabled(!store.isConfigured || store.isGenerating)

            Button {
                Task {
                    await store.regenerateTodayBriefing()
                    await onRefreshRequested?()
                }
            } label: {
                Label("重新生成今日简报", systemImage: "sun.horizon")
            }
            .disabled(!store.isConfigured || store.isRegeneratingBriefing)

            Divider()

            Button {
                Task {
                    await store.refresh(minimumInterval: 0)
                    await onRefreshRequested?()
                }
            } label: {
                Label("同步最新期数", systemImage: "arrow.clockwise")
            }
        } label: {
            Group {
                if store.isRefreshing || store.isRegeneratingBriefing {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MoMoPalette.muted)
                }
            }
            .frame(width: 28, height: 28)
            .background(MoMoPalette.hoverFill, in: Circle())
            .contentShape(Circle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #endif
        .fixedSize()
        .accessibilityLabel("刷新今日刊")
        .accessibilityIdentifier("today.refreshMenu")
    }

    // MARK: - Editorial Magazine Body

    private var magazineColumn: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Editorial Masthead
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(TodayDateFormatter.mastheadKicker(for: activeDay))
                        .font(.system(size: 12, weight: .medium))
                        .tracking(0.3)
                        .foregroundStyle(MoMoPalette.muted)

                    if isTodayEdition {
                        Text("今日刊")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(MoMoPalette.ink.opacity(0.78))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(MoMoPalette.activeFill, in: Capsule())
                    } else if !activeDay.isEmpty {
                        Text("历史归档")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.muted)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(MoMoPalette.hoverFill, in: Capsule())
                    }
                }

                Text(TodayDateFormatter.mastheadTitle(for: activeDay))
                    #if os(macOS)
                    .font(.system(size: 28, weight: .bold, design: .serif))
                    #else
                    .font(.system(size: 24, weight: .bold, design: .serif))
                    #endif
                    .tracking(-0.3)
                    .foregroundStyle(MoMoPalette.ink)
            }

            if let error = store.error, !error.isEmpty {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(MoMoPalette.failure)
            }

            if !hasAnyContent && !store.isLoadingEdition {
                emptyEditionCard
            } else {
                // 1. Morning Briefing Editorial Narrative
                if let bodyMarkdown = narrativeMarkdown {
                    MarkdownReadingView(
                        markdown: bodyMarkdown,
                        accessibilityID: "today.briefingMarkdown",
                        handwriting: true
                    )
                    .equatable()
                    .memoryNotebookPage(borderless: true)
                }

                // 2. Work & Life Todo Section
                let showTodosSection = isTodayEdition || !store.todos.isEmpty || store.isTodosGenerating
                if showTodosSection {
                    TodayTodoBoardSection(
                        store: store,
                        isEditable: isTodayEdition,
                        canDispatch: canDispatchAction && onDispatchTodo != nil,
                        showsTopDivider: narrativeMarkdown != nil,
                        onDispatch: { item in
                            onDispatchTodo?(item)
                        }
                    )
                    .padding(.top, 2)
                }

                // 3. Interactive Action Cards (only on latest edition when present)
                if !visibleActionCards.isEmpty, let doc = parsedDocument, let onSelectActionCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("可以直接交给 MoMo")
                            .font(.system(size: 12, weight: .semibold))
                            .tracking(0.2)
                            .foregroundStyle(MoMoPalette.muted)

                        #if os(macOS)
                        LazyVGrid(
                            columns: [GridItem(visibleActionCards.count == 1 ? .flexible() : .adaptive(minimum: 290), spacing: 12)],
                            spacing: 12
                        ) {
                            ForEach(visibleActionCards.prefix(2)) { card in
                                TodayActionCard(card: card, headline: doc.headline, dismissedIDs: $dismissedCardIDs) {
                                    onSelectActionCard(card)
                                }
                            }
                        }
                        #else
                        VStack(spacing: 10) {
                            ForEach(visibleActionCards.prefix(2)) { card in
                                TodayActionCard(card: card, headline: doc.headline, dismissedIDs: $dismissedCardIDs) {
                                    onSelectActionCard(card)
                                }
                            }
                        }
                        #endif
                    }
                    .padding(.top, 2)
                }

                // 4. "与你关心有关" Dayflow-grade Magazine Reading Spread
                // On historical issues that predate interest reading, omit cleanly when empty.
                let showReadingSection = !store.items.isEmpty || store.isGenerating || isTodayEdition
                if showReadingSection {
                    InterestReadingSectionView(
                        store: store,
                        showsRefreshWhenEmpty: isTodayEdition,
                        showsTopDivider: narrativeMarkdown != nil || showTodosSection || !visibleActionCards.isEmpty
                    )
                    .padding(.top, 4)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: activeDay)
    }

    private var emptyEditionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "sun.horizon")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(MoMoPalette.muted)
                Text("今天这期还没出炉")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(MoMoPalette.ink)
            }
            Text("每天早晨，MoMo 会把你的录音脉络、今日焦点，以及为你联网实读挑选的延伸阅读整理到这里。")
                .font(.system(size: 13))
                .lineSpacing(3.5)
                .foregroundStyle(MoMoPalette.muted)
                .fixedSize(horizontal: false, vertical: true)

            if store.isConfigured {
                Button {
                    Task {
                        await store.regenerateTodayBriefing()
                        await onRefreshRequested?()
                    }
                } label: {
                    HStack(spacing: 6) {
                        if store.isRegeneratingBriefing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12, weight: .medium))
                        }
                        Text(store.isRegeneratingBriefing ? "正在生成今日刊…" : "立即生成今日刊")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(MoMoPalette.canvas)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(MoMoPalette.ink, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(store.isRegeneratingBriefing)
                .padding(.top, 2)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(MoMoPalette.surface.opacity(colorScheme == .dark ? 0.5 : 0.7))
        )
    }

    private func handleURL(_ url: URL) -> OpenURLAction.Result {
        if DreamMemoryLinkResolver.isMemoryURL(url), let onOpenMemoryURL {
            onOpenMemoryURL(url)
            return .handled
        }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        systemOpenURL(url)
        #endif
        return .handled
    }
}

// MARK: - Compact Interactive Action Card for Today Page

private struct TodayActionCard: View {
    let card: DreamBriefingCard
    let headline: String
    @Binding var dismissedIDs: Set<String>
    let onSelect: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        Button {
            DreamDismissedCardsStore.markDismissed(card, headline: headline, into: &dismissedIDs)
            onSelect()
        } label: {
            HStack(spacing: 12) {
                DreamDotMatrixArtwork(kind: card.motif, isDark: isDark)
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(card.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.ink)
                        .lineLimit(1)
                    Text(card.subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isHovered ? MoMoPalette.ink : MoMoPalette.muted.opacity(0.6))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isDark ? MoMoPalette.surface.opacity(0.55) : MoMoPalette.surface.opacity(0.65))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isHovered ? MoMoPalette.borderStrong : MoMoPalette.borderSubtle, lineWidth: 0.6)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
    }
}

// MARK: - Work & Life Dual-Column Todo Section

private struct TodayTodoBoardSection: View {
    let store: InterestReadingStore
    let isEditable: Bool
    let canDispatch: Bool
    let showsTopDivider: Bool
    let onDispatch: (TodayTodoItem) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var completedCount: Int {
        store.todos.filter(\.completed).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showsTopDivider {
                Rectangle()
                    .fill(MoMoPalette.borderSubtle)
                    .frame(height: 0.6)
                    .padding(.top, 4)
            }

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("今日待办")
                            .font(.system(size: 14.5, weight: .semibold))
                            .tracking(-0.1)
                            .foregroundStyle(MoMoPalette.ink)
                        if !store.todos.isEmpty {
                            Text("已完成 \(completedCount) / \(store.todos.count)")
                                .font(.system(size: 11.5))
                                .monospacedDigit()
                                .foregroundStyle(MoMoPalette.muted)
                        }
                    }
                    Text("自动按工作与生活归类，支持勾选、补充或一键交给 MoMo")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MoMoPalette.muted)
                }
                Spacer(minLength: 8)

                if isEditable && store.isConfigured {
                    Button {
                        Task { await store.refreshTodos() }
                    } label: {
                        HStack(spacing: 4) {
                            if store.isTodosGenerating {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.85)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            Text(store.isTodosGenerating ? "梳理中…" : (store.todos.isEmpty ? "自动梳理" : "重新梳理"))
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(MoMoPalette.muted)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(MoMoPalette.hoverFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isTodosGenerating)
                    .help("结合最新录音、提醒与日程重新梳理工作和生活待办")
                    .accessibilityIdentifier("today.todos.refresh")
                }
            }

            if store.isTodosGenerating && store.todos.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在从近期的录音、提醒与项目脉络中梳理工作和生活待办…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MoMoPalette.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .background(MoMoPalette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                #if os(macOS)
                HStack(alignment: .top, spacing: 28) {
                    TodayTodoColumnView(
                        title: "工作",
                        symbol: "briefcase",
                        category: .work,
                        items: store.workTodos,
                        emptyText: "今日暂无工作待办",
                        isEditable: isEditable,
                        canDispatch: canDispatch,
                        store: store,
                        onDispatch: onDispatch
                    )
                    .frame(maxWidth: .infinity, alignment: .topLeading)

                    TodayTodoColumnView(
                        title: "生活",
                        symbol: "leaf",
                        category: .life,
                        items: store.lifeTodos,
                        emptyText: "今日暂无生活待办",
                        isEditable: isEditable,
                        canDispatch: canDispatch,
                        store: store,
                        onDispatch: onDispatch
                    )
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                #else
                VStack(alignment: .leading, spacing: 18) {
                    TodayTodoColumnView(
                        title: "工作",
                        symbol: "briefcase",
                        category: .work,
                        items: store.workTodos,
                        emptyText: "今日暂无工作待办",
                        isEditable: isEditable,
                        canDispatch: canDispatch,
                        store: store,
                        onDispatch: onDispatch
                    )
                    TodayTodoColumnView(
                        title: "生活",
                        symbol: "leaf",
                        category: .life,
                        items: store.lifeTodos,
                        emptyText: "今日暂无生活待办",
                        isEditable: isEditable,
                        canDispatch: canDispatch,
                        store: store,
                        onDispatch: onDispatch
                    )
                }
                #endif
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: store.todos.map { "\($0.id):\($0.completed)" })
        .accessibilityIdentifier("today.todos.section")
    }
}

private struct TodayTodoColumnView: View {
    let title: String
    let symbol: String
    let category: TodayTodoCategory
    let items: [TodayTodoItem]
    let emptyText: String
    let isEditable: Bool
    let canDispatch: Bool
    let store: InterestReadingStore
    let onDispatch: (TodayTodoItem) -> Void

    @State private var adding = false
    @State private var draft = ""
    @FocusState private var inputFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var accentColor: Color {
        switch category {
        case .work:
            return colorScheme == .dark
                ? Color(red: 0.62, green: 0.72, blue: 0.86)
                : Color(red: 0.25, green: 0.36, blue: 0.50)
        case .life:
            return colorScheme == .dark
                ? Color(red: 0.62, green: 0.80, blue: 0.68)
                : Color(red: 0.24, green: 0.46, blue: 0.34)
        }
    }

    private var openCount: Int {
        items.filter { !$0.completed }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accentColor)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MoMoPalette.ink)
                if !items.isEmpty {
                    Text("\(openCount)")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(MoMoPalette.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(MoMoPalette.hoverFill, in: Capsule())
                }
                Spacer(minLength: 4)
                if isEditable {
                    Button {
                        adding.toggle()
                        if adding {
                            inputFocused = true
                        } else {
                            draft = ""
                        }
                    } label: {
                        Image(systemName: adding ? "xmark" : "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(MoMoPalette.muted)
                            .frame(width: 24, height: 24)
                            .background(MoMoPalette.hoverFill, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(adding ? "取消添加" : "添加\(title)待办")
                    .accessibilityLabel("添加\(title)待办")
                    .accessibilityIdentifier("today.todos.add.\(category.rawValue)")
                }
            }

            if adding {
                HStack(spacing: 6) {
                    TextField("添加\(title)待办…", text: $draft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .focused($inputFocused)
                        .onSubmit { submitDraft() }
                        .accessibilityIdentifier("today.todos.input.\(category.rawValue)")

                    Button {
                        submitDraft()
                    } label: {
                        Text("添加")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(
                                draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? MoMoPalette.muted
                                    : MoMoPalette.canvas
                            )
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? MoMoPalette.hoverFill
                                    : MoMoPalette.ink,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(MoMoPalette.surface.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.6)
                }
            }

            if items.isEmpty && !adding {
                Text(isEditable ? "\(emptyText)，点 + 可随手记一条" : emptyText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MoMoPalette.muted.opacity(0.75))
                    .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { item in
                        TodayTodoRowView(
                            item: item,
                            accentColor: accentColor,
                            canDispatch: canDispatch && !item.completed,
                            onToggle: { store.toggleTodo(item) },
                            onDispatch: { onDispatch(item) },
                            onDismiss: { store.dismissTodo(item) }
                        )
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(MoMoPalette.surface.opacity(colorScheme == .dark ? 0.36 : 0.48))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(MoMoPalette.borderSubtle, lineWidth: 0.6)
        }
    }

    private func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        adding = false
        Task {
            await store.addTodo(category: category, title: text)
        }
    }
}

private struct TodayTodoRowView: View {
    let item: TodayTodoItem
    let accentColor: Color
    let canDispatch: Bool
    let onToggle: () -> Void
    let onDispatch: () -> Void
    let onDismiss: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onToggle) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(item.completed ? MoMoPalette.ink : Color.clear)
                        .frame(width: 17, height: 17)
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(
                                    item.completed ? MoMoPalette.ink : MoMoPalette.borderStrong,
                                    lineWidth: 1.2
                                )
                        }
                    if item.completed {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(MoMoPalette.canvas)
                    }
                }
                .padding(.top, 1.5)
                .frame(width: 22, height: 22, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.completed ? "取消完成：\(item.title)" : "标记完成：\(item.title)")
            .accessibilityIdentifier("today.todos.toggle.\(item.id)")

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(MoMoPalette.ink)
                    .strikethrough(item.completed, color: MoMoPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)

                if !item.detail.isEmpty {
                    Text(item.detail)
                        .font(.system(size: 12))
                        .lineSpacing(2.5)
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !item.due.isEmpty || !item.source.isEmpty {
                    HStack(spacing: 6) {
                        if !item.due.isEmpty {
                            Text(item.due)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(accentColor)
                        }
                        if !item.due.isEmpty && !item.source.isEmpty {
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundStyle(MoMoPalette.muted.opacity(0.55))
                        }
                        if !item.source.isEmpty {
                            Text(item.source)
                                .font(.system(size: 11))
                                .foregroundStyle(MoMoPalette.muted.opacity(0.78))
                        }
                    }
                    .padding(.top, 1)
                }
            }
            .opacity(item.completed ? 0.48 : 1.0)
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 2) {
                if canDispatch {
                    Button(action: onDispatch) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MoMoPalette.muted)
                            .frame(width: 24, height: 24)
                            .background(MoMoPalette.hoverFill, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("交给 MoMo 推进这项待办")
                    .accessibilityLabel("交给 MoMo 推进：\(item.title)")
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("移除这项待办")
                .accessibilityLabel("移除待办：\(item.title)")
            }
            #if os(macOS)
            .opacity(isHovered ? 0.92 : 0.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
            #else
            .opacity(0.78)
            #endif
        }
        .padding(.vertical, 3)
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
    }
}
