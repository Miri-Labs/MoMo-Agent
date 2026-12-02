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
        narrativeMarkdown != nil || !store.items.isEmpty || store.isGenerating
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

                // 2. Interactive Action Cards (only on latest edition when present)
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

                // 3. "与你关心有关" Dayflow-grade Magazine Reading Spread
                // On historical issues that predate interest reading, omit cleanly when empty.
                let showReadingSection = !store.items.isEmpty || store.isGenerating || isTodayEdition
                if showReadingSection {
                    InterestReadingSectionView(
                        store: store,
                        showsRefreshWhenEmpty: isTodayEdition,
                        showsTopDivider: narrativeMarkdown != nil || !visibleActionCards.isEmpty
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
