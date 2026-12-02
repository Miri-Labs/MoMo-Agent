import SwiftUI
import MoMoAgentClient
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Editorial Date & Time Formatting Helpers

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

    private static let cnCompactDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans_CN")
        f.dateFormat = "M月d日 · EEEE"
        return f
    }()

    private static let timeHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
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

    static func mastheadKicker(for day: String, compact: Bool = false) -> String {
        guard let date = parse(day) else { return day }
        return compact ? cnCompactDateFormatter.string(from: date) : cnYearMonthDayFormatter.string(from: date)
    }

    static func updatedClockLabel(for date: Date) -> String {
        timeHMFormatter.string(from: date)
    }

    static func mastheadTitle(for day: String) -> String {
        if day.isEmpty || isToday(day) {
            let hour = Calendar.current.component(.hour, from: Date())
            if hour < 12 { return "早安，今日脉络" }
            if hour < 14 { return "午间，今日脉络" }
            if hour < 18 { return "今日脉络" }
            return "今日回顾"
        }
        if isYesterday(day) {
            return "昨日简报"
        }
        if let date = parse(day) {
            return cnFullFormatter.string(from: date)
        }
        return day
    }
}

#if os(iOS)
private enum TodayHaptics {
    @MainActor static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .medium) {
        let gen = UIImpactFeedbackGenerator(style: style)
        gen.prepare()
        gen.impactOccurred()
    }

    @MainActor static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        let gen = UINotificationFeedbackGenerator()
        gen.prepare()
        gen.notificationOccurred(type)
    }
}
#endif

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
    #if os(iOS)
    @State private var isSwipingTodoCard = false
    @State private var pageDragOffset: CGFloat = 0
    @State private var pageDragAxis: PageDragAxis? = nil
    @State private var pageSwipeThresholdHit = false

    private enum PageDragAxis {
        case horizontal
        case vertical
    }

    private let pageSwipeThreshold: CGFloat = 72
    #endif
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

    private var showTodosSection: Bool {
        isTodayEdition || !store.todos.isEmpty || store.isTodosGenerating
    }

    private var todaySections: DreamBriefingDocument.TodaySections? {
        guard let raw = activeRawMarkdown else { return nil }
        return DreamBriefingDocument.extractTodaySections(
            from: raw,
            stripTodoSection: showTodosSection
        )
    }

    private var visibleActionCards: [DreamBriefingCard] {
        guard canDispatchAction, let doc = parsedDocument, !doc.cards.isEmpty else { return [] }
        if !store.isViewingLatestDay { return [] }
        let allDismissed = dismissedCardIDs.union(DreamDismissedCardsStore.load())
        return doc.cards.filter { !$0.isDismissed(in: allDismissed, headline: doc.headline) }
    }

    private var hasNarrativeContent: Bool {
        todaySections?.rhythmSummary != nil || todaySections?.narrativeMarkdown != nil
    }

    private var hasAnyContent: Bool {
        hasNarrativeContent || !store.todos.isEmpty || store.isTodosGenerating || !store.items.isEmpty || store.isGenerating
    }

    private var summaryByDay: [String: TodayEditionSummary] {
        Dictionary(uniqueKeysWithValues: store.editionSummaries.map { ($0.day, $0) })
    }

    private var liveUpdateBadgeText: String? {
        guard isTodayEdition else { return nil }
        if store.isRegeneratingBriefing || store.isTodosGenerating {
            return "正在随今日更新…"
        }
        if let updatedAt = store.lastUpdatedAt {
            return "动态更新 · \(TodayDateFormatter.updatedClockLabel(for: updatedAt))"
        }
        return "随今日动态更新"
    }

    private var todoCardSwipingBinding: Binding<Bool> {
        #if os(iOS)
        return $isSwipingTodoCard
        #else
        return .constant(false)
        #endif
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
        ZStack {
            ScrollView {
                magazineColumn
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .padding(.bottom, 44)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .offset(x: pageDragOffset * 0.24)
            .refreshable {
                await store.refresh(minimumInterval: 0)
                await onRefreshRequested?()
            }

            if abs(pageDragOffset) > 14 {
                pageSwipeEdgeIndicator
                    .allowsHitTesting(false)
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 30, coordinateSpace: .local)
                .onChanged { value in
                    guard !isSwipingTodoCard, !store.isLoadingEdition, store.availableDays.count > 1 else { return }
                    let dx = value.translation.width
                    let dy = value.translation.height
                    if pageDragAxis == nil {
                        if abs(dx) > abs(dy) * 1.55 {
                            pageDragAxis = .horizontal
                        } else {
                            pageDragAxis = .vertical
                        }
                    }
                    guard pageDragAxis == .horizontal else { return }
                    let canFlip = dx > 0 ? store.canStepOlder : store.canStepNewer
                    let maxPull: CGFloat = canFlip ? 116 : 26
                    let clamped = max(-maxPull, min(maxPull, dx))
                    pageDragOffset = clamped
                    if canFlip {
                        let crossed = abs(clamped) >= pageSwipeThreshold
                        if crossed != pageSwipeThresholdHit {
                            pageSwipeThresholdHit = crossed
                            if crossed {
                                TodayHaptics.impact(.light)
                            }
                        }
                    }
                }
                .onEnded { _ in
                    let axis = pageDragAxis
                    let finalOffset = pageDragOffset
                    pageDragAxis = nil
                    pageSwipeThresholdHit = false
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        pageDragOffset = 0
                    }
                    guard axis == .horizontal, !isSwipingTodoCard else { return }
                    if finalOffset >= pageSwipeThreshold && store.canStepOlder {
                        TodayHaptics.impact(.medium)
                        Task { await store.stepDay(older: true) }
                    } else if finalOffset <= -pageSwipeThreshold && store.canStepNewer {
                        TodayHaptics.impact(.medium)
                        Task { await store.stepDay(older: false) }
                    }
                }
        )
        .background(MoMoPalette.paper.ignoresSafeArea())
        .navigationTitle("今日")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.isViewingLatestDay, let latest = store.availableDays.first {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        TodayHaptics.impact(.light)
                        Task { await store.selectDay(latest) }
                    } label: {
                        Text("回到今日")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.ink)
                    }
                }
            }
            ToolbarItem(placement: .principal) {
                editionSwitcherCapsule
            }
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

    #if os(iOS)
    private var adjacentOlderDayLabel: String? {
        guard let idx = store.availableDays.firstIndex(of: activeDay),
              store.availableDays.indices.contains(idx + 1) else { return nil }
        return TodayDateFormatter.pickerLabel(for: store.availableDays[idx + 1])
    }

    private var adjacentNewerDayLabel: String? {
        guard let idx = store.availableDays.firstIndex(of: activeDay),
              idx > 0 else { return nil }
        return TodayDateFormatter.pickerLabel(for: store.availableDays[idx - 1])
    }

    private var pageSwipeEdgeIndicator: some View {
        let goingOlder = pageDragOffset > 0
        let canFlip = goingOlder ? store.canStepOlder : store.canStepNewer
        let progress = min(1.0, abs(pageDragOffset) / pageSwipeThreshold)
        let labelText: String = {
            if !canFlip {
                return goingOlder ? "已是最早一期" : "已是最新一期"
            }
            if goingOlder {
                return adjacentOlderDayLabel ?? "前一期"
            }
            return adjacentNewerDayLabel ?? "后一期"
        }()

        return HStack {
            if goingOlder {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11.5, weight: .bold))
                    Text(labelText)
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(canFlip && progress >= 1 ? MoMoPalette.canvas : MoMoPalette.ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    (canFlip && progress >= 1 ? MoMoPalette.ink : MoMoPalette.surface.opacity(0.95)),
                    in: Capsule()
                )
                .shadow(color: Color.black.opacity(0.12), radius: 8, y: 2)
                .padding(.leading, 14)
                .opacity(0.35 + 0.65 * progress)
                .scaleEffect(0.92 + 0.08 * progress)
                Spacer()
            } else {
                Spacer()
                HStack(spacing: 5) {
                    Text(labelText)
                        .font(.system(size: 12.5, weight: .semibold))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .bold))
                }
                .foregroundStyle(canFlip && progress >= 1 ? MoMoPalette.canvas : MoMoPalette.ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    (canFlip && progress >= 1 ? MoMoPalette.ink : MoMoPalette.surface.opacity(0.95)),
                    in: Capsule()
                )
                .shadow(color: Color.black.opacity(0.12), radius: 8, y: 2)
                .padding(.trailing, 14)
                .opacity(0.35 + 0.65 * progress)
                .scaleEffect(0.92 + 0.08 * progress)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
    #endif

    // MARK: - Top Edition Switcher & Controls

    #if os(macOS)
    private var macEditionTopBar: some View {
        ZStack {
            DesktopWindowDragRegion()
            editionSwitcherRow
            HStack(spacing: 10) {
                Spacer(minLength: 12)
                if store.isLoadingEdition || store.isRegeneratingBriefing {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(store.isRegeneratingBriefing ? "正在更新今日刊…" : "读取中…")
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
            editionSwitcherCapsule

            if !store.isViewingLatestDay, let latest = store.availableDays.first {
                Button {
                    Task { await store.selectDay(latest) }
                } label: {
                    Text("回到今日")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .foregroundStyle(MoMoPalette.ink.opacity(0.8))
                        .background(MoMoPalette.hoverFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var editionSwitcherCapsule: some View {
        HStack(spacing: 2) {
            Button {
                #if os(iOS)
                TodayHaptics.impact(.light)
                #endif
                Task { await store.stepDay(older: true) }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(store.canStepOlder ? MoMoPalette.ink : MoMoPalette.muted.opacity(0.32))
                    #if os(iOS)
                    .frame(width: 28, height: 28)
                    #else
                    .frame(width: 26, height: 26)
                    #endif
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
                HStack(spacing: 4.5) {
                    Image(systemName: "sun.horizon")
                        #if os(iOS)
                        .font(.system(size: 12, weight: .medium))
                        #else
                        .font(.system(size: 11.5, weight: .medium))
                        #endif
                        .foregroundStyle(MoMoPalette.muted)
                    Text(TodayDateFormatter.pickerLabel(for: activeDay))
                        #if os(iOS)
                        .font(.system(size: 13.5, weight: .semibold))
                        #else
                        .font(.system(size: 12.5, weight: .medium))
                        #endif
                        .foregroundStyle(MoMoPalette.ink)
                        .lineLimit(1)
                    if store.availableDays.count > 1 {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(MoMoPalette.muted.opacity(0.7))
                    }
                }
                #if os(iOS)
                .padding(.horizontal, 6)
                .frame(height: 28)
                #else
                .padding(.horizontal, 8)
                .frame(height: 26)
                #endif
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("today.editionPicker")

            Button {
                #if os(iOS)
                TodayHaptics.impact(.light)
                #endif
                Task { await store.stepDay(older: false) }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(store.canStepNewer ? MoMoPalette.ink : MoMoPalette.muted.opacity(0.32))
                    #if os(iOS)
                    .frame(width: 28, height: 28)
                    #else
                    .frame(width: 26, height: 26)
                    #endif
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
    }

    private var refreshMenu: some View {
        Menu {
            Button {
                Task {
                    await store.regenerateTodayBriefing()
                    await onRefreshRequested?()
                }
            } label: {
                Label("按最新进展更新今日刊", systemImage: "sun.horizon")
            }
            .disabled(!store.isConfigured || store.isRegeneratingBriefing)

            Button {
                Task { await store.refreshTodos() }
            } label: {
                Label("重新梳理工作与生活待办", systemImage: "checklist")
            }
            .disabled(!store.isConfigured || store.isTodosGenerating)

            Button {
                Task { await store.triggerServerRefresh() }
            } label: {
                Label("换一批「与你关心有关」", systemImage: "sparkles")
            }
            .disabled(!store.isConfigured || store.isGenerating)

            Divider()

            Button {
                Task {
                    await store.refresh(minimumInterval: 0)
                    await onRefreshRequested?()
                }
            } label: {
                Label("同步最新状态", systemImage: "arrow.clockwise")
            }
        } label: {
            Group {
                if store.isRefreshing || store.isRegeneratingBriefing {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: "arrow.clockwise")
                        #if os(iOS)
                        .font(.system(size: 13.5, weight: .medium))
                        #else
                        .font(.system(size: 12, weight: .medium))
                        #endif
                        .foregroundStyle(MoMoPalette.muted)
                }
            }
            #if os(iOS)
            .frame(width: 32, height: 32)
            #else
            .frame(width: 28, height: 28)
            #endif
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
        VStack(alignment: .leading, spacing: magazineSectionSpacing) {
            // Editorial Masthead
            editorialMasthead

            if let error = store.error, !error.isEmpty {
                Text(error)
                    #if os(iOS)
                    .font(.system(size: 13))
                    #else
                    .font(.system(size: 12))
                    #endif
                    .foregroundStyle(MoMoPalette.failure)
            }

            if !hasAnyContent && !store.isLoadingEdition {
                emptyEditionCard
            } else {
                // 1. Editorial Rhythm Lead Deck ("状态与节律")
                if let rhythm = todaySections?.rhythmSummary {
                    TodayRhythmLeadCard(text: rhythm)
                }

                // 2. Editorial Narrative ("昨日原音与推进脉络" / "今日脉络与最新进展")
                if let bodyMarkdown = todaySections?.narrativeMarkdown {
                    MarkdownReadingView(
                        markdown: bodyMarkdown,
                        accessibilityID: "today.briefingMarkdown",
                        handwriting: true
                    )
                    .equatable()
                    .memoryNotebookPage(borderless: true)
                }

                // 3. Standalone Interactive Work & Life Todo Component
                if showTodosSection {
                    TodayTodoBoardSection(
                        store: store,
                        isEditable: isTodayEdition,
                        canDispatch: canDispatchAction && onDispatchTodo != nil,
                        showsTopDivider: hasNarrativeContent,
                        isSwipingCard: todoCardSwipingBinding,
                        onDispatch: { item in
                            store.delegateTodo(item)
                            onDispatchTodo?(item)
                        }
                    )
                    .padding(.top, 2)
                }

                // 4. Interactive Action Cards (only on latest edition when present)
                if !visibleActionCards.isEmpty, let doc = parsedDocument, let onSelectActionCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("还可以直接交给 MoMo")
                            #if os(iOS)
                            .font(.system(size: 13.5, weight: .semibold))
                            #else
                            .font(.system(size: 12, weight: .semibold))
                            #endif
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
                        VStack(spacing: 12) {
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

                // 5. "与你关心有关" Dayflow-grade Magazine Reading Spread
                let showReadingSection = !store.items.isEmpty || store.isGenerating || isTodayEdition
                if showReadingSection {
                    InterestReadingSectionView(
                        store: store,
                        showsRefreshWhenEmpty: isTodayEdition,
                        showsTopDivider: hasNarrativeContent || showTodosSection || !visibleActionCards.isEmpty
                    )
                    .padding(.top, 4)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: activeDay)
    }

    private var magazineSectionSpacing: CGFloat {
        #if os(iOS)
        return 26
        #else
        return 24
        #endif
    }

    private var editorialMasthead: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                #if os(iOS)
                Text(TodayDateFormatter.mastheadKicker(for: activeDay, compact: true))
                    .font(.system(size: 13, weight: .medium))
                    .tracking(0.4)
                    .foregroundStyle(MoMoPalette.muted)
                #else
                Text(TodayDateFormatter.mastheadKicker(for: activeDay, compact: false))
                    .font(.system(size: 12, weight: .medium))
                    .tracking(0.35)
                    .foregroundStyle(MoMoPalette.muted)
                #endif

                Spacer(minLength: 6)

                if let liveText = liveUpdateBadgeText {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(colorScheme == .dark
                                ? Color(red: 0.45, green: 0.80, blue: 0.58)
                                : Color(red: 0.20, green: 0.58, blue: 0.36))
                            .frame(width: 6, height: 6)
                        Text(liveText)
                            #if os(iOS)
                            .font(.system(size: 11.5, weight: .medium))
                            #else
                            .font(.system(size: 11, weight: .medium))
                            #endif
                            .monospacedDigit()
                            .foregroundStyle(MoMoPalette.muted)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(MoMoPalette.hoverFill.opacity(0.85), in: Capsule())
                } else if !activeDay.isEmpty {
                    Text("历史归档")
                        #if os(iOS)
                        .font(.system(size: 11.5, weight: .medium))
                        #else
                        .font(.system(size: 10.5, weight: .medium))
                        #endif
                        .foregroundStyle(MoMoPalette.muted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MoMoPalette.hoverFill, in: Capsule())
                }
            }

            Text(TodayDateFormatter.mastheadTitle(for: activeDay))
                #if os(iOS)
                .font(.system(size: 30, weight: .bold))
                .tracking(-0.6)
                #else
                .font(.system(size: 28, weight: .bold))
                .tracking(-0.45)
                #endif
                .foregroundStyle(MoMoPalette.ink)

            // Classic editorial double hairline rule
            VStack(spacing: 2.5) {
                Rectangle()
                    .fill(MoMoPalette.ink.opacity(colorScheme == .dark ? 0.16 : 0.13))
                    .frame(height: 1)
                Rectangle()
                    .fill(MoMoPalette.ink.opacity(colorScheme == .dark ? 0.08 : 0.06))
                    .frame(height: 0.5)
            }
            .padding(.top, 2)
            .accessibilityHidden(true)
        }
    }

    private var emptyEditionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "sun.horizon")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(MoMoPalette.muted)
                Text("今天这期还没出炉")
                    #if os(iOS)
                    .font(.system(size: 16.5, weight: .semibold))
                    #else
                    .font(.system(size: 15, weight: .semibold))
                    #endif
                    .foregroundStyle(MoMoPalette.ink)
            }
            Text("MoMo 会随着你今天的录音、日程与进展动态更新今日脉络、工作与生活待办，并联网实读挑选延伸阅读。")
                #if os(iOS)
                .font(.system(size: 14.5))
                .lineSpacing(4.5)
                #else
                .font(.system(size: 13))
                .lineSpacing(3.5)
                #endif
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
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        Text(store.isRegeneratingBriefing ? "正在生成今日刊…" : "立即生成今日刊")
                            #if os(iOS)
                            .font(.system(size: 14, weight: .medium))
                            #else
                            .font(.system(size: 13, weight: .medium))
                            #endif
                    }
                    .foregroundStyle(MoMoPalette.canvas)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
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
            RoundedRectangle(cornerRadius: 16, style: .continuous)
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

// MARK: - Editorial Lead Deck ("状态与节律")

private struct TodayRhythmLeadCard: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    private var accentColor: Color {
        colorScheme == .dark
            ? Color(red: 0.85, green: 0.66, blue: 0.46)
            : Color(red: 0.68, green: 0.44, blue: 0.24)
    }

    private var fillColor: Color {
        colorScheme == .dark
            ? Color(red: 0.17, green: 0.15, blue: 0.13).opacity(0.65)
            : Color(red: 0.975, green: 0.96, blue: 0.935)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(accentColor.opacity(0.75))
                .frame(width: 2.5)
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "sun.horizon.fill")
                        #if os(iOS)
                        .font(.system(size: 11.5, weight: .semibold))
                        #else
                        .font(.system(size: 10.5, weight: .semibold))
                        #endif
                        .foregroundStyle(accentColor)
                    Text("状态与节律")
                        #if os(iOS)
                        .font(.system(size: 12.5, weight: .semibold))
                        #else
                        .font(.system(size: 11.5, weight: .semibold))
                        #endif
                        .tracking(0.3)
                        .foregroundStyle(accentColor)
                }

                Text(text)
                    #if os(iOS)
                    .font(.system(size: 15.5, weight: .regular))
                    .lineSpacing(5.5)
                    #else
                    .font(.system(size: 14, weight: .regular))
                    .lineSpacing(4.5)
                    #endif
                    .foregroundStyle(MoMoPalette.ink.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        #if os(iOS)
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        #else
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        #endif
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(fillColor)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(accentColor.opacity(colorScheme == .dark ? 0.16 : 0.14), lineWidth: 0.7)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("today.rhythmCard")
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
                    #if os(iOS)
                    .frame(width: 46, height: 46)
                    #else
                    .frame(width: 44, height: 44)
                    #endif
                VStack(alignment: .leading, spacing: 3) {
                    Text(card.title)
                        #if os(iOS)
                        .font(.system(size: 15.5, weight: .semibold))
                        #else
                        .font(.system(size: 13.5, weight: .semibold))
                        #endif
                        .foregroundStyle(MoMoPalette.ink)
                        .lineLimit(1)
                    Text(card.subtitle)
                        #if os(iOS)
                        .font(.system(size: 13.5))
                        #else
                        .font(.system(size: 12))
                        #endif
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    #if os(iOS)
                    .font(.system(size: 12, weight: .semibold))
                    #else
                    .font(.system(size: 10.5, weight: .semibold))
                    #endif
                    .foregroundStyle(isHovered ? MoMoPalette.ink : MoMoPalette.muted.opacity(0.65))
            }
            #if os(iOS)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            #else
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            #endif
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isDark ? MoMoPalette.surface.opacity(0.55) : MoMoPalette.surface.opacity(0.68))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isHovered ? MoMoPalette.borderStrong : MoMoPalette.borderSubtle, lineWidth: 0.7)
            }
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
    }
}

// MARK: - Standalone Interactive Work & Life Todo Component

private struct TodayTodoBoardSection: View {
    let store: InterestReadingStore
    let isEditable: Bool
    let canDispatch: Bool
    let showsTopDivider: Bool
    @Binding var isSwipingCard: Bool
    let onDispatch: (TodayTodoItem) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var suggestedCount: Int {
        store.suggestedTodos.count
    }

    private var completedCount: Int {
        store.todos.filter(\.completed).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sectionSpacing) {
            if showsTopDivider {
                Rectangle()
                    .fill(MoMoPalette.borderSubtle)
                    .frame(height: 0.6)
                    .padding(.top, 4)
            }

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("今日待办")
                            #if os(iOS)
                            .font(.system(size: 19, weight: .bold))
                            .tracking(-0.3)
                            #else
                            .font(.system(size: 15.5, weight: .semibold))
                            .tracking(-0.15)
                            #endif
                            .foregroundStyle(MoMoPalette.ink)

                        if suggestedCount > 0 {
                            Text("待拍板 \(suggestedCount)")
                                #if os(iOS)
                                .font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                #else
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                #endif
                                .monospacedDigit()
                                .foregroundStyle(colorScheme == .dark
                                    ? Color(red: 0.95, green: 0.78, blue: 0.52)
                                    : Color(red: 0.64, green: 0.39, blue: 0.14))
                                .background(
                                    (colorScheme == .dark
                                        ? Color(red: 0.95, green: 0.78, blue: 0.52).opacity(0.16)
                                        : Color(red: 0.96, green: 0.89, blue: 0.76)),
                                    in: Capsule()
                                )
                        } else if !store.todos.isEmpty {
                            Text("已完成 \(completedCount) / \(store.todos.count)")
                                #if os(iOS)
                                .font(.system(size: 12.5))
                                #else
                                .font(.system(size: 11.5))
                                #endif
                                .monospacedDigit()
                                .foregroundStyle(MoMoPalette.muted)
                        }
                    }

                    if suggestedCount > 0 && isEditable {
                        #if os(iOS)
                        Text("左滑收入清单 · 右滑忽略 · 点「让 MoMo 做」直接交办，MoMo 会记住你的偏好")
                            .font(.system(size: 12.5))
                            .foregroundStyle(MoMoPalette.muted)
                        #else
                        Text("可确认收入、忽略不相关项，或一键「让 MoMo 做」，MoMo 会持续学习你的偏好")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MoMoPalette.muted)
                        #endif
                    } else {
                        Text("随今日录音与对话动态梳理，按工作与生活归类")
                            #if os(iOS)
                            .font(.system(size: 13))
                            #else
                            .font(.system(size: 11.5))
                            #endif
                            .foregroundStyle(MoMoPalette.muted)
                    }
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
                                    #if os(iOS)
                                    .font(.system(size: 11.5, weight: .medium))
                                    #else
                                    .font(.system(size: 10.5, weight: .medium))
                                    #endif
                            }
                            Text(store.isTodosGenerating ? "梳理中…" : (store.todos.isEmpty ? "梳理待办" : "重新梳理"))
                                #if os(iOS)
                                .font(.system(size: 12.5, weight: .medium))
                                #else
                                .font(.system(size: 11.5, weight: .medium))
                                #endif
                        }
                        .foregroundStyle(MoMoPalette.muted)
                        #if os(iOS)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        #else
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        #endif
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
                        #if os(iOS)
                        .font(.system(size: 14))
                        #else
                        .font(.system(size: 12.5))
                        #endif
                        .foregroundStyle(MoMoPalette.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .background(MoMoPalette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                #if os(macOS)
                HStack(alignment: .top, spacing: 24) {
                    TodayTodoColumnView(
                        title: "工作",
                        symbol: "briefcase.fill",
                        category: .work,
                        items: store.workTodos,
                        emptyText: "今日暂无工作待办",
                        isEditable: isEditable,
                        canDispatch: canDispatch,
                        store: store,
                        isSwipingCard: $isSwipingCard,
                        onDispatch: onDispatch
                    )
                    .frame(maxWidth: .infinity, alignment: .topLeading)

                    TodayTodoColumnView(
                        title: "生活",
                        symbol: "leaf.fill",
                        category: .life,
                        items: store.lifeTodos,
                        emptyText: "今日暂无生活待办",
                        isEditable: isEditable,
                        canDispatch: canDispatch,
                        store: store,
                        isSwipingCard: $isSwipingCard,
                        onDispatch: onDispatch
                    )
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                #else
                VStack(alignment: .leading, spacing: 18) {
                    TodayTodoColumnView(
                        title: "工作",
                        symbol: "briefcase.fill",
                        category: .work,
                        items: store.workTodos,
                        emptyText: "今日暂无工作待办",
                        isEditable: isEditable,
                        canDispatch: canDispatch,
                        store: store,
                        isSwipingCard: $isSwipingCard,
                        onDispatch: onDispatch
                    )
                    TodayTodoColumnView(
                        title: "生活",
                        symbol: "leaf.fill",
                        category: .life,
                        items: store.lifeTodos,
                        emptyText: "今日暂无生活待办",
                        isEditable: isEditable,
                        canDispatch: canDispatch,
                        store: store,
                        isSwipingCard: $isSwipingCard,
                        onDispatch: onDispatch
                    )
                }
                #endif
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: store.todos.map { "\($0.id):\($0.status.rawValue):\($0.completed)" })
        .accessibilityIdentifier("today.todos.section")
    }

    private var sectionSpacing: CGFloat {
        #if os(iOS)
        return 16
        #else
        return 14
        #endif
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
    @Binding var isSwipingCard: Bool
    let onDispatch: (TodayTodoItem) -> Void

    @State private var adding = false
    @State private var draft = ""
    @FocusState private var inputFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var accentColor: Color {
        switch category {
        case .work:
            return colorScheme == .dark
                ? Color(red: 0.58, green: 0.72, blue: 0.90)
                : Color(red: 0.22, green: 0.36, blue: 0.54)
        case .life:
            return colorScheme == .dark
                ? Color(red: 0.56, green: 0.80, blue: 0.65)
                : Color(red: 0.20, green: 0.49, blue: 0.34)
        }
    }

    private var openCount: Int {
        items.filter { !$0.completed }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    #if os(iOS)
                    .font(.system(size: 13, weight: .semibold))
                    #else
                    .font(.system(size: 11.5, weight: .semibold))
                    #endif
                    .foregroundStyle(accentColor)

                Text(title)
                    #if os(iOS)
                    .font(.system(size: 15.5, weight: .bold))
                    #else
                    .font(.system(size: 13.5, weight: .semibold))
                    #endif
                    .foregroundStyle(MoMoPalette.ink)

                if !items.isEmpty {
                    Text("\(openCount)")
                        #if os(iOS)
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        #else
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        #endif
                        .monospacedDigit()
                        .foregroundStyle(accentColor)
                        .background(accentColor.opacity(colorScheme == .dark ? 0.16 : 0.11), in: Capsule())
                }

                Spacer(minLength: 4)

                if isEditable {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            adding.toggle()
                        }
                        if adding {
                            inputFocused = true
                        } else {
                            draft = ""
                        }
                    } label: {
                        Image(systemName: adding ? "xmark" : "plus")
                            #if os(iOS)
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 28)
                            #else
                            .font(.system(size: 10.5, weight: .semibold))
                            .frame(width: 24, height: 24)
                            #endif
                            .foregroundStyle(MoMoPalette.muted)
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
                HStack(spacing: 8) {
                    TextField("记一条\(title)待办…", text: $draft)
                        .textFieldStyle(.plain)
                        #if os(iOS)
                        .font(.system(size: 15))
                        #else
                        .font(.system(size: 13))
                        #endif
                        .focused($inputFocused)
                        .onSubmit { submitDraft() }
                        .accessibilityIdentifier("today.todos.input.\(category.rawValue)")

                    Button {
                        submitDraft()
                    } label: {
                        Text("添加")
                            #if os(iOS)
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            #else
                            .font(.system(size: 11.5, weight: .medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            #endif
                            .foregroundStyle(
                                draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? MoMoPalette.muted
                                    : MoMoPalette.canvas
                            )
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
                #if os(iOS)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                #else
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                #endif
                .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.7)
                }
            }

            if items.isEmpty && !adding {
                Text(isEditable ? "\(emptyText)，点 + 可随手记一条" : emptyText)
                    #if os(iOS)
                    .font(.system(size: 13.5))
                    #else
                    .font(.system(size: 12.5))
                    #endif
                    .foregroundStyle(MoMoPalette.muted.opacity(0.75))
                    .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(items) { item in
                        TodayInteractiveTodoCard(
                            item: item,
                            accentColor: accentColor,
                            isEditable: isEditable,
                            canDispatch: canDispatch && !item.completed,
                            isSwipingCard: $isSwipingCard,
                            onConfirm: { store.confirmTodo(item) },
                            onToggle: { store.toggleTodo(item) },
                            onDispatch: { onDispatch(item) },
                            onDismiss: { store.dismissTodo(item) }
                        )
                    }
                }
            }
        }
        #if os(iOS)
        .padding(16)
        #else
        .padding(14)
        #endif
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(MoMoPalette.surface.opacity(colorScheme == .dark ? 0.34 : 0.46))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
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

// MARK: - Tactile Interactive Swipeable Todo Card

private struct TodayInteractiveTodoCard: View {
    let item: TodayTodoItem
    let accentColor: Color
    let isEditable: Bool
    let canDispatch: Bool
    @Binding var isSwipingCard: Bool
    let onConfirm: () -> Void
    let onToggle: () -> Void
    let onDispatch: () -> Void
    let onDismiss: () -> Void

    @State private var isHovered = false
    @State private var isExpanded = false
    #if os(iOS)
    @State private var dragOffsetX: CGFloat = 0
    @State private var lockedAxis: DragAxis? = nil
    @State private var thresholdTriggered = false

    private enum DragAxis {
        case horizontal
        case vertical
    }

    private let swipeTriggerThreshold: CGFloat = 68
    #endif

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var confirmGreen: Color {
        colorScheme == .dark
            ? Color(red: 0.34, green: 0.72, blue: 0.50)
            : Color(red: 0.16, green: 0.56, blue: 0.34)
    }

    private var dismissCoral: Color {
        colorScheme == .dark
            ? Color(red: 0.86, green: 0.42, blue: 0.40)
            : Color(red: 0.78, green: 0.28, blue: 0.26)
    }

    private var cardBackground: Color {
        if item.isSuggested {
            return colorScheme == .dark
                ? Color(red: 0.18, green: 0.17, blue: 0.15)
                : Color(red: 0.995, green: 0.988, blue: 0.972)
        }
        return colorScheme == .dark
            ? MoMoPalette.pane.opacity(0.65)
            : MoMoPalette.paper.opacity(0.92)
    }

    private var cardBorderColor: Color {
        if item.isSuggested {
            return accentColor.opacity(colorScheme == .dark ? 0.35 : 0.28)
        }
        return isHovered ? MoMoPalette.borderDefault : MoMoPalette.borderSubtle.opacity(0.85)
    }

    var body: some View {
        #if os(iOS)
        ZStack {
            if isEditable && dragOffsetX != 0 {
                swipeUnderlay
            }
            cardSurface
                .offset(x: dragOffsetX)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 14, coordinateSpace: .local)
                        .onChanged { value in
                            guard isEditable else { return }
                            let dx = value.translation.width
                            let dy = value.translation.height
                            if lockedAxis == nil {
                                if abs(dx) > abs(dy) * 1.35 {
                                    lockedAxis = .horizontal
                                    isSwipingCard = true
                                } else {
                                    lockedAxis = .vertical
                                }
                            }
                            guard lockedAxis == .horizontal else { return }
                            // Smooth soft resistance beyond threshold
                            let clamped = max(-116, min(116, dx))
                            dragOffsetX = clamped
                            let crossed = abs(clamped) >= swipeTriggerThreshold
                            if crossed != thresholdTriggered {
                                thresholdTriggered = crossed
                                if crossed {
                                    TodayHaptics.impact(.medium)
                                }
                            }
                        }
                        .onEnded { _ in
                            defer {
                                lockedAxis = nil
                                thresholdTriggered = false
                                isSwipingCard = false
                            }
                            guard isEditable, lockedAxis == .horizontal else {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.82)) {
                                    dragOffsetX = 0
                                }
                                return
                            }
                            let finalX = dragOffsetX
                            if finalX <= -swipeTriggerThreshold {
                                TodayHaptics.notify(.success)
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                    dragOffsetX = 0
                                    if item.isSuggested {
                                        onConfirm()
                                    } else {
                                        onToggle()
                                    }
                                }
                            } else if finalX >= swipeTriggerThreshold {
                                TodayHaptics.impact(.light)
                                withAnimation(.easeOut(duration: 0.2)) {
                                    dragOffsetX = 0
                                    onDismiss()
                                }
                            } else {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                    dragOffsetX = 0
                                }
                            }
                        }
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        #else
        cardSurface
            .onHover { isHovered = $0 }
        #endif
    }

    #if os(iOS)
    private var swipeUnderlay: some View {
        let isLeftSwipe = dragOffsetX < 0
        let progress = min(1.0, abs(dragOffsetX) / swipeTriggerThreshold)
        return HStack {
            if !isLeftSwipe {
                HStack(spacing: 6) {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("不需要")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.leading, 18)
                .opacity(0.4 + 0.6 * progress)
                .scaleEffect(0.92 + 0.08 * progress)
                Spacer()
            } else {
                Spacer()
                HStack(spacing: 6) {
                    Text(item.isSuggested ? "收入待办" : (item.completed ? "重开" : "已完成"))
                        .font(.system(size: 13, weight: .semibold))
                    Image(systemName: item.isSuggested ? "checkmark.circle.fill" : (item.completed ? "arrow.uturn.backward.circle.fill" : "checkmark.circle.fill"))
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.trailing, 18)
                .opacity(0.4 + 0.6 * progress)
                .scaleEffect(0.92 + 0.08 * progress)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isLeftSwipe ? confirmGreen : dismissCoral)
    }
    #endif

    private var cardSurface: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 11) {
                if item.isSuggested {
                    // Accent indicator dot for suggested items waiting to be triaged
                    ZStack {
                        Circle()
                            .fill(accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14))
                            #if os(iOS)
                            .frame(width: 22, height: 22)
                            #else
                            .frame(width: 19, height: 19)
                            #endif
                        Image(systemName: "sparkles")
                            #if os(iOS)
                            .font(.system(size: 10.5, weight: .semibold))
                            #else
                            .font(.system(size: 9.5, weight: .semibold))
                            #endif
                            .foregroundStyle(accentColor)
                    }
                    .padding(.top, 2)
                } else {
                    Button {
                        #if os(iOS)
                        TodayHaptics.impact(.light)
                        #endif
                        onToggle()
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(item.completed ? MoMoPalette.ink : Color.clear)
                                #if os(iOS)
                                .frame(width: 21, height: 21)
                                #else
                                .frame(width: 17, height: 17)
                                #endif
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(
                                            item.completed ? MoMoPalette.ink : MoMoPalette.borderStrong,
                                            lineWidth: 1.3
                                        )
                                }
                            if item.completed {
                                Image(systemName: "checkmark")
                                    #if os(iOS)
                                    .font(.system(size: 11.5, weight: .bold))
                                    #else
                                    .font(.system(size: 10, weight: .bold))
                                    #endif
                                    .foregroundStyle(MoMoPalette.canvas)
                            }
                        }
                        #if os(iOS)
                        .frame(width: 26, height: 26, alignment: .topLeading)
                        #else
                        .frame(width: 22, height: 22, alignment: .topLeading)
                        #endif
                        .padding(.top, 1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.completed ? "取消完成：\(item.title)" : "标记完成：\(item.title)")
                    .accessibilityIdentifier("today.todos.toggle.\(item.id)")
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        #if os(iOS)
                        .font(.system(size: 15.5, weight: item.isSuggested ? .semibold : .medium))
                        .lineSpacing(3)
                        #else
                        .font(.system(size: 13.5, weight: item.isSuggested ? .semibold : .medium))
                        .lineSpacing(2)
                        #endif
                        .foregroundStyle(MoMoPalette.ink)
                        .strikethrough(item.completed, color: MoMoPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)

                    if !item.detail.isEmpty {
                        Text(item.detail)
                            #if os(iOS)
                            .font(.system(size: 13.5))
                            .lineSpacing(3.5)
                            #else
                            .font(.system(size: 12))
                            .lineSpacing(2.5)
                            #endif
                            .foregroundStyle(MoMoPalette.muted)
                            .lineLimit(isExpanded ? 6 : 2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !item.due.isEmpty || !item.source.isEmpty || item.isSuggested {
                        HStack(spacing: 6) {
                            if item.isSuggested {
                                Text("MoMo 提议")
                                    #if os(iOS)
                                    .font(.system(size: 11, weight: .semibold))
                                    #else
                                    .font(.system(size: 10, weight: .semibold))
                                    #endif
                                    .foregroundStyle(accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
                            }
                            if !item.due.isEmpty {
                                Text(item.due)
                                    #if os(iOS)
                                    .font(.system(size: 12, weight: .medium))
                                    #else
                                    .font(.system(size: 11, weight: .medium))
                                    #endif
                                    .foregroundStyle(accentColor)
                            }
                            if !item.due.isEmpty && !item.source.isEmpty {
                                Text("·")
                                    .font(.system(size: 11))
                                    .foregroundStyle(MoMoPalette.muted.opacity(0.55))
                            }
                            if !item.source.isEmpty {
                                Text(item.source)
                                    #if os(iOS)
                                    .font(.system(size: 12))
                                    #else
                                    .font(.system(size: 11))
                                    #endif
                                    .foregroundStyle(MoMoPalette.muted.opacity(0.8))
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .opacity(item.completed ? 0.48 : 1.0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !item.isSuggested else { return }
                    withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.85)) {
                        isExpanded.toggle()
                    }
                }

                #if os(macOS)
                if !item.isSuggested {
                    HStack(spacing: 4) {
                        if canDispatch {
                            Button(action: onDispatch) {
                                HStack(spacing: 3) {
                                    Image(systemName: "sparkles")
                                        .font(.system(size: 9.5, weight: .semibold))
                                    Text("让 MoMo 做")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .foregroundStyle(MoMoPalette.canvas)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(MoMoPalette.ink, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("交给 MoMo 结合上下文推进这项待办")
                            .accessibilityLabel("让 MoMo 推进：\(item.title)")
                        }
                        if isEditable {
                            Button(action: onDismiss) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(MoMoPalette.muted)
                                    .frame(width: 22, height: 22)
                                    .background(MoMoPalette.hoverFill, in: Circle())
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .help("移除这项待办")
                            .accessibilityLabel("移除待办：\(item.title)")
                        }
                    }
                    .opacity(isHovered ? 1.0 : 0.0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovered)
                }
                #else
                if !item.isSuggested && !item.completed && canDispatch && !isExpanded {
                    Button {
                        TodayHaptics.impact(.medium)
                        onDispatch()
                    } label: {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(accentColor)
                            .frame(width: 30, height: 30)
                            .background(accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("让 MoMo 推进：\(item.title)")
                }
                #endif
            }

            // Interactive triage bar for suggested items OR expanded drawer for confirmed items
            if item.isSuggested && isEditable {
                suggestedActionBar
                    .padding(.top, 11)
            } else if isExpanded && !item.isSuggested {
                confirmedExpandedBar
                    .padding(.top, 10)
            }
        }
        #if os(iOS)
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        #else
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        #endif
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(cardBackground)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(cardBorderColor, lineWidth: item.isSuggested ? 0.9 : 0.6)
        }
    }

    private var suggestedActionBar: some View {
        HStack(spacing: 8) {
            Button {
                #if os(iOS)
                TodayHaptics.notify(.success)
                #endif
                onConfirm()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        #if os(iOS)
                        .font(.system(size: 11.5, weight: .bold))
                        #else
                        .font(.system(size: 10, weight: .bold))
                        #endif
                    Text("收入待办")
                        #if os(iOS)
                        .font(.system(size: 13, weight: .semibold))
                        #else
                        .font(.system(size: 11.5, weight: .semibold))
                        #endif
                }
                .foregroundStyle(confirmGreen)
                #if os(iOS)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                #else
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                #endif
                .background(confirmGreen.opacity(colorScheme == .dark ? 0.16 : 0.11), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("today.todos.confirm.\(item.id)")

            if canDispatch {
                Button {
                    #if os(iOS)
                    TodayHaptics.impact(.medium)
                    #endif
                    onDispatch()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            #if os(iOS)
                            .font(.system(size: 11.5, weight: .semibold))
                            #else
                            .font(.system(size: 10, weight: .semibold))
                            #endif
                        Text("让 MoMo 做")
                            #if os(iOS)
                            .font(.system(size: 13, weight: .semibold))
                            #else
                            .font(.system(size: 11.5, weight: .semibold))
                            #endif
                    }
                    .foregroundStyle(MoMoPalette.canvas)
                    #if os(iOS)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    #else
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    #endif
                    .background(MoMoPalette.ink, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("today.todos.delegate.\(item.id)")
            }

            Spacer(minLength: 4)

            Button {
                #if os(iOS)
                TodayHaptics.impact(.light)
                #endif
                onDismiss()
            } label: {
                Text("忽略")
                    #if os(iOS)
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    #else
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    #endif
                    .foregroundStyle(MoMoPalette.muted)
                    .background(MoMoPalette.hoverFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("today.todos.dismiss.\(item.id)")
        }
    }

    private var confirmedExpandedBar: some View {
        HStack(spacing: 8) {
            if canDispatch {
                Button {
                    #if os(iOS)
                    TodayHaptics.impact(.medium)
                    #endif
                    isExpanded = false
                    onDispatch()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            #if os(iOS)
                            .font(.system(size: 12, weight: .semibold))
                            #else
                            .font(.system(size: 10.5, weight: .semibold))
                            #endif
                        Text("让 MoMo 帮我做")
                            #if os(iOS)
                            .font(.system(size: 13, weight: .semibold))
                            #else
                            .font(.system(size: 11.5, weight: .semibold))
                            #endif
                    }
                    .foregroundStyle(MoMoPalette.canvas)
                    #if os(iOS)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 7)
                    #else
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    #endif
                    .background(MoMoPalette.ink, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)

            if isEditable {
                Button {
                    #if os(iOS)
                    TodayHaptics.impact(.light)
                    #endif
                    onDismiss()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .medium))
                        Text("移除")
                            #if os(iOS)
                            .font(.system(size: 12.5, weight: .medium))
                            #else
                            .font(.system(size: 11.5, weight: .medium))
                            #endif
                    }
                    .foregroundStyle(dismissCoral)
                    #if os(iOS)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    #else
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    #endif
                    .background(dismissCoral.opacity(colorScheme == .dark ? 0.14 : 0.09), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
