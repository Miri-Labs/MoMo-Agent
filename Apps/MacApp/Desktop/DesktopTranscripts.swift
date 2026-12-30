import AppKit
import SwiftUI
import MoMoAgentClient
import MoMoContracts

extension ContextSourceWindow {
    func displayTimeZone(fallback: TimeZone = .current) -> TimeZone {
        guard dateEvidence != "timezone_unknown", let timezoneOffset,
              let zone = TimeZone(secondsFromGMT: timezoneOffset) else { return fallback }
        return zone
    }
}

struct DesktopTranscriptWindow: Identifiable, Equatable, Sendable {
    let source: ContextSource
    let window: ContextSourceWindow
    let logicalDayKey: String
    let displayPreview: String
    let summaryTitle: String?
    let summaryLead: String
    let searchText: String
    let startTimeLabel: String
    let endTimeLabel: String?
    let durationLabel: String
    let rangeTimeLabel: String
    let datedTimeLabel: String
    var id: String { window.id }
    var recordedAt: Double? { window.recordedAt ?? source.recordedAt }
    var endAt: Double? { window.endAt ?? recordedAt }
    var summary: String? { window.summary }
    var preview: String? { window.preview ?? source.preview }
}

struct DesktopTranscriptSnapshot: Equatable, Sendable {
    let version: UInt64
    let ordered: [DesktopTranscriptWindow]
    let windowsByDayKey: [String: [DesktopTranscriptWindow]]
    let windowByID: [String: DesktopTranscriptWindow]
    let sourceByIDRevision: [String: ContextSource]
    let earliestLogicalDay: Date?
    let latestRecordedAt: Double?

    static let empty = DesktopTranscriptSnapshot(
        version: 0,
        ordered: [],
        windowsByDayKey: [:],
        windowByID: [:],
        sourceByIDRevision: [:],
        earliestLogicalDay: nil,
        latestRecordedAt: nil
    )

    nonisolated static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    private nonisolated static let clockFormat = Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)

    nonisolated static func build(sources: [ContextSource], dayStartHour: Int, version: UInt64, calendar: Calendar = .current) -> DesktopTranscriptSnapshot {
        guard !sources.isEmpty else {
            return DesktopTranscriptSnapshot(
                version: version,
                ordered: [],
                windowsByDayKey: [:],
                windowByID: [:],
                sourceByIDRevision: [:],
                earliestLogicalDay: nil,
                latestRecordedAt: nil
            )
        }
        let locale = AppLanguage.current.locale

        var sourceByIDRevision: [String: ContextSource] = [:]
        sourceByIDRevision.reserveCapacity(sources.count)

        var rawItems: [(source: ContextSource, window: ContextSourceWindow)] = []
        rawItems.reserveCapacity(sources.count * 2)

        for source in sources {
            sourceByIDRevision["\(source.id)|\(source.revision)"] = source
            if let windows = source.windows {
                // Distinguish explicit empty `windows: []` (all-hallucination source) from legacy `nil`.
                for w in windows {
                    rawItems.append((source, w))
                }
            } else {
                let fallback = ContextSourceWindow(
                    id: source.id,
                    sourceId: source.id,
                    sourceRevision: source.revision,
                    recordedAt: source.recordedAt,
                    endAt: source.recordedAt,
                    offset: 0,
                    end: source.totalCharacters,
                    totalCharacters: source.totalCharacters,
                    summary: source.summary,
                    preview: source.preview
                )
                rawItems.append((source, fallback))
            }
        }

        rawItems.sort { ($0.window.recordedAt ?? $0.source.recordedAt ?? 0) < ($1.window.recordedAt ?? $1.source.recordedAt ?? 0) }

        var ordered: [DesktopTranscriptWindow] = []
        ordered.reserveCapacity(rawItems.count)
        var windowsByDayKey: [String: [DesktopTranscriptWindow]] = [:]
        var windowByID: [String: DesktopTranscriptWindow] = [:]
        windowByID.reserveCapacity(rawItems.count)
        var earliestDay: Date?

        let unknownLabel = String(localized: "时间不详")

        for pair in rawItems {
            let timestamp = pair.window.recordedAt ?? pair.source.recordedAt
            let endTimestamp = pair.window.endAt ?? timestamp
            let dayKeyValue: String
            let startLabel: String
            let endLabel: String?
            let durationLabel: String
            let rangeLabel: String
            let datedLabel: String

            if let ts = timestamp {
                let startDate = Date(timeIntervalSince1970: ts)
                let endDate = Date(timeIntervalSince1970: endTimestamp ?? ts)
                var sourceCalendar = Calendar(identifier: .gregorian)
                sourceCalendar.timeZone = pair.window.displayTimeZone(fallback: calendar.timeZone)
                let naturalKey = Self.dayKey(for: startDate, calendar: sourceCalendar)
                let components = naturalKey.split(separator: "-").compactMap { Int($0) }
                let logicalStart = components.count == 3
                    ? calendar.date(from: DateComponents(year: components[0], month: components[1], day: components[2])) ?? calendar.startOfDay(for: startDate)
                    : calendar.startOfDay(for: startDate)
                if let currentEarliest = earliestDay {
                    if logicalStart < currentEarliest { earliestDay = logicalStart }
                } else {
                    earliestDay = logicalStart
                }
                dayKeyValue = naturalKey
                var clock = Self.clockFormat
                clock.timeZone = sourceCalendar.timeZone
                let sText = startDate.formatted(clock)
                let eText = endDate.formatted(clock)
                let rText = sText == eText ? sText : "\(sText)–\(eText)"
                startLabel = sText
                let spanSec = max(0, (endTimestamp ?? ts) - ts)
                endLabel = TimelineSpineFormatting.spanEndClock(startClock: sText, endClock: eText, elapsed: spanSec)
                rangeLabel = rText
                durationLabel = spanSec >= 60 ? TimelineSpineFormatting.compactDuration(spanSec) : ""
                let dayPrefix = logicalStart.formatted(.dateTime.locale(locale).month().day())
                datedLabel = "\(dayPrefix) \(sText)"
            } else {
                dayKeyValue = ""
                startLabel = unknownLabel
                endLabel = nil
                durationLabel = ""
                rangeLabel = unknownLabel
                datedLabel = unknownLabel
            }

            let rawSummary = pair.window.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptySummary = (rawSummary?.isEmpty == false) ? rawSummary : nil
            let rawPreview = pair.window.preview ?? pair.source.preview
            let parsedDigest = nonEmptySummary.map { MarkdownDocument.summaryDigest($0) }
            let previewText = nonEmptySummary.map { MarkdownDocument.plainTextPreview($0) } ?? rawPreview ?? ""
            let resolvedTitle = parsedDigest?.title
            let resolvedLead = parsedDigest.map(\.lead) ?? rawPreview ?? ""
            let searchable = (nonEmptySummary ?? rawPreview ?? "").lowercased()

            let item = DesktopTranscriptWindow(
                source: pair.source,
                window: pair.window,
                logicalDayKey: dayKeyValue,
                displayPreview: previewText,
                summaryTitle: resolvedTitle,
                summaryLead: resolvedLead,
                searchText: searchable,
                startTimeLabel: startLabel,
                endTimeLabel: endLabel,
                durationLabel: durationLabel,
                rangeTimeLabel: rangeLabel,
                datedTimeLabel: datedLabel
            )
            ordered.append(item)
            windowByID[item.id] = item
            if !dayKeyValue.isEmpty {
                windowsByDayKey[dayKeyValue, default: []].append(item)
            }
        }

        return DesktopTranscriptSnapshot(
            version: version,
            ordered: ordered,
            windowsByDayKey: windowsByDayKey,
            windowByID: windowByID,
            sourceByIDRevision: sourceByIDRevision,
            earliestLogicalDay: earliestDay,
            latestRecordedAt: ordered.last?.recordedAt
        )
    }
}

struct DesktopSources: View {
    @Bindable var model: DesktopModel
    var isActive: Bool = true
    var resetToken: UInt64 = 0
    @Binding var detailOpen: Bool
    @Binding var inspectorWidth: CGFloat
    @State private var day = Calendar.current.startOfDay(for: Date())
    @State private var selectedID: String?
    @State private var query = ""
    @State private var searchMatches: [RecordingSearchMatch]?
    @Environment(\.openURL) private var openURL
    @State private var searching = false
    @State private var choosingDate = false
    @State private var choosingMastheadDate = false
    @State private var selectedIllustrationID: String?
    @State private var selectedIllustrationMode: LifeIllustrationDisplayMode = .stickers
    @State private var illustrationError: String?
    @State private var expandedDays: [String: Bool] = [:]
    @State private var selectedSpanID: String?
    @State private var revealWindowID: String?
    @State private var sunClockTick = 0
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    private let calendar = Calendar.current
    private let defaultLocalOffset = TimeZone.current.secondsFromGMT()

    private var selectedDayKey: String { DesktopTranscriptSnapshot.dayKey(for: day, calendar: calendar) }

    /// Fast integer hour check without per-row TimeZone/Calendar allocations on the main thread.
    private func isEarly(_ item: DesktopTranscriptWindow) -> Bool {
        let limitHour = model.dayStartHour
        guard limitHour > 0, let timestamp = item.recordedAt else { return false }
        let offset = (item.window.dateEvidence != "timezone_unknown" ? item.window.timezoneOffset : nil) ?? defaultLocalOffset
        let localSec = Int(floor(timestamp)) + offset
        let secOfDay = ((localSec % 86_400) + 86_400) % 86_400
        return (secOfDay / 3600) < limitHour
    }

    private func logicalDay(for date: Date) -> Date {
        calendar.startOfDay(for: date)
    }

    private var logicalToday: Date {
        logicalDay(for: Date())
    }

    private var snapshot: DesktopTranscriptSnapshot {
        model.transcriptSnapshot
    }

    private var visible: [DesktopTranscriptWindow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !trimmed.isEmpty {
            return snapshot.ordered.filter { $0.searchText.contains(trimmed) }
        }
        let key = DesktopTranscriptSnapshot.dayKey(for: day, calendar: calendar)
        return snapshot.windowsByDayKey[key] ?? []
    }

    private var selected: DesktopTranscriptWindow? {
        guard let selectedID else { return nil }
        return snapshot.windowByID[selectedID]
    }

    private var defaultDetailWindow: DesktopTranscriptWindow? {
        let currentVisible = visible
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return currentVisible.first
        }
        let daytime = currentVisible.filter { !isEarly($0) }
        let expanded = expandedDays[selectedDayKey] ?? TranscriptReadingBoundary.initiallyExpanded(
            hasDaytime: !daytime.isEmpty,
            isToday: calendar.isDate(day, inSameDayAs: logicalToday),
            hour: model.dayStartHour
        )
        return expanded ? currentVisible.first : (daytime.first ?? currentVisible.first)
    }

    private var illustrations: [LifeIllustration] {
        model.lifeIllustrations.readyItems
    }

    private var selectedIllustration: LifeIllustration? {
        guard let selectedIllustrationID else { return nil }
        return illustrations.first { $0.id == selectedIllustrationID }
    }

    private var dayIllustrations: [LifeIllustration] {
        model.lifeIllustrations.readyItems(forDay: selectedDayKey)
    }

    private func overlaps(_ window: DesktopTranscriptWindow, illustration: LifeIllustration) -> Bool {
        guard let start = window.recordedAt else { return false }
        let end = window.endAt ?? start
        return start < illustration.windowEnd && (end > illustration.windowStart || start >= illustration.windowStart)
    }

    private var earliest: Date {
        min(
            snapshot.earliestLogicalDay ?? calendar.startOfDay(for: day),
            logicalToday
        )
    }

    private var latestSelectableDay: Date {
        let key = snapshot.windowsByDayKey.keys.max() ?? ""
        let parts = key.split(separator: "-").compactMap { Int($0) }
        let latest = parts.count == 3 ? calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) : nil
        return max(logicalToday, latest ?? logicalToday)
    }

    var body: some View {
        let activeDetailWindow = selected ?? defaultDetailWindow
        let activeWindowID = detailOpen ? activeDetailWindow?.id : nil

        Group {
            if let illustration = selectedIllustration {
                LifeIllustrationJourneyMapView(
                    store: model.lifeIllustrations,
                    initialID: illustration.id,
                    referenceDay: selectedDayKey,
                    initialMode: selectedIllustrationMode,
                    close: closeIllustration,
                    showSource: { showSource(for: $0) }
                )
                .id(selectedDayKey)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sandInsetStage(cornerRadius: 16, fill: MoMoPalette.pane)
            } else {
                HStack(spacing: 0) {
                    timeline(activeWindowID: activeWindowID)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .sandInsetStage(cornerRadius: 16, fill: MoMoPalette.pane)

                    DesktopRightInspectorContainer(isOpen: $detailOpen, width: $inspectorWidth) {
                        if let activeWindow = activeDetailWindow {
                            DesktopSourceReader(
                                model: model,
                                source: activeWindow.source,
                                window: activeWindow.window,
                                initialSpanID: selectedSpanID,
                                close: {
                                    withAnimation(reducedMotion ? nil : DesktopRightInspectorContainer<EmptyView>.toggleAnimation) {
                                        detailOpen = false
                                    }
                                }
                            )
                            .id(activeWindow.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            VStack(spacing: 10) {
                                HStack {
                                    Text("转录详情")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(MoMoPalette.ink)
                                    Spacer()
                                    Button {
                                        withAnimation(reducedMotion ? nil : DesktopRightInspectorContainer<EmptyView>.toggleAnimation) {
                                            detailOpen = false
                                        }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(MoMoPalette.muted)
                                            .frame(width: 26, height: 26)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.leading, 16)
                                .padding(.trailing, 10)
                                .frame(height: 44)
                                .overlay(alignment: .bottom) {
                                    Rectangle().fill(MoMoPalette.borderSubtle).frame(height: 0.5)
                                }

                                Spacer()
                                Text("选择左侧任意转录片段查看原文")
                                    .font(.system(size: 13))
                                    .foregroundStyle(MoMoPalette.muted)
                                Spacer()
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            }
        }
        .task(id: "\(selectedDayKey)|\(dayIllustrations.map(\.id).joined(separator: ","))") {
            guard selectedIllustrationID == nil,
                  dayIllustrations.contains(where: { $0.coordinate != nil }) else { return }
            await JourneyRoadRouteCache.shared.prewarm(items: dayIllustrations)
        }
        .onChange(of: resetToken) {
            if selectedIllustrationID != nil {
                selectedIllustrationID = nil
            } else if detailOpen {
                withAnimation(reducedMotion ? nil : DesktopRightInspectorContainer<EmptyView>.toggleAnimation) {
                    detailOpen = false
                }
            }
        }
        .task(id: isActive) {
            guard isActive else { return }
            await model.loadContextIfStale(maxAge: 10)
        }
        .onChange(of: model.dayStartHour) {
            expandedDays.removeAll()
            expandedDays[selectedDayKey] = TranscriptReadingBoundary.initiallyExpanded(
                hasDaytime: visible.contains { !isEarly($0) }, isToday: calendar.isDate(day, inSameDayAs: logicalToday),
                hour: model.dayStartHour)
        }
        .onChange(of: snapshot.version) {
            if selectedID != nil && selected == nil { selectedID = nil }
        }
        .onChange(of: model.lifeIllustrations.readyItems) {
            if selectedIllustrationID != nil && selectedIllustration == nil { closeIllustration() }
        }
        .alert("生活插画", isPresented: Binding(
            get: { illustrationError != nil },
            set: { if !$0 { illustrationError = nil } }
        )) {
            Button("好", role: .cancel) { illustrationError = nil }
        } message: {
            Text(illustrationError ?? "")
        }
    }

    static func buildTimelineEntries(
        currentVisible: [DesktopTranscriptWindow],
        early: [DesktopTranscriptWindow],
        daytime: [DesktopTranscriptWindow],
        expanded: Bool,
        activeWindowID: String?,
        dayContext: TimelineDayContext?,
        query: String,
        dayStartHour: Int,
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> [MacTranscriptListEntry] {
        var entries: [MacTranscriptListEntry] = []
        let isSearching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !isSearching && !early.isEmpty {
            entries.append(.earlyHeader(
                count: early.count,
                rangeText: "00:00–" + TranscriptReadingBoundary.label(for: dayStartHour),
                isExpanded: expanded
            ))
        }
        let windows = isSearching || expanded ? currentVisible : daytime

        func makeWindowEntry(_ item: DesktopTranscriptWindow) -> MacTranscriptListEntry {
            let headline: String
            let bodyText: String
            if let title = item.summaryTitle, !title.isEmpty {
                headline = title
                bodyText = item.summaryLead
            } else if !item.summaryLead.isEmpty {
                let split = MacTranscriptListEntry.splitDigest(item.summaryLead)
                headline = split.headline
                bodyText = split.excerpt
            } else {
                let split = MacTranscriptListEntry.splitDigest(item.displayPreview)
                headline = split.headline
                bodyText = split.excerpt
            }
            return .window(
                item: item,
                timeLabel: isSearching ? item.datedTimeLabel : item.startTimeLabel,
                endTimeLabel: isSearching ? nil : item.endTimeLabel,
                headline: headline,
                excerpt: bodyText,
                isSelected: activeWindowID == item.id,
                durationLabel: isSearching ? "" : item.durationLabel
            )
        }

        if isSearching {
            entries.reserveCapacity(entries.count + windows.count)
            for item in windows {
                entries.append(makeWindowEntry(item))
            }
            return entries
        }

        func formatClock(_ date: Date, offset: Int) -> String {
            var fmt = Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
            fmt.timeZone = TimeZone(secondsFromGMT: offset) ?? calendar.timeZone
            return date.formatted(fmt)
        }

        func formatCompactMinutes(_ mins: Int) -> String {
            guard mins > 0 else { return "" }
            return mins < 60 ? "\(mins)m" : (mins % 60 == 0 ? "\(mins / 60)h" : String(format: "%dh%02dm", mins / 60, mins % 60))
        }

        let workouts = (dayContext?.exercise?.workouts ?? []).sorted(by: DayWorkoutItem.chronologicalOrder)
        let hasExercise = (dayContext?.exercise?.totalMinutes ?? 0) > 0 || !workouts.isEmpty
        let hasTimelineContent = !currentVisible.isEmpty || hasExercise || dayContext?.weather != nil
        let sunEvents = hasTimelineContent ? (dayContext?.sun?.occurredEvents(by: now) ?? []) : []

        var timed: [(timestamp: Double, priority: Int, order: Int, entry: MacTranscriptListEntry)] = []
        timed.reserveCapacity(windows.count + workouts.count + sunEvents.count)

        for (idx, event) in sunEvents.enumerated() {
            let offset = dayContext?.sun?.timezoneOffsetSeconds
                ?? calendar.timeZone.secondsFromGMT(for: event.timestamp)
            timed.append((
                timestamp: event.timestamp.timeIntervalSince1970,
                priority: 0,
                order: idx,
                entry: .ambient(
                    id: "ambient|\(event.kind.rawValue)|\(Int(event.timestamp.timeIntervalSince1970))",
                    timeLabel: formatClock(event.timestamp, offset: offset),
                    symbolName: event.kind.symbolName,
                    tone: event.kind == .sunrise ? .amber : .orange,
                    title: event.kind.displayTitle,
                    trailingLabel: ""
                )
            ))
        }

        for (idx, workout) in workouts.enumerated() {
            let workoutOffset = workout.timezoneOffsetSeconds
                ?? calendar.timeZone.secondsFromGMT(for: workout.startAt)
            timed.append((
                timestamp: workout.startAt.timeIntervalSince1970,
                priority: 1,
                order: idx,
                entry: .ambient(
                    id: "ambient|workout|\(Int(workout.startAt.timeIntervalSince1970))|\(idx)",
                    timeLabel: formatClock(workout.startAt, offset: workoutOffset),
                    symbolName: workout.symbolName,
                    tone: .green,
                    title: workout.displayTitle,
                    trailingLabel: formatCompactMinutes(workout.durationMinutes)
                )
            ))
        }

        for (idx, item) in windows.enumerated() {
            timed.append((
                timestamp: item.recordedAt ?? 0,
                priority: 2,
                order: idx,
                entry: makeWindowEntry(item)
            ))
        }

        timed.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.order < rhs.order
        }

        entries.reserveCapacity(entries.count + timed.count + 1)
        for item in timed {
            entries.append(item.entry)
        }

        if let exercise = dayContext?.exercise, exercise.workouts.isEmpty, exercise.totalMinutes > 0 {
            let mins = exercise.totalMinutes
            entries.append(.ambient(
                id: "ambient|exercise|\(mins)",
                timeLabel: String(localized: "全天"),
                symbolName: "figure.run",
                tone: .green,
                title: String(localized: "锻炼"),
                trailingLabel: formatCompactMinutes(mins)
            ))
        }

        return entries
    }

    private func desktopMonthWeekday(_ date: Date) -> String {
        let locale = AppLanguage.current.locale
        let m = date.formatted(.dateTime.locale(locale).month(.abbreviated))
        let w = date.formatted(.dateTime.locale(locale).weekday(.abbreviated))
        return "\(m) · \(w)"
    }

    private func timeline(activeWindowID: String?) -> some View {
        let currentVisible = visible
        let early = currentVisible.filter(isEarly)
        let daytime = currentVisible.filter { !isEarly($0) }
        let hasDaytime = !daytime.isEmpty
        let expanded = expandedDays[selectedDayKey] ?? TranscriptReadingBoundary.initiallyExpanded(
            hasDaytime: hasDaytime,
            isToday: calendar.isDate(day, inSameDayAs: logicalToday),
            hour: model.dayStartHour
        )
        let currentDayContext = query.isEmpty ? model.resolvedDayContext(forDayKey: selectedDayKey) : nil
        let _ = sunClockTick
        let now = Date()
        let renderedSunCount = currentDayContext?.sun?.occurredEvents(by: now).count ?? 0
        let entries = Self.buildTimelineEntries(
            currentVisible: currentVisible,
            early: early,
            daytime: daytime,
            expanded: expanded,
            activeWindowID: activeWindowID,
            dayContext: currentDayContext,
            query: query,
            dayStartHour: model.dayStartHour,
            calendar: calendar,
            now: now
        )
        let currentDayIllustrations = (!searching && query.isEmpty) ? dayIllustrations : []

        return VStack(spacing: 0) {
            // Grok Bot (`sand`) unified 44pt stage header bar
            ZStack {
                DesktopWindowDragRegion()
                HStack(spacing: 10) {
                    HStack(spacing: 7) {
                        Text("转录")
                            .font(.system(size: 15, weight: .medium))
                            .tracking(-0.1)
                            .foregroundStyle(MoMoPalette.ink)
                            .accessibilityAddTraits(.isHeader)
                        if !currentVisible.isEmpty {
                            Text("\(currentVisible.count)")
                                .font(.system(size: 11.5, weight: .regular).monospacedDigit())
                                .foregroundStyle(MoMoPalette.muted)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 1.5)
                                .background(MoMoPalette.ink.opacity(0.055), in: Capsule())
                        }
                    }

                    Spacer(minLength: 12)

                    if searching {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(MoMoPalette.muted)
                            TextField("搜索转录原文…", text: $query)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .frame(width: 190)
                                .accessibilityIdentifier("desktop.transcripts.search")
                            if !query.isEmpty {
                                Button {
                                    query = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(MoMoPalette.muted)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .momoElevatedCard(cornerRadius: 999, isFocused: true, shadowStrength: 0.45)
                    }

                    dateBar

                    TranscriptIconActionButton(
                        symbol: "arrow.clockwise",
                        isActive: false,
                        disabled: model.contextLoading,
                        helpText: "刷新转录",
                        accessibilityLabel: "刷新",
                        accessibilityID: "desktop.transcripts.refresh"
                    ) {
                        Task { await model.loadContext() }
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

            if let error = model.memoryError {
                HStack(spacing: 8) {
                    Text(error).phoneText(.caption).foregroundStyle(MoMoPalette.failure)
                    Spacer()
                    Button("重试") { Task { await model.loadContext() } }
                        .font(.caption)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 8)
                .frame(maxWidth: 720)
            }

            if query.isEmpty {
                TimelineEditorialMastheadView(
                    dayNumber: calendar.component(.day, from: day),
                    monthWeekdayText: desktopMonthWeekday(day),
                    isToday: calendar.isDate(day, inSameDayAs: logicalToday),
                    accessibilityDayLabel: dayTitle(day),
                    weather: currentDayContext?.weather,
                    datePickerAccessibilityID: "desktop.transcripts.masthead.datePicker",
                    onPickDate: { choosingMastheadDate = true }
                )
                .popover(isPresented: $choosingMastheadDate, arrowEdge: .bottom) {
                    VStack(spacing: 14) {
                        DatePicker("选择日期", selection: $day, in: earliest...latestSelectableDay, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                        HStack {
                            Button("今天") { day = logicalToday; query = ""; choosingMastheadDate = false }
                            Spacer()
                            Button("完成") { query = ""; choosingMastheadDate = false }
                        }
                    }
                    .padding(20)
                    .frame(width: 300)
                }
                .padding(.horizontal, 28)
                .padding(.top, 10)
                .frame(maxWidth: 720, alignment: .leading)
            }

            if !currentDayIllustrations.isEmpty {
                LifeIllustrationStripView(
                    items: currentDayIllustrations,
                    store: model.lifeIllustrations,
                    horizontalMargin: 28,
                    open: {
                        selectedIllustrationMode = .stickers
                        selectedIllustrationID = $0.id
                    },
                    openMap: {
                        selectedIllustrationMode = .map
                        selectedIllustrationID = $0.id
                    },
                    showSource: { showSource(for: $0) },
                    failure: { illustrationError = $0 }
                )
                .frame(maxWidth: 720)
                .padding(.bottom, 4)
            }

            if !query.isEmpty, let searchMatches {
                if searchMatches.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    List(searchMatches) { hit in
                        Button {
                            if let url = hit.citationURL { openURL(url) }
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    if let time = hit.recordedAt { Text(Date(timeIntervalSince1970: time), format: .dateTime.month().day().hour().minute()) }
                                    if let name = hit.speaker { Text(name) }
                                }.font(.caption).foregroundStyle(.secondary)
                                Text(hit.text).lineLimit(3)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            } else if currentVisible.isEmpty || (!hasDaytime && !expanded && query.isEmpty) {
                GeometryReader { proxy in
                    ScrollView {
                        VStack(spacing: 14) {
                            if let first = entries.first, case let .earlyHeader(count, rangeText, isExp) = first {
                                Button {
                                    expandedDays[selectedDayKey] = !isExp
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: isExp ? "chevron.down" : "chevron.right")
                                            .font(.system(size: 10, weight: .semibold))
                                        Text("凌晨记录 · \(count) 段")
                                        Spacer()
                                        Text(rangeText).monospacedDigit()
                                    }
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(MoMoPalette.muted)
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .momoElevatedCard(cornerRadius: 10, shadowStrength: 0.35)
                                }
                                .buttonStyle(.plain)
                                .frame(maxWidth: 680)
                                .padding(.horizontal, 24)
                                .padding(.top, 16)
                            }

                            if query.isEmpty {
                                let ambientOnly = entries.compactMap { entry -> (id: String, timeLabel: String, symbolName: String, tone: MacTranscriptAmbientTone, title: String, trailingLabel: String)? in
                                    guard case let .ambient(id, timeLabel, symbolName, tone, title, trailingLabel) = entry else { return nil }
                                    return (id, timeLabel, symbolName, tone, title, trailingLabel)
                                }
                                if !ambientOnly.isEmpty {
                                    VStack(alignment: .leading, spacing: 0) {
                                        ForEach(Array(ambientOnly.enumerated()), id: \.element.id) { idx, item in
                                            TimelineAmbientSpineRow(
                                                timeLabel: item.timeLabel,
                                                symbolName: item.symbolName,
                                                symbolColor: item.tone.swiftUIColor,
                                                title: item.title,
                                                trailingLabel: item.trailingLabel.isEmpty ? nil : item.trailingLabel,
                                                connected: idx < ambientOnly.count - 1,
                                                continuesFromPrevious: idx > 0,
                                                canvasColor: MoMoPalette.canvas,
                                                accessibilityID: "desktop.\(item.id)"
                                            )
                                        }
                                    }
                                    .padding(.horizontal, 28)
                                    .frame(maxWidth: 720, alignment: .leading)
                                }
                            }

                            Spacer(minLength: 24)
                            if model.contextLoading && currentVisible.isEmpty {
                                ProgressView("正在读取记录")
                            } else {
                                Image(systemName: "waveform")
                                    .font(.system(size: 26, weight: .light))
                                    .foregroundStyle(MoMoPalette.tertiaryInk)
                                Text(query.isEmpty
                                     ? (!early.isEmpty ? "当天 \(TranscriptReadingBoundary.label(for: model.dayStartHour)) 后暂无记录" : "这一天还没有转录")
                                     : "没有匹配的转录")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(MoMoPalette.ink)
                                Text(query.isEmpty ? "手机与手腕同步的录音片段会按时间线陈列在这里。" : "试试换个关键词搜索摘要与片段。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(MoMoPalette.muted)
                                if query.isEmpty, snapshot.latestRecordedAt != nil,
                                   snapshot.ordered.last?.logicalDayKey != selectedDayKey {
                                    Button("跳转到最近有记录的一天") {
                                        if let key = snapshot.ordered.last?.logicalDayKey { selectSourceDay(key) }
                                    }
                                    .buttonStyle(MoMoPressableButtonStyle(scale: 0.97))
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(MoMoPalette.ink)
                                    .padding(.horizontal, 14)
                                    .frame(height: 32)
                                    .momoElevatedCard(cornerRadius: 999, shadowStrength: 0.55)
                                    .padding(.top, 4)
                                }
                            }
                            Spacer(minLength: 48)
                        }
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Native AppKit 120fps NSTableView timeline: zero SwiftUI scroll state feedback, instant 500+ row search.
                MacTranscriptTimelineListView(
                    entries: entries,
                    revealWindowID: revealWindowID,
                    onConsumedReveal: {
                        if revealWindowID != nil {
                            revealWindowID = nil
                        }
                    },
                    onToggleEarly: {
                        expandedDays[selectedDayKey] = !expanded
                    },
                    onSelectWindow: { item in
                        closeIllustration()
                        selectedSpanID = nil
                        if !query.isEmpty {
                            selectSourceDay(item.logicalDayKey)
                            expandedDays[item.logicalDayKey] = true
                        }
                        selectedID = item.id
                        withAnimation(reducedMotion ? nil : DesktopRightInspectorContainer<EmptyView>.toggleAnimation) {
                            detailOpen = true
                        }
                    }
                )
                .momoScrollEdgeFade(top: 10, surface: MoMoPalette.pane)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: query) {
            searchMatches = nil
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let hits = try await model.searchRecordings(term)
                try Task.checkCancellation()
                searchMatches = hits
            } catch { /* Local summary search remains available on older or disconnected hosts. */ }
        }
        .onChange(of: currentVisible.isEmpty, initial: true) { _, empty in
            if !empty, expandedDays[selectedDayKey] == nil { expandedDays[selectedDayKey] = expanded }
        }
        .observeSunTransitions(sun: currentDayContext?.sun, renderedCount: renderedSunCount) {
            sunClockTick &+= 1
        }
    }

    private func closeIllustration() {
        selectedIllustrationID = nil
    }

    private func selectSourceDay(_ key: String) {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        if parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) { day = date }
    }

    private func showSource(for illustration: LifeIllustration) {
        let referenceKey = illustration.belongs(to: selectedDayKey) ? selectedDayKey : illustration.primaryDay
        let anchor = illustration.transcriptAnchor(on: referenceKey)
        let key = anchor?.day ?? referenceKey
        guard let source = snapshot.ordered.first(where: {
            $0.logicalDayKey == key && illustration.sourceIds.contains($0.source.id)
                && overlaps($0, illustration: illustration)
                && (anchor == nil || (($0.recordedAt ?? 0) <= anchor!.recordedAt && ($0.endAt ?? 0) >= anchor!.recordedAt))
        }) else {
            illustrationError = String(localized: "原始转录尚未同步。")
            return
        }
        closeIllustration()
        query = ""; searching = false
        selectSourceDay(key)
        expandedDays[key] = true
        selectedSpanID = anchor?.spanId
        selectedID = source.id
        revealWindowID = source.id
        withAnimation(reducedMotion ? nil : DesktopRightInspectorContainer<EmptyView>.toggleAnimation) {
            detailOpen = true
        }
    }

    private var dateBar: some View {
        let canPrev = day > earliest && query.isEmpty
        let canNext = day < latestSelectableDay && query.isEmpty
        return HStack(spacing: 6) {
            HStack(spacing: 1) {
                TranscriptStepButton(symbol: "chevron.left", enabled: canPrev, label: "前一天") {
                    moveDay(-1)
                }

                TranscriptDateLabelButton(
                    title: query.isEmpty ? dayTitle(day) : String(localized: "全部日期"),
                    action: { choosingDate = true }
                )
                .popover(isPresented: $choosingDate) {
                    VStack(spacing: 14) {
                        DatePicker("选择日期", selection: $day, in: earliest...latestSelectableDay, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                        HStack {
                            Button("今天") { day = logicalToday; query = ""; choosingDate = false }
                            Spacer()
                            Button("完成") { query = ""; choosingDate = false }
                        }
                    }
                    .padding(20)
                    .frame(width: 300)
                }

                TranscriptStepButton(symbol: "chevron.right", enabled: canNext, label: "后一天") {
                    moveDay(1)
                }
            }
            .padding(2)
            .momoElevatedCard(cornerRadius: 999, shadowStrength: 0.45)

            TranscriptIconActionButton(
                symbol: searching ? "xmark" : "magnifyingglass",
                isActive: searching,
                disabled: false,
                helpText: searching ? "关闭搜索" : "搜索转录",
                accessibilityLabel: searching ? "关闭搜索" : "搜索转录",
                accessibilityID: nil
            ) {
                searching.toggle()
                if !searching {
                    query = ""
                    if detailOpen, let selectedID {
                        revealWindowID = selectedID
                    }
                }
            }
        }
        .foregroundStyle(MoMoPalette.ink)
    }

    private func moveDay(_ value: Int) {
        if let next = calendar.date(byAdding: .day, value: value, to: day) { day = next }
    }

    private func dayTitle(_ date: Date) -> String {
        let monthDay = date.formatted(.dateTime.locale(AppLanguage.current.locale).month().day())
        let today = logicalToday
        if calendar.isDate(date, inSameDayAs: today) { return String(localized: "今天 · \(monthDay)") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return String(localized: "昨天 · \(monthDay)")
        }
        if calendar.isDate(date, equalTo: today, toGranularity: .year) { return monthDay }
        return date.formatted(.dateTime.locale(AppLanguage.current.locale).year().month().day())
    }
}

// MARK: - Native AppKit 120fps Grok-Style Transcript Timeline Table

enum MacTranscriptAmbientTone: Equatable {
    case amber
    case orange
    case green

    var swiftUIColor: Color {
        switch self {
        case .amber: return TimelineAccentColors.amber
        case .orange: return TimelineAccentColors.orange
        case .green: return TimelineAccentColors.green
        }
    }

    var nsColor: NSColor { NSColor(swiftUIColor) }
}

enum MacTranscriptListEntry: Equatable {
    case earlyHeader(count: Int, rangeText: String, isExpanded: Bool)
    case window(item: DesktopTranscriptWindow, timeLabel: String, endTimeLabel: String? = nil, headline: String, excerpt: String, isSelected: Bool, durationLabel: String = "")
    case ambient(id: String, timeLabel: String, symbolName: String, tone: MacTranscriptAmbientTone, title: String, trailingLabel: String)

    var id: String {
        switch self {
        case let .earlyHeader(count, _, isExpanded):
            return "early|\(count)|\(isExpanded)"
        case let .window(item, _, _, _, _, _, _):
            return item.id
        case let .ambient(id, _, _, _, _, _):
            return id
        }
    }

    var isSelectedWindow: Bool {
        if case let .window(_, _, _, _, _, isSelected, _) = self { return isSelected }
        return false
    }

    var isInteractive: Bool {
        if case .ambient = self { return false }
        return true
    }

    func hasSameStructureAndMetrics(as other: MacTranscriptListEntry) -> Bool {
        switch (self, other) {
        case let (.earlyHeader(c1, r1, e1), .earlyHeader(c2, r2, e2)):
            return c1 == c2 && r1 == r2 && e1 == e2
        case let (.window(i1, t1, et1, h1, ex1, _, d1), .window(i2, t2, et2, h2, ex2, _, d2)):
            return i1 == i2 && t1 == t2 && et1 == et2 && h1 == h2 && ex1 == ex2 && d1 == d2
        case let (.ambient(id1, t1, s1, tone1, ti1, tr1), .ambient(id2, t2, s2, tone2, ti2, tr2)):
            return id1 == id2 && t1 == t2 && s1 == s2 && tone1 == tone2 && ti1 == ti2 && tr1 == tr2
        default:
            return false
        }
    }

    static func splitDigest(_ raw: String) -> (headline: String, excerpt: String) {
        let parsed = MarkdownDocument.summaryDigest(raw)
        if let title = parsed.title, !title.isEmpty {
            return (title, parsed.lead)
        }
        let cleaned = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return (String(localized: "录音片段"), "")
        }
        let lines = cleaned
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "总结" && $0 != "主要要点" && $0 != "主要内容要点" }
        guard let first = lines.first else {
            return (String(localized: "录音片段"), "")
        }
        if lines.count >= 2 && first.count <= 32 {
            let rest = lines.dropFirst().joined(separator: " · ")
            return (first, rest)
        }
        let joined = lines.joined(separator: " ")
        if let punctIdx = joined.firstIndex(where: { "。！？；.!?;".contains($0) }) {
            let prefixLen = joined.distance(from: joined.startIndex, to: punctIdx)
            if prefixLen >= 4 && prefixLen <= 30 {
                let head = String(joined[..<punctIdx])
                let afterStart = joined.index(after: punctIdx)
                let tail = String(joined[afterStart...])
                    .replacingOccurrences(of: "主要内容要点 ", with: "")
                    .trimmingCharacters(in: .whitespaces)
                return (head, tail)
            }
        }
        return ("", joined.replacingOccurrences(of: "主要内容要点 ", with: ""))
    }
}

final class MacTranscriptNSTableView: NSTableView {
    var onPrimaryClickRow: ((Int) -> Void)?
    private var trackingAreaRef: NSTrackingArea?
    private(set) var hoveredRow: Int = -1
    var isLiveScrollingNow: Bool = false

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isLiveScrollingNow else { return }
        let pt = convert(event.locationInWindow, from: nil)
        updateHover(at: pt)
    }

    override func mouseExited(with event: NSEvent) {
        setHoveredRow(-1)
    }

    func clearHoverForLiveScroll() {
        setHoveredRow(-1)
    }

    func refreshHoverFromWindowMouse() {
        guard !isLiveScrollingNow, let window else {
            setHoveredRow(-1)
            return
        }
        let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if visibleRect.contains(pt) {
            updateHover(at: pt)
        } else {
            setHoveredRow(-1)
        }
    }

    private func updateHover(at pt: NSPoint) {
        let r = row(at: pt)
        if r >= 0 && r < numberOfRows {
            let rowRect = rect(ofRow: r)
            let maxCardW: CGFloat = min(692, max(240, bounds.width - 40))
            let sideInset = floor((bounds.width - maxCardW) * 0.5)
            let cardBand = NSRect(x: sideInset, y: rowRect.minY, width: maxCardW, height: rowRect.height)
            setHoveredRow(cardBand.contains(pt) ? r : -1)
        } else {
            setHoveredRow(-1)
        }
    }

    private func setHoveredRow(_ next: Int) {
        guard hoveredRow != next else { return }
        let prev = hoveredRow
        hoveredRow = next
        if prev >= 0, prev < numberOfRows,
           let oldCell = view(atColumn: 0, row: prev, makeIfNecessary: false) as? MacTranscriptRowCellView {
            oldCell.setHovered(false)
        }
        if next >= 0, next < numberOfRows,
           let newCell = view(atColumn: 0, row: next, makeIfNecessary: false) as? MacTranscriptRowCellView {
            newCell.setHovered(true)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let r = row(at: pt)
        guard r >= 0, r < numberOfRows else {
            super.mouseDown(with: event)
            return
        }
        onPrimaryClickRow?(r)
    }
}

final class MacTranscriptRowCellView: NSTableCellView {
    private let cardLayerView = NSView()
    private let selectionBarView = NSView()
    private let spineTopView = NSView()
    private let spineBottomView = NSView()
    private let timeBadgeLabel = NSTextField(labelWithString: "")
    private let microTickView = NSView()
    private let endTimeBadgeLabel = NSTextField(labelWithString: "")
    private let ambientIconView = NSImageView()
    private let headlineLabel = NSTextField(labelWithString: "")
    private let excerptLabel = NSTextField(labelWithString: "")
    private let durationLabel = NSTextField(labelWithString: "")
    private let actionHintLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()

    private var currentEntry: MacTranscriptListEntry?
    private var isHoveredState = false
    private(set) var isSelectedState = false
    private var continuesFromPrevious = false
    private var connectsToNext = false
    private var cachedHintSize: NSSize = .zero

    var showsSelectionIndicator: Bool {
        isSelectedState && !selectionBarView.isHidden
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = false

        spineTopView.wantsLayer = true
        addSubview(spineTopView)
        spineBottomView.wantsLayer = true
        addSubview(spineBottomView)

        cardLayerView.wantsLayer = true
        cardLayerView.layer?.cornerRadius = 12
        cardLayerView.layer?.cornerCurve = .continuous
        addSubview(cardLayerView)

        selectionBarView.wantsLayer = true
        selectionBarView.layer?.cornerRadius = 1.5
        selectionBarView.layer?.cornerCurve = .continuous
        selectionBarView.isHidden = true
        addSubview(selectionBarView)

        timeBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        timeBadgeLabel.alignment = .center
        timeBadgeLabel.lineBreakMode = .byClipping
        timeBadgeLabel.maximumNumberOfLines = 1
        addSubview(timeBadgeLabel)

        microTickView.wantsLayer = true
        microTickView.layer?.cornerRadius = 0.5
        microTickView.isHidden = true
        addSubview(microTickView)

        endTimeBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        endTimeBadgeLabel.alignment = .center
        endTimeBadgeLabel.lineBreakMode = .byClipping
        endTimeBadgeLabel.maximumNumberOfLines = 1
        endTimeBadgeLabel.isHidden = true
        addSubview(endTimeBadgeLabel)

        ambientIconView.imageScaling = .scaleProportionallyDown
        ambientIconView.isHidden = true
        addSubview(ambientIconView)

        headlineLabel.font = NSFont.systemFont(ofSize: 14.5, weight: .medium)
        headlineLabel.lineBreakMode = .byTruncatingTail
        headlineLabel.maximumNumberOfLines = 1
        addSubview(headlineLabel)

        excerptLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        excerptLabel.lineBreakMode = .byTruncatingTail
        excerptLabel.maximumNumberOfLines = 2
        excerptLabel.cell?.wraps = true
        excerptLabel.cell?.truncatesLastVisibleLine = true
        addSubview(excerptLabel)

        durationLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        durationLabel.alignment = .right
        durationLabel.lineBreakMode = .byClipping
        durationLabel.maximumNumberOfLines = 1
        addSubview(durationLabel)

        actionHintLabel.stringValue = String(localized: "查看原文")
        actionHintLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        actionHintLabel.alignment = .right
        addSubview(actionHintLabel)

        chevronView.imageScaling = .scaleProportionallyDown
        addSubview(chevronView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func configure(
        with entry: MacTranscriptListEntry,
        hovered: Bool,
        continuesFromPrevious: Bool = false,
        connectsToNext: Bool = false
    ) {
        currentEntry = entry
        isHoveredState = entry.isInteractive ? hovered : false
        self.continuesFromPrevious = continuesFromPrevious
        self.connectsToNext = connectsToNext

        switch entry {
        case let .earlyHeader(count, rangeText, isExpanded):
            isSelectedState = false
            ambientIconView.image = NSImage(systemSymbolName: "moon.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
            ambientIconView.isHidden = false
            let symbolName = isExpanded ? "chevron.down" : "chevron.right"
            chevronView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            chevronView.isHidden = false
            headlineLabel.stringValue = String(localized: "凌晨记录 · \(count) 段")
            headlineLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
            headlineLabel.isHidden = false
            timeBadgeLabel.stringValue = "00:00"
            timeBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
            microTickView.isHidden = true
            endTimeBadgeLabel.isHidden = true
            durationLabel.stringValue = rangeText
            durationLabel.isHidden = false
            excerptLabel.isHidden = true
            actionHintLabel.isHidden = true
            setAccessibilitySelected(false)
            setAccessibilityIdentifier("desktop.transcripts.early.toggle")

        case let .window(item, timeLabel, endTimeLabel, headline, excerpt, isSelected, duration):
            isSelectedState = isSelected
            ambientIconView.isHidden = true
            chevronView.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10.5, weight: isSelected ? .semibold : .medium))
            chevronView.isHidden = false
            let hasSpanEnd = (endTimeLabel?.isEmpty == false) && endTimeLabel != timeLabel
            timeBadgeLabel.stringValue = timeLabel
            timeBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: hasSpanEnd ? .medium : .regular)
            microTickView.isHidden = !hasSpanEnd
            endTimeBadgeLabel.stringValue = hasSpanEnd ? (endTimeLabel ?? "") : ""
            endTimeBadgeLabel.isHidden = !hasSpanEnd
            headlineLabel.stringValue = headline
            headlineLabel.isHidden = headline.isEmpty
            headlineLabel.font = NSFont.systemFont(ofSize: 14.5, weight: .semibold)
            excerptLabel.stringValue = excerpt
            excerptLabel.font = NSFont.systemFont(ofSize: headline.isEmpty ? 14.5 : 13.5, weight: headline.isEmpty && isSelected ? .medium : .regular)
            excerptLabel.isHidden = excerpt.isEmpty
            durationLabel.stringValue = duration
            durationLabel.isHidden = duration.isEmpty
            actionHintLabel.isHidden = false
            setAccessibilitySelected(isSelected)
            setAccessibilityIdentifier("desktop.source.\(item.id)")

        case let .ambient(id, timeLabel, symbolName, _, title, trailingLabel):
            isSelectedState = false
            ambientIconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13.5, weight: .medium))
            ambientIconView.isHidden = false
            chevronView.isHidden = true
            timeBadgeLabel.stringValue = timeLabel
            timeBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
            microTickView.isHidden = true
            endTimeBadgeLabel.isHidden = true
            headlineLabel.stringValue = title
            headlineLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
            headlineLabel.isHidden = false
            excerptLabel.isHidden = true
            durationLabel.stringValue = trailingLabel
            durationLabel.isHidden = trailingLabel.isEmpty
            actionHintLabel.isHidden = true
            setAccessibilitySelected(false)
            setAccessibilityIdentifier("desktop.\(id)")
        }

        spineTopView.isHidden = !continuesFromPrevious
        spineBottomView.isHidden = !connectsToNext
        applyColors()
        needsLayout = true
    }

    func setHovered(_ hovered: Bool) {
        let effective = (currentEntry?.isInteractive == true) ? hovered : false
        guard isHoveredState != effective else { return }
        isHoveredState = effective
        applyColors()
    }

    private func applyColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ink = NSColor(named: "PhoneInk") ?? .labelColor
        let muted = NSColor(named: "PhoneMuted") ?? .secondaryLabelColor
        let spineColor = ink.withAlphaComponent(dark ? 0.14 : 0.12).cgColor
        spineTopView.layer?.backgroundColor = spineColor
        spineBottomView.layer?.backgroundColor = spineColor

        switch currentEntry {
        case .earlyHeader:
            selectionBarView.isHidden = true
            cardLayerView.layer?.backgroundColor = (isHoveredState
                ? ink.withAlphaComponent(dark ? 0.055 : 0.04)
                : .clear).cgColor
            cardLayerView.layer?.borderWidth = 0
            ambientIconView.contentTintColor = NSColor(srgbRed: 0.56, green: 0.62, blue: 0.96, alpha: 1.0)
            headlineLabel.isHidden = false
            headlineLabel.textColor = muted
            timeBadgeLabel.textColor = muted.withAlphaComponent(0.85)
            durationLabel.textColor = muted.withAlphaComponent(0.75)
            chevronView.contentTintColor = muted.withAlphaComponent(0.75)

        case let .window(_, _, _, headline, _, isSelected, _):
            selectionBarView.isHidden = !isSelected
            selectionBarView.layer?.backgroundColor = ink.withAlphaComponent(dark ? 0.90 : 0.85).cgColor
            let bgColor: NSColor = if isSelected {
                ink.withAlphaComponent(isHoveredState ? (dark ? 0.105 : 0.082) : (dark ? 0.085 : 0.064))
            } else if isHoveredState {
                ink.withAlphaComponent(dark ? 0.05 : 0.036)
            } else {
                .clear
            }
            cardLayerView.layer?.backgroundColor = bgColor.cgColor
            cardLayerView.layer?.borderWidth = isSelected ? 0.65 : 0
            cardLayerView.layer?.borderColor = ink.withAlphaComponent(dark ? 0.18 : 0.13).cgColor
            let hasSpanEnd = !endTimeBadgeLabel.isHidden
            timeBadgeLabel.textColor = isSelected
                ? ink
                : (isHoveredState ? ink.withAlphaComponent(0.85) : (hasSpanEnd ? ink.withAlphaComponent(0.72) : muted))
            microTickView.layer?.backgroundColor = ink.withAlphaComponent(dark ? 0.28 : 0.24).cgColor
            endTimeBadgeLabel.textColor = isSelected
                ? muted
                : muted.withAlphaComponent(0.62)
            headlineLabel.textColor = ink
            excerptLabel.textColor = headline.isEmpty
                ? (isSelected ? ink : ink.withAlphaComponent(0.88))
                : (isSelected ? ink.withAlphaComponent(0.78) : muted)
            durationLabel.textColor = muted
            actionHintLabel.textColor = ink.withAlphaComponent(0.72)
            actionHintLabel.alphaValue = (!isSelected && isHoveredState && durationLabel.isHidden) ? 1.0 : 0.0
            chevronView.contentTintColor = isSelected
                ? ink
                : (isHoveredState ? ink.withAlphaComponent(0.85) : muted.withAlphaComponent(0.45))

        case let .ambient(_, _, _, tone, _, _):
            selectionBarView.isHidden = true
            cardLayerView.layer?.backgroundColor = NSColor.clear.cgColor
            cardLayerView.layer?.borderWidth = 0
            timeBadgeLabel.textColor = muted
            headlineLabel.textColor = ink
            durationLabel.textColor = muted
            ambientIconView.contentTintColor = tone.nsColor

        case .none:
            selectionBarView.isHidden = true
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let maxCardW: CGFloat = min(692, max(240, w - 40))
        let sideInset = floor((w - maxCardW) * 0.5)
        timeBadgeLabel.sizeToFit()
        let timeH = ceil(timeBadgeLabel.frame.height)
        let measuredTimeW = ceil(timeBadgeLabel.frame.width)
        let isWideSearchLabel = measuredTimeW > 56
        let railW: CGFloat = isWideSearchLabel ? 116 : 56
        let railX = sideInset
        let spineX = floor(railX + railW * 0.5)
        let bodyLeft = railX + railW + 12
        let timeW = railW
        timeBadgeLabel.alignment = isWideSearchLabel ? .left : .center
        timeBadgeLabel.lineBreakMode = isWideSearchLabel ? .byTruncatingTail : .byClipping

        switch currentEntry {
        case .earlyHeader:
            let timeY = floor((h - timeH) * 0.5)
            timeBadgeLabel.frame = NSRect(x: railX, y: timeY, width: railW, height: timeH)
            spineTopView.frame = NSRect(x: spineX, y: timeY + timeH + 4, width: 1, height: max(0, h - (timeY + timeH + 4)))
            spineBottomView.frame = NSRect(x: spineX, y: 0, width: 1, height: max(0, timeY - 4))

            cardLayerView.frame = NSRect(x: bodyLeft - 8, y: 3, width: max(120, sideInset + maxCardW - (bodyLeft - 8)), height: max(24, h - 6))
            cardLayerView.layer?.cornerRadius = 9
            ambientIconView.frame = NSRect(x: bodyLeft, y: floor((h - 16) * 0.5), width: 16, height: 16)

            durationLabel.sizeToFit()
            let durW = ceil(durationLabel.frame.width)
            durationLabel.frame = NSRect(
                x: sideInset + maxCardW - 12 - durW,
                y: floor((h - durationLabel.frame.height) * 0.5),
                width: durW,
                height: ceil(durationLabel.frame.height)
            )
            headlineLabel.sizeToFit()
            let headW = ceil(headlineLabel.frame.width)
            let headH = ceil(headlineLabel.frame.height)
            headlineLabel.frame = NSRect(x: bodyLeft + 24, y: floor((h - headH) * 0.5), width: min(headW, max(60, maxCardW - 160)), height: headH)
            chevronView.frame = NSRect(x: headlineLabel.frame.maxX + 6, y: floor((h - 11) * 0.5), width: 11, height: 11)

        case .ambient:
            let timeY = floor((h - timeH) * 0.5)
            timeBadgeLabel.frame = NSRect(x: railX, y: timeY, width: railW, height: timeH)
            spineTopView.frame = NSRect(x: spineX, y: timeY + timeH + 4, width: 1, height: max(0, h - (timeY + timeH + 4)))
            spineBottomView.frame = NSRect(x: spineX, y: 0, width: 1, height: max(0, timeY - 4))
            cardLayerView.frame = .zero

            ambientIconView.frame = NSRect(x: bodyLeft, y: floor((h - 18) * 0.5), width: 18, height: 18)
            durationLabel.sizeToFit()
            let durW = durationLabel.isHidden ? 0 : ceil(durationLabel.frame.width)
            if !durationLabel.isHidden {
                durationLabel.frame = NSRect(
                    x: sideInset + maxCardW - 12 - durW,
                    y: floor((h - durationLabel.frame.height) * 0.5),
                    width: durW,
                    height: ceil(durationLabel.frame.height)
                )
            }
            headlineLabel.sizeToFit()
            let headH = ceil(headlineLabel.frame.height)
            headlineLabel.frame = NSRect(
                x: bodyLeft + 26,
                y: floor((h - headH) * 0.5),
                width: max(80, sideInset + maxCardW - 20 - durW - (bodyLeft + 26)),
                height: headH
            )

        case .window, .none:
            let cardX = bodyLeft - 10
            let cardW = max(140, sideInset + maxCardW - cardX)
            let cardH = max(20, h - 4)
            cardLayerView.frame = NSRect(x: cardX, y: 2, width: cardW, height: cardH)
            cardLayerView.layer?.cornerRadius = 11
            let barH = max(14, cardH - 22)
            selectionBarView.frame = NSRect(x: cardX + 3, y: floor((h - barH) * 0.5), width: 2.5, height: barH)

            durationLabel.sizeToFit()
            let durW = durationLabel.isHidden ? 0 : ceil(durationLabel.frame.width)
            if cachedHintSize == .zero {
                actionHintLabel.sizeToFit()
                cachedHintSize = NSSize(width: ceil(actionHintLabel.frame.width), height: ceil(actionHintLabel.frame.height))
            }
            let rightReserve = max(cachedHintSize.width + 26, durW + 30)
            let contentX = bodyLeft + 4
            let contentW = max(100, sideInset + maxCardW - 12 - rightReserve - contentX)

            let anchorY: CGFloat
            if headlineLabel.isHidden {
                let measured = excerptLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: contentW, height: 44)) ?? NSSize(width: contentW, height: 20)
                let exH = min(max(18, h - 20), ceil(measured.height))
                let exY = floor((h - exH) * 0.5)
                excerptLabel.frame = NSRect(x: contentX, y: exY, width: contentW, height: exH)
                anchorY = exY + max(0, exH - timeH - 1)
            } else if excerptLabel.isHidden {
                headlineLabel.sizeToFit()
                let headH = ceil(headlineLabel.frame.height)
                let rowMidY = floor((h - headH) * 0.5)
                headlineLabel.frame = NSRect(x: contentX, y: rowMidY, width: contentW, height: headH)
                anchorY = floor((h - timeH) * 0.5)
            } else {
                headlineLabel.sizeToFit()
                let headH = ceil(headlineLabel.frame.height)
                let topY = h - 13 - headH
                headlineLabel.frame = NSRect(x: contentX, y: topY, width: contentW, height: headH)
                anchorY = topY + floor((headH - timeH) * 0.5)

                let availExcerptH = max(18, topY - 12)
                let measured = excerptLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: contentW, height: 40)) ?? NSSize(width: contentW, height: 18)
                let exH = min(availExcerptH, ceil(measured.height))
                excerptLabel.frame = NSRect(x: contentX, y: topY - 4 - exH, width: contentW, height: exH)
            }

            let showV2Span = !isWideSearchLabel && !endTimeBadgeLabel.isHidden
            let spineTopAnchorY: CGFloat
            let spineBottomAnchorY: CGFloat
            if showV2Span {
                endTimeBadgeLabel.sizeToFit()
                let endH = ceil(endTimeBadgeLabel.frame.height)
                let tickH: CGFloat = 6
                let tickGap: CGFloat = 2.5
                let topClockY = min(h - timeH - 6, max(endH + tickH + tickGap * 2 + 6, anchorY))
                let tickY = topClockY - tickGap - tickH
                let endClockY = tickY - tickGap - endH
                timeBadgeLabel.frame = NSRect(x: railX, y: topClockY, width: timeW, height: timeH)
                microTickView.isHidden = false
                microTickView.frame = NSRect(x: spineX, y: tickY, width: 1, height: tickH)
                endTimeBadgeLabel.frame = NSRect(x: railX, y: endClockY, width: timeW, height: endH)
                spineTopAnchorY = topClockY
                spineBottomAnchorY = endClockY
            } else {
                microTickView.isHidden = true
                timeBadgeLabel.frame = NSRect(x: railX, y: anchorY, width: timeW, height: timeH)
                spineTopAnchorY = anchorY
                spineBottomAnchorY = anchorY
            }

            if isWideSearchLabel {
                spineTopView.isHidden = true
                spineBottomView.isHidden = true
            } else {
                spineTopView.isHidden = !continuesFromPrevious
                spineBottomView.isHidden = !connectsToNext
                spineTopView.frame = NSRect(x: spineX, y: spineTopAnchorY + timeH + 4, width: 1, height: max(0, h - (spineTopAnchorY + timeH + 4)))
                spineBottomView.frame = NSRect(x: spineX, y: 0, width: 1, height: max(0, spineBottomAnchorY - 4))
            }

            let compactRow = h <= 58
            if !durationLabel.isHidden {
                let durH = ceil(durationLabel.frame.height)
                let durX = compactRow
                    ? (sideInset + maxCardW - 28 - durW)
                    : (sideInset + maxCardW - 12 - durW)
                durationLabel.frame = NSRect(
                    x: durX,
                    y: anchorY + floor((timeH - durH) * 0.5),
                    width: durW,
                    height: durH
                )
            }

            let chevY: CGFloat = if durationLabel.isHidden || compactRow {
                anchorY + floor((timeH - 12) * 0.5)
            } else {
                max(10, anchorY - 22)
            }
            chevronView.frame = NSRect(x: sideInset + maxCardW - 24, y: chevY, width: 12, height: 12)
            actionHintLabel.frame = NSRect(
                x: chevronView.frame.minX - 5 - cachedHintSize.width,
                y: chevY + floor((12 - cachedHintSize.height) * 0.5),
                width: cachedHintSize.width,
                height: cachedHintSize.height
            )
        }
    }
}

struct MacTranscriptTimelineListView: NSViewRepresentable {
    let entries: [MacTranscriptListEntry]
    var revealWindowID: String? = nil
    var onConsumedReveal: () -> Void = {}
    let onToggleEarly: () -> Void
    let onSelectWindow: (DesktopTranscriptWindow) -> Void

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var entries: [MacTranscriptListEntry] = []
        var onToggleEarly: () -> Void
        var onSelectWindow: (DesktopTranscriptWindow) -> Void
        weak var tableView: MacTranscriptNSTableView?
        private var scrollObservers: [NSObjectProtocol] = []

        init(
            onToggleEarly: @escaping () -> Void,
            onSelectWindow: @escaping (DesktopTranscriptWindow) -> Void
        ) {
            self.onToggleEarly = onToggleEarly
            self.onSelectWindow = onSelectWindow
        }

        deinit {
            for obs in scrollObservers {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        @MainActor
        func bindScroll(scrollView: NSScrollView, tableView: MacTranscriptNSTableView) {
            let nc = NotificationCenter.default
            scrollObservers.append(
                nc.addObserver(
                    forName: NSScrollView.willStartLiveScrollNotification,
                    object: scrollView,
                    queue: .main
                ) { [weak tableView] _ in
                    MainActor.assumeIsolated {
                        tableView?.isLiveScrollingNow = true
                        tableView?.clearHoverForLiveScroll()
                    }
                }
            )
            scrollObservers.append(
                nc.addObserver(
                    forName: NSScrollView.didEndLiveScrollNotification,
                    object: scrollView,
                    queue: .main
                ) { [weak tableView] _ in
                    MainActor.assumeIsolated {
                        tableView?.isLiveScrollingNow = false
                        tableView?.refreshHoverFromWindowMouse()
                    }
                }
            )
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            entries.count
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard entries.indices.contains(row) else { return 64 }
            switch entries[row] {
            case .earlyHeader:
                return 42
            case .ambient:
                return 42
            case let .window(_, _, endTimeLabel, headline, excerpt, _, _):
                let hasSpan = endTimeLabel?.isEmpty == false
                if headline.isEmpty {
                    let base: CGFloat = excerpt.count > 26 ? 68 : 48
                    return hasSpan ? max(base, 62) : base
                }
                if excerpt.isEmpty { return hasSpan ? 62 : 48 }
                return excerpt.count > 28 ? 88 : 68
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard entries.indices.contains(row) else { return nil }
            let id = NSUserInterfaceItemIdentifier("TranscriptEntryCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? MacTranscriptRowCellView)
                ?? {
                    let v = MacTranscriptRowCellView(frame: .zero)
                    v.identifier = id
                    return v
                }()
            let hovered = (tableView as? MacTranscriptNSTableView)?.hoveredRow == row
            cell.configure(
                with: entries[row],
                hovered: hovered,
                continuesFromPrevious: row > 0,
                connectsToNext: row < entries.count - 1
            )
            return cell
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            false
        }

        func handleClick(row: Int) {
            guard entries.indices.contains(row) else { return }
            switch entries[row] {
            case .earlyHeader:
                onToggleEarly()
            case let .window(item, _, _, _, _, _, _):
                onSelectWindow(item)
            case .ambient:
                break
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onToggleEarly: onToggleEarly, onSelectWindow: onSelectWindow)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.contentInsets = NSEdgeInsets(top: 12, left: 0, bottom: 28, right: 0)
        scrollView.automaticallyAdjustsContentInsets = false

        let tableView = MacTranscriptNSTableView()
        tableView.style = .plain
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = .zero
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.focusRingType = .none
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("TranscriptMainColumn"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)

        let coord = context.coordinator
        coord.entries = entries
        coord.tableView = tableView
        tableView.dataSource = coord
        tableView.delegate = coord
        tableView.onPrimaryClickRow = { [weak coord] row in
            coord?.handleClick(row: row)
        }

        scrollView.documentView = tableView
        coord.bindScroll(scrollView: scrollView, tableView: tableView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coord = context.coordinator
        coord.onToggleEarly = onToggleEarly
        coord.onSelectWindow = onSelectWindow
        guard let tableView = coord.tableView else { return }
        if coord.entries != entries {
            let previous = coord.entries
            coord.entries = entries
            if previous.count == entries.count,
               zip(previous, entries).allSatisfy({ $0.hasSameStructureAndMetrics(as: $1) }) {
                for idx in entries.indices where previous[idx] != entries[idx] {
                    if let cell = tableView.view(atColumn: 0, row: idx, makeIfNecessary: false) as? MacTranscriptRowCellView {
                        cell.configure(
                            with: entries[idx],
                            hovered: tableView.hoveredRow == idx,
                            continuesFromPrevious: idx > 0,
                            connectsToNext: idx < entries.count - 1
                        )
                    }
                }
            } else {
                tableView.reloadData()
                tableView.refreshHoverFromWindowMouse()
            }
        }
        if let revealWindowID,
           let targetIndex = entries.firstIndex(where: { $0.id == revealWindowID }) {
            tableView.scrollRowToVisible(targetIndex)
            let consume = onConsumedReveal
            DispatchQueue.main.async {
                consume()
            }
        }
    }
}

private struct TranscriptStepButton: View {
    let symbol: String
    let enabled: Bool
    let label: LocalizedStringKey
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(enabled ? MoMoPalette.ink : MoMoPalette.muted.opacity(0.35))
                .frame(width: 24, height: 24)
                .background(
                    hovered && enabled ? MoMoPalette.hoverFill : Color.clear,
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovered = $0 }
        .accessibilityLabel(label)
    }
}

private struct TranscriptDateLabelButton: View {
    let title: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                Text(title)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(MoMoPalette.muted)
            }
            .padding(.horizontal, 9)
            .frame(minHeight: 24)
            .background(
                hovered ? MoMoPalette.hoverFill : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct TranscriptIconActionButton: View {
    let symbol: String
    let isActive: Bool
    let disabled: Bool
    let helpText: String
    let accessibilityLabel: String
    let accessibilityID: String?
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let btn = Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive || hovered ? MoMoPalette.ink : MoMoPalette.muted)
                .frame(width: 28, height: 28)
                .momoElevatedCard(cornerRadius: 999, isFocused: isActive || hovered, shadowStrength: 0.45)
                .contentShape(Circle())
        }
        .buttonStyle(MoMoPressableButtonStyle(scale: 0.94))
        .disabled(disabled)
        .onHover { hovered = $0 }
        .help(helpText)
        .accessibilityLabel(LocalizedStringKey(accessibilityLabel))

        if let accessibilityID {
            btn.accessibilityIdentifier(accessibilityID)
        } else {
            btn
        }
    }
}

private struct TranscriptBackButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                Text("转录列表")
                    .font(.system(size: 12.5, weight: .medium))
            }
            .foregroundStyle(hovered ? MoMoPalette.ink : MoMoPalette.muted)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .momoElevatedCard(cornerRadius: 999, isFocused: hovered, shadowStrength: 0.45)
            .contentShape(Capsule())
        }
        .buttonStyle(MoMoPressableButtonStyle(scale: 0.96))
        .onHover { hovered = $0 }
        .keyboardShortcut("[", modifiers: .command)
        .help("返回转录列表（⌘[）")
    }
}

/// Grok Bot `sand-kit-button` floating capsule CTA for asking MoMo about a transcript.
private struct SandTranscriptAskPillButton: View {
    let enabled: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 12.5, weight: .medium))
                Text("围绕这段录音向 MoMo 提问")
                    .font(.system(size: 13, weight: .medium))
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .opacity(0.75)
            }
            .foregroundStyle(enabled ? MoMoPalette.canvas : MoMoPalette.muted)
            .padding(.horizontal, 18)
            .frame(height: 36)
            .background(
                MoMoPalette.ink.opacity(enabled ? (hovered ? 0.88 : 1.0) : 0.08),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(MoMoPressableButtonStyle(scale: 0.97))
        .disabled(!enabled)
        .onHover { hovered = $0 }
        .accessibilityIdentifier("desktop.source.ask")
    }
}

struct DesktopSourceReader: View {
    let model: DesktopModel
    let source: ContextSource
    var window: ContextSourceWindow? = nil
    var initialSpanID: String? = nil
    @State private var pendingScrollSpanID: String?
    @State private var pendingChapterAt: Double?
    @State private var readRequest: UUID?
    var close: (() -> Void)?
    var onDiscuss: (() -> Void)? = nil
    @State private var page: SourceTextPage?
    @State private var text = ""
    @State private var spans: [SourceTextSpan] = []
    @State private var composedDocument: MacSourceTranscriptComposer.ComposedTranscript?
    @State private var loading = false
    @State private var error: String?
    @State private var audioPlayer = DesktopRecordingAudioPlayer()
    private enum AudioLookup { case loading, available, failed }
    @State private var audioLookup = AudioLookup.loading
    @State private var audioRetry = 0
    @State private var loadedDocument: String?
    @State private var loadedDocumentID: String?
    @State private var overrideSource: (parentRevision: String, source: ContextSource)?
    @State private var speakerBanner: String?
    @State private var speakerBannerTask: Task<Void, Never>?

    private static let clockFormat = Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)

    private var effectiveSource: ContextSource {
        if let overrideSource,
           overrideSource.source.id == source.id,
           overrideSource.parentRevision == source.revision {
            return overrideSource.source
        }
        return source
    }
    private var effectiveWindow: ContextSourceWindow? {
        window.map { effectiveSource.resolvedWindow(matching: $0) }
    }
    private var recordedAt: Double? { effectiveWindow?.recordedAt ?? effectiveSource.recordedAt }
    private var endAt: Double? { effectiveWindow?.endAt ?? recordedAt }
    private var summary: String? { effectiveWindow?.summary ?? effectiveSource.summary }
    private var documentID: String { "\(source.id)|\(window?.id ?? "full")" }
    private var playableSpanIDs: Set<String> {
        guard !audioPlayer.timeline.isEmpty else { return [] }
        var ids = Set<String>()
        ids.reserveCapacity(spans.count)
        for sp in spans {
            if let ts = sp.recordedAt, audioPlayer.timeline.canPlay(startWallClock: ts, endWallClock: sp.endAt) {
                ids.insert(sp.id)
            }
        }
        return ids
    }
    private var spanAudioIntervals: [DesktopAudioSpanInterval] {
        spans.compactMap { sp in
            sp.recordedAt.map { DesktopAudioSpanInterval(id: sp.id, startWallClock: $0, endWallClock: sp.endAt) }
        }
    }
    private var speakerSignature: Int {
        var h = Hasher()
        for sp in spans {
            h.combine(sp.id)
            h.combine(sp.speaker)
            h.combine(sp.isOwner)
            h.combine(sp.voiceProfileId)
        }
        return h.finalize()
    }
    private var composeTriggerKey: String {
        "\(documentID)|\(effectiveSource.revision)|\(spans.count)|\(text.utf8.count)|\(speakerSignature)|\(audioPlayer.chunksRevision)"
    }
    private var hasMore: Bool {
        guard let page else { return true }
        guard let next = page.nextOffset else { return false }
        return next < effectiveSource.readBounds(for: effectiveWindow).end
    }

    private var sourceTimeZone: TimeZone {
        effectiveWindow?.displayTimeZone() ?? .current
    }

    private var sourceCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = sourceTimeZone
        return calendar
    }

    private var headerDateLabel: String? {
        guard let timestamp = recordedAt else { return nil }
        let date = Date(timeIntervalSince1970: timestamp)
        return effectiveWindow?.naturalDay ?? DesktopTranscriptSnapshot.dayKey(for: date, calendar: sourceCalendar)
    }

    private var headerTimeLabel: String? {
        guard let timestamp = recordedAt else { return nil }
        let start = Date(timeIntervalSince1970: timestamp)
        let end = Date(timeIntervalSince1970: endAt ?? timestamp)
        var clock = Self.clockFormat
        clock.timeZone = sourceTimeZone
        let startLabel = start.formatted(clock)
        let endLabel = end.formatted(clock)
        return startLabel == endLabel ? startLabel : "\(startLabel)–\(endLabel)"
    }

    private func chapterClockLabel(_ timestamp: Double) -> String {
        var clock = Self.clockFormat
        clock.timeZone = sourceTimeZone
        return Date(timeIntervalSince1970: timestamp).formatted(clock)
    }

    private func jumpToChapter(_ chapter: ContextEventChapter) {
        let readable = spans.filter { !($0.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        if let target = readable.first(where: { ($0.recordedAt ?? 0) >= chapter.at - 1.0 }) {
            pendingChapterAt = nil
            pendingScrollSpanID = target.id
        } else if hasMore {
            pendingChapterAt = chapter.at
            if !loading {
                Task { await more() }
            }
        } else if let fallback = readable.last {
            pendingChapterAt = nil
            pendingScrollSpanID = fallback.id
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                DesktopWindowDragRegion()
                HStack {
                    if let close {
                        TranscriptBackButton(action: close)
                    }
                    Spacer()
                    if loading {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("正在读取原文…")
                                .font(.system(size: 11.5))
                                .foregroundStyle(MoMoPalette.muted)
                        }
                    }
                    if !hasMore && !text.isEmpty {
                        ShareLink(item: text) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 12))
                                .foregroundStyle(MoMoPalette.muted)
                                .frame(width: 28, height: 28)
                                .momoElevatedCard(cornerRadius: 999, shadowStrength: 0.4)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("分享完整原文")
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

            let showUnavailableAudioHint = audioLookup == .available && !audioPlayer.hasAudio && !loading && (!text.isEmpty || !spans.isEmpty)
            if audioPlayer.hasAudio || showUnavailableAudioHint || audioLookup == .failed || speakerBanner != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if audioPlayer.hasAudio {
                        DesktopAudioPlaybackBar(player: audioPlayer)
                    } else if audioLookup == .failed {
                        HStack {
                            Text("无法加载原音")
                            Button("重试") { audioRetry += 1 }
                                .accessibilityIdentifier("desktop.source.audio.retry")
                        }
                        .font(.caption)
                    } else if showUnavailableAudioHint {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform.slash")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(MoMoPalette.muted)
                            Text("原音未同步或已清理")
                                .font(.system(size: 11.5))
                                .foregroundStyle(MoMoPalette.muted)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .accessibilityIdentifier("desktop.source.audio.unavailable")
                    }
                    if let speakerBanner {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(MoMoPalette.success)
                            Text(speakerBanner)
                                .font(.system(size: 11.5))
                                .foregroundStyle(MoMoPalette.ink)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(MoMoPalette.successBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(MoMoPalette.pane)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(MoMoPalette.borderSubtle).frame(height: 0.5)
                }
            }

            if let chapters = effectiveWindow?.chapters, !chapters.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(Array(chapters.enumerated()), id: \.offset) { _, chapter in
                            Button {
                                jumpToChapter(chapter)
                            } label: {
                                HStack(spacing: 5) {
                                    Text(chapterClockLabel(chapter.at))
                                        .monospacedDigit()
                                        .foregroundStyle(MoMoPalette.muted)
                                    Text(chapter.title)
                                        .foregroundStyle(MoMoPalette.ink)
                                        .lineLimit(1)
                                }
                                .font(.system(size: 11.5, weight: .medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4.5)
                                .momoElevatedCard(cornerRadius: 999, shadowStrength: 0.3)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 7)
                }
                .background(MoMoPalette.pane)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(MoMoPalette.borderSubtle).frame(height: 0.5)
                }
            }

            MacSourceTranscriptReader(
                composed: composedDocument,
                activePlayingSpanID: audioPlayer.activeSpanID,
                isAudioPlaying: audioPlayer.isPlaying,
                scrollSpanID: pendingScrollSpanID,
                onConsumedScrollSpan: { pendingScrollSpanID = nil },
                onToggleSpanPlayback: { pill in
                    audioPlayer.toggleSpan(
                        id: pill.spanID,
                        startWallClock: pill.startWallClock,
                        endWallClock: pill.endWallClock
                    )
                },
                makeSpeakerPopoverView: { spanID, closePopover in
                    guard let target = spans.first(where: { $0.id == spanID }) else { return nil }
                    return AnyView(
                        DesktopSpeakerLockSheet(
                            model: model,
                            sourceID: source.id,
                            span: target,
                            onCommitted: { banner, mutation in
                                if let banner {
                                    speakerBanner = banner
                                    speakerBannerTask?.cancel()
                                    speakerBannerTask = Task {
                                        try? await Task.sleep(for: .seconds(3.5))
                                        guard !Task.isCancelled else { return }
                                        speakerBanner = nil
                                    }
                                }
                                spans = spans.map { sp in
                                    switch mutation {
                                    case let .bound(spanID, clusterKey, previousSpeaker, targetName, isOwner, profileID, applyToCluster):
                                        let trimmedPrev = previousSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines)
                                        let matches = sp.id == spanID || (
                                            applyToCluster && (
                                                (clusterKey != nil && sp.clusterKey == clusterKey)
                                                || (trimmedPrev?.isEmpty == false && sp.speaker?.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedPrev)
                                            )
                                        )
                                        return matches ? sp.replacingSpeaker(targetName, isOwner: isOwner, voiceProfileId: profileID) : sp
                                    case let .rejected(spanID, clusterKey):
                                        let matches = sp.id == spanID || (clusterKey != nil && sp.clusterKey == clusterKey)
                                        return matches ? sp.replacingSpeaker(nil, isOwner: false, voiceProfileId: nil) : sp
                                    }
                                }
                            },
                            onClose: closePopover
                        )
                    )
                }
            )
            .momoScrollEdgeFade(top: 12, bottom: 20, surface: MoMoPalette.pane)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if (!loading && hasMore) || error != nil {
                HStack(spacing: 12) {
                    if let error {
                        Text(error).phoneText(.metadata).foregroundStyle(MoMoPalette.failure)
                    }
                    Spacer(minLength: 0)
                    Button(error == nil ? "继续读取原文" : "重试读取") {
                        let retryingAfterError = error != nil
                        Task { await more(replacing: retryingAfterError, refreshRevisionFirst: retryingAfterError) }
                    }
                    .buttonStyle(.plain)
                    .disabled(loading)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 8)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .background(MoMoPalette.pane)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer(minLength: 0)
                SandTranscriptAskPillButton(
                    enabled: model.taskStore != nil && !loading && error == nil && !hasMore && !spans.isEmpty
                ) {
                    guard let store = model.taskStore else { return }
                    do {
                        let attachment = try effectiveSource.recordingAttachment(spans: spans, title: String(localized: "录音引用"))
                        try store.setRecordingAttachment(attachment)
                        model.selection = "chat"
                        onDiscuss?()
                    } catch {
                        self.error = String(localized: "无法附上这段录音，请刷新转录或选择更短的片段。")
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.bottom, 16)
        }
        .onChange(of: initialSpanID, initial: true) { _, nextSpan in
            if let nextSpan { pendingScrollSpanID = nextSpan }
        }
        .task(id: composeTriggerKey) {
            let docID = documentID
            let rev = effectiveSource.revision
            let dLabel = headerDateLabel
            let tLabel = headerTimeLabel
            let sum = summary
            let curSpans = spans
            let curPlayableIDs = playableSpanIDs
            let curText = text
            let tz = sourceTimeZone
            if let hit = MacSourceTranscriptComposer.cached(
                documentID: docID,
                sourceRevision: rev,
                dateLabel: dLabel,
                timeLabel: tLabel,
                summary: sum,
                spans: curSpans,
                playableSpanIDs: curPlayableIDs,
                fallbackText: curText,
                defaultTimeZone: tz
            ) {
                composedDocument = hit
                return
            }
            let built = await Task.detached(priority: .userInitiated) {
                MacSourceTranscriptComposer.compose(
                    documentID: docID,
                    sourceRevision: rev,
                    dateLabel: dLabel,
                    timeLabel: tLabel,
                    summary: sum,
                    spans: curSpans,
                    playableSpanIDs: curPlayableIDs,
                    fallbackText: curText,
                    defaultTimeZone: tz
                )
            }.value
            guard !Task.isCancelled else { return }
            composedDocument = built
        }
        .task(id: "\(documentID)|\(source.revision)|\(audioRetry)") {
            let document = "\(documentID)|\(effectiveSource.revision)"
            let switchingDocument = loadedDocumentID != documentID
            if switchingDocument || audioLookup != .available {
                audioLookup = .loading
            }
            if loadedDocument != document {
                if switchingDocument {
                    audioPlayer.load(sourceID: effectiveSource.id, chunks: [])
                }
                await more(replacing: true)
                guard !Task.isCancelled else { return }
            }
            do {
                let activeSource = effectiveSource
                let activeWindow = effectiveWindow
                let chunks = try await model.sourceAudioChunks(sourceID: activeSource.id)
                try Task.checkCancellation()
                let intervals = spanAudioIntervals
                let bounds = activeWindow.map { current in
                    let nextStart = activeSource.windows?.filter { $0.offset >= current.end && $0.id != current.id }
                        .compactMap(\.recordedAt).min()
                    return DesktopAudioTimeline.windowBounds(current, spans: intervals, chunks: chunks, nextWindowStart: nextStart)
                }
                audioPlayer.load(
                    sourceID: activeSource.id,
                    chunks: activeWindow == nil || (bounds?.start != nil && bounds?.end != nil) ? chunks : [],
                    windowStart: bounds?.start,
                    windowEnd: bounds?.end,
                    spans: intervals
                )
                audioLookup = .available
            } catch {
                guard !Task.isCancelled else { return }
                audioLookup = .failed
            }
        }
        .onChange(of: spans) { _, _ in
            audioPlayer.updateSpanIntervals(spanAudioIntervals)
        }
        .onDisappear {
            audioPlayer.stop()
            speakerBannerTask?.cancel()
        }
    }

    private func more(replacing: Bool = false, refreshRevisionFirst: Bool = false) async {
        guard replacing || refreshRevisionFirst || (!loading && hasMore) else { return }
        let request = UUID()
        readRequest = request
        loading = true
        defer { if readRequest == request { loading = false } }
        let initialSource = effectiveSource
        let initialWindow = window
        var applyRefreshedSources: (@MainActor () async -> Void)?
        do {
            let result = try await ContextSource.readTranscriptPages(
                source: initialSource,
                window: initialWindow,
                existingPage: replacing ? nil : page,
                existingText: replacing ? "" : text,
                existingSpans: replacing ? [] : spans,
                refreshRevisionFirst: refreshRevisionFirst,
                fetchLatestSource: {
                    let fetched = try await model.fetchLatestSource(id: initialSource.id)
                    applyRefreshedSources = fetched.apply
                    return fetched.source
                },
                fetchPage: { currentSource, offset, limit in
                    try await model.readSource(currentSource, offset: offset, limit: limit)
                },
                onCommit: { snapshot, isLastPage in
                    guard readRequest == request else { return }
                    overrideSource = snapshot.source.revision == source.revision ? nil : (source.revision, snapshot.source)
                    text = snapshot.text
                    spans = snapshot.spans
                    page = snapshot.page
                    error = nil
                    if let targetAt = pendingChapterAt {
                        let readable = snapshot.spans.filter { !($0.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
                        if let target = readable.first(where: { ($0.recordedAt ?? 0) >= targetAt - 1.0 }) {
                            pendingChapterAt = nil
                            pendingScrollSpanID = target.id
                        } else if isLastPage, let fallback = readable.last {
                            pendingChapterAt = nil
                            pendingScrollSpanID = fallback.id
                        }
                    }
                }
            )
            guard readRequest == request else { return }
            overrideSource = result.source.revision == source.revision ? nil : (source.revision, result.source)
            loadedDocument = "\(documentID)|\(result.source.revision)"
            loadedDocumentID = documentID
            await applyRefreshedSources?()
        } catch is CancellationError {} catch {
            if readRequest == request { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Native AppKit 120fps Tiled Transcript Reader

private extension NSAttributedString.Key {
    static let momoSpeakerSpanID = NSAttributedString.Key("com.momo.transcript.speakerSpanID")
    static let momoAudioSpanID = NSAttributedString.Key("com.momo.transcript.audioSpanID")
}

private enum MacSourceTranscriptComposer {
    struct SpeakerPill: Sendable {
        let range: NSRange
        let spanID: String
        let isOwner: Bool
        let isBound: Bool
    }

    struct AudioPlayPill: Sendable, Equatable {
        let range: NSRange
        let spanID: String
        let startWallClock: Double
        let endWallClock: Double?
    }

    final class ComposedTranscript: NSObject, @unchecked Sendable {
        let key: String
        let documentID: String
        let attributedString: NSAttributedString
        let summaryCardRange: NSRange?
        let summaryQuoteRanges: [NSRange]
        let spanCharRanges: [String: NSRange]
        let speakerPills: [SpeakerPill]
        let audioPills: [AudioPlayPill]

        init(
            key: String,
            documentID: String,
            attributedString: NSAttributedString,
            summaryCardRange: NSRange?,
            summaryQuoteRanges: [NSRange],
            spanCharRanges: [String: NSRange],
            speakerPills: [SpeakerPill],
            audioPills: [AudioPlayPill]
        ) {
            self.key = key
            self.documentID = documentID
            self.attributedString = attributedString
            self.summaryCardRange = summaryCardRange
            self.summaryQuoteRanges = summaryQuoteRanges
            self.spanCharRanges = spanCharRanges
            self.speakerPills = speakerPills
            self.audioPills = audioPills
        }
    }

    private nonisolated(unsafe) static let cache: NSCache<NSString, ComposedTranscript> = {
        let c = NSCache<NSString, ComposedTranscript>()
        c.countLimit = 96
        return c
    }()

    private nonisolated static var inkColor: NSColor { NSColor(named: "PhoneInk") ?? .labelColor }
    private nonisolated static var mutedColor: NSColor { NSColor(named: "PhoneMuted") ?? .secondaryLabelColor }
    private nonisolated static var successColor: NSColor { NSColor(named: "PhoneSuccess") ?? .systemGreen }

    private nonisolated static func formatWallClock(timestamp: Double, offsetSeconds: Int) -> String {
        let localSeconds = Int(floor(timestamp)) + offsetSeconds
        let secOfDay = ((localSeconds % 86_400) + 86_400) % 86_400
        let hh = secOfDay / 3600
        let mm = (secOfDay % 3600) / 60
        let ss = secOfDay % 60
        return String(format: "%02d:%02d:%02d", hh, mm, ss)
    }

    private nonisolated static func makeCacheKey(
        documentID: String,
        sourceRevision: String,
        dateLabel: String?,
        timeLabel: String?,
        summary: String?,
        spans: [SourceTextSpan],
        playableSpanIDs: Set<String>,
        fallbackText: String,
        defaultTimeZone: TimeZone
    ) -> String {
        var hasher = Hasher()
        hasher.combine(documentID)
        hasher.combine(sourceRevision)
        hasher.combine(dateLabel)
        hasher.combine(timeLabel)
        hasher.combine(summary)
        hasher.combine(spans.count)
        hasher.combine(playableSpanIDs.count)
        hasher.combine(spans.first?.id)
        hasher.combine(spans.last?.id)
        for sp in spans {
            hasher.combine(sp.speaker)
            hasher.combine(sp.isOwner)
            hasher.combine(sp.voiceProfileId)
            hasher.combine(playableSpanIDs.contains(sp.id))
        }
        hasher.combine(fallbackText.utf8.count)
        hasher.combine(defaultTimeZone.identifier)
        return "v6|\(documentID)|\(sourceRevision)|\(spans.count)|\(playableSpanIDs.count)|\(fallbackText.utf8.count)|\(hasher.finalize())"
    }

    nonisolated static func cached(
        documentID: String,
        sourceRevision: String,
        dateLabel: String?,
        timeLabel: String?,
        summary: String?,
        spans: [SourceTextSpan],
        playableSpanIDs: Set<String>,
        fallbackText: String,
        defaultTimeZone: TimeZone
    ) -> ComposedTranscript? {
        let key = makeCacheKey(
            documentID: documentID,
            sourceRevision: sourceRevision,
            dateLabel: dateLabel,
            timeLabel: timeLabel,
            summary: summary,
            spans: spans,
            playableSpanIDs: playableSpanIDs,
            fallbackText: fallbackText,
            defaultTimeZone: defaultTimeZone
        )
        return cache.object(forKey: key as NSString)
    }

    nonisolated static func compose(
        documentID: String,
        sourceRevision: String,
        dateLabel: String?,
        timeLabel: String?,
        summary: String?,
        spans: [SourceTextSpan],
        playableSpanIDs: Set<String>,
        fallbackText: String,
        defaultTimeZone: TimeZone
    ) -> ComposedTranscript {
        let key = makeCacheKey(
            documentID: documentID,
            sourceRevision: sourceRevision,
            dateLabel: dateLabel,
            timeLabel: timeLabel,
            summary: summary,
            spans: spans,
            playableSpanIDs: playableSpanIDs,
            fallbackText: fallbackText,
            defaultTimeZone: defaultTimeZone
        )
        let nsKey = key as NSString
        if let hit = cache.object(forKey: nsKey) {
            return hit
        }

        let ink = inkColor
        let muted = mutedColor
        let success = successColor
        let result = NSMutableAttributedString()
        var summaryCardRange: NSRange?
        var summaryQuotes: [NSRange] = []
        var spanRanges: [String: NSRange] = [:]
        var speakerPills: [SpeakerPill] = []
        var audioPills: [AudioPlayPill] = []
        spanRanges.reserveCapacity(spans.count)
        speakerPills.reserveCapacity(spans.count)
        audioPills.reserveCapacity(playableSpanIDs.count)

        if let dateLabel, !dateLabel.isEmpty {
            let dateStyle = NSMutableParagraphStyle()
            dateStyle.lineSpacing = 3
            dateStyle.paragraphSpacing = (timeLabel?.isEmpty == false) ? 5 : 18
            result.append(NSAttributedString(
                string: dateLabel + "\n",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
                    .foregroundColor: muted,
                    .paragraphStyle: dateStyle,
                ]
            ))
        }

        if let timeLabel, !timeLabel.isEmpty {
            let timeStyle = NSMutableParagraphStyle()
            timeStyle.lineSpacing = 3
            timeStyle.paragraphSpacing = 18
            result.append(NSAttributedString(
                string: timeLabel + "\n",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 18, weight: .medium),
                    .kern: -0.3,
                    .foregroundColor: ink,
                    .paragraphStyle: timeStyle,
                ]
            ))
        }

        if let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cardInset: CGFloat = 22
            let cardStart = result.length
            let headerStyle = NSMutableParagraphStyle()
            headerStyle.firstLineHeadIndent = cardInset
            headerStyle.headIndent = cardInset
            headerStyle.tailIndent = -cardInset
            headerStyle.paragraphSpacingBefore = 22
            headerStyle.paragraphSpacing = 10
            result.append(NSAttributedString(
                string: String(localized: "总结") + "\n",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                    .foregroundColor: muted,
                    .paragraphStyle: headerStyle,
                ]
            ))

            let renderedSummary = MacMarkdownRenderer.render(markdown: summary, handwriting: false, plainTextOnly: false)
            let summaryMutable = NSMutableAttributedString(attributedString: renderedSummary.attributedString)
            if summaryMutable.length > 0 && !summaryMutable.string.hasSuffix("\n") {
                let tailAttrs = summaryMutable.attributes(at: summaryMutable.length - 1, effectiveRange: nil)
                summaryMutable.append(NSAttributedString(string: "\n", attributes: tailAttrs))
            } else if summaryMutable.length == 0 {
                summaryMutable.append(NSAttributedString(string: "\n"))
            }
            let fullRange = NSRange(location: 0, length: summaryMutable.length)
            summaryMutable.enumerateAttribute(.paragraphStyle, in: fullRange, options: []) { value, range, _ in
                let base = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                base.firstLineHeadIndent += cardInset
                base.headIndent += cardInset
                base.tailIndent = -cardInset
                if !base.tabStops.isEmpty {
                    base.tabStops = base.tabStops.map { NSTextTab(textAlignment: $0.alignment, location: $0.location + cardInset, options: $0.options) }
                }
                if NSMaxRange(range) >= summaryMutable.length {
                    base.paragraphSpacing = 0
                }
                summaryMutable.addAttribute(.paragraphStyle, value: base, range: range)
            }
            let bodyOffset = result.length
            result.append(summaryMutable)
            for qr in renderedSummary.quoteCharRanges {
                summaryQuotes.append(NSRange(location: qr.location + bodyOffset, length: qr.length))
            }
            summaryCardRange = NSRange(location: cardStart, length: result.length - cardStart)
        }

        let visibleSpans = spans.filter { ($0.text ?? "").isEmpty == false }
        if !visibleSpans.isEmpty {
            let bodyStyle = NSMutableParagraphStyle()
            bodyStyle.lineSpacing = 6.2
            bodyStyle.paragraphSpacing = 16
            let bodyAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14.5, weight: .regular),
                .foregroundColor: ink,
                .paragraphStyle: bodyStyle,
            ]

            let firstStampStyle = NSMutableParagraphStyle()
            firstStampStyle.paragraphSpacingBefore = summaryCardRange != nil ? 42 : 6
            firstStampStyle.paragraphSpacing = 6
            let stampStyle = NSMutableParagraphStyle()
            stampStyle.paragraphSpacing = 6
            let stampFont = NSFont.monospacedDigitSystemFont(ofSize: PhoneTextStyle.caption.size, weight: .regular)
            let speakerPillFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)

            let fixedDefaultOffset: Int? = defaultTimeZone.isDaylightSavingTime() ? nil : defaultTimeZone.secondsFromGMT()

            for (idx, span) in visibleSpans.enumerated() {
                let spanStart = result.length
                let headerStyle = (idx == 0) ? firstStampStyle : stampStyle
                let trimmedSpeaker = span.speaker?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let hasTime = span.recordedAt != nil
                let hasSpeaker = !trimmedSpeaker.isEmpty

                if hasTime || hasSpeaker {
                    if let spanTime = span.recordedAt {
                        let offsetSec = span.timezoneOffset
                            ?? fixedDefaultOffset
                            ?? defaultTimeZone.secondsFromGMT(for: Date(timeIntervalSince1970: spanTime))
                        let clock = formatWallClock(timestamp: spanTime, offsetSeconds: offsetSec)
                        if playableSpanIDs.contains(span.id) {
                            let audioPillStart = result.length
                            // Non-breaking spaces reserve fixed trailing room for the inline speaker/play/pause icon even at line end.
                            result.append(NSAttributedString(
                                string: " \(clock)\u{00A0}\u{00A0}\u{00A0}\u{00A0}\u{00A0}\u{00A0}",
                                attributes: {
                                    var attrs: [NSAttributedString.Key: Any] = [
                                        .font: stampFont,
                                        .foregroundColor: muted,
                                        .paragraphStyle: headerStyle,
                                        .momoAudioSpanID: span.id,
                                    ]
                                    return attrs
                                }()
                            ))
                            audioPills.append(AudioPlayPill(
                                range: NSRange(location: audioPillStart, length: result.length - audioPillStart),
                                spanID: span.id,
                                startWallClock: spanTime,
                                endWallClock: span.endAt
                            ))
                        } else {
                            result.append(NSAttributedString(
                                string: clock,
                                attributes: [
                                    .font: stampFont,
                                    .foregroundColor: muted,
                                    .paragraphStyle: headerStyle,
                                ]
                            ))
                        }
                        if hasSpeaker {
                            result.append(NSAttributedString(
                                string: "  ",
                                attributes: [
                                    .font: stampFont,
                                    .paragraphStyle: headerStyle,
                                ]
                            ))
                        }
                    }
                    if hasSpeaker {
                        let isOwner = (span.isOwner == true || trimmedSpeaker == "我")
                        let isBound = isOwner || (span.voiceProfileId != nil)
                        let fg = isOwner ? success : (isBound ? ink : muted)
                        let pillStart = result.length
                        result.append(NSAttributedString(
                            string: " \(trimmedSpeaker) ▾ ",
                            attributes: [
                                .font: speakerPillFont,
                                .foregroundColor: fg,
                                .paragraphStyle: headerStyle,
                                .momoSpeakerSpanID: span.id,
                            ]
                        ))
                        speakerPills.append(SpeakerPill(
                            range: NSRange(location: pillStart, length: result.length - pillStart),
                            spanID: span.id,
                            isOwner: isOwner,
                            isBound: isBound
                        ))
                    }
                    result.append(NSAttributedString(
                        string: "\n",
                        attributes: [
                            .font: stampFont,
                            .paragraphStyle: headerStyle,
                        ]
                    ))
                } else if idx == 0, summaryCardRange != nil {
                    let topBodyStyle = bodyStyle.mutableCopy() as! NSMutableParagraphStyle
                    topBodyStyle.paragraphSpacingBefore = 42
                    result.append(NSAttributedString(
                        string: (span.text ?? "") + "\n",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 14.5, weight: .regular),
                            .foregroundColor: ink,
                            .paragraphStyle: topBodyStyle,
                        ]
                    ))
                    spanRanges[span.id] = NSRange(location: spanStart, length: result.length - spanStart)
                    continue
                }
                result.append(NSAttributedString(string: (span.text ?? "") + "\n", attributes: bodyAttrs))
                spanRanges[span.id] = NSRange(location: spanStart, length: result.length - spanStart)
            }
        } else if !fallbackText.isEmpty {
            let bodyStyle = NSMutableParagraphStyle()
            bodyStyle.paragraphSpacingBefore = summaryCardRange != nil ? 42 : 6
            bodyStyle.lineSpacing = 6.2
            bodyStyle.paragraphSpacing = 14
            result.append(NSAttributedString(
                string: fallbackText + "\n",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 14.5, weight: .regular),
                    .foregroundColor: ink,
                    .paragraphStyle: bodyStyle,
                ]
            ))
        }

        let composed = ComposedTranscript(
            key: key,
            documentID: documentID,
            attributedString: result,
            summaryCardRange: summaryCardRange,
            summaryQuoteRanges: summaryQuotes,
            spanCharRanges: spanRanges,
            speakerPills: speakerPills,
            audioPills: audioPills
        )
        cache.setObject(composed, forKey: nsKey)
        return composed
    }
}

private final class MacSourceDocumentTextView: NSTextView {
    var currentComposedKey: String = "" {
        didSet {
            if currentComposedKey != oldValue {
                cachedSummaryCardRect = nil
            }
        }
    }
    var currentDocumentID: String = ""
    var summaryCardRange: NSRange? {
        didSet { cachedSummaryCardRect = nil }
    }
    var summaryQuoteRanges: [NSRange] = []
    var spanCharRanges: [String: NSRange] = [:]
    var speakerPills: [MacSourceTranscriptComposer.SpeakerPill] = []
    var audioPills: [MacSourceTranscriptComposer.AudioPlayPill] = [] {
        didSet {
            audioPillsBySpanID = Dictionary(uniqueKeysWithValues: audioPills.map { ($0.spanID, $0) })
        }
    }
    var activePlayingSpanID: String?
    var isAudioPlaying: Bool = false
    var onSelectSpeakerPill: ((String, NSRect) -> Void)?
    var onSelectAudioPill: ((MacSourceTranscriptComposer.AudioPlayPill) -> Void)?

    private var audioPillsBySpanID: [String: MacSourceTranscriptComposer.AudioPlayPill] = [:]
    private var cachedSummaryCardRect: NSRect?
    private var cachedSummaryWidth: CGFloat = -1
    private var cachedSummaryOrigin: NSPoint = .zero
    private var hoveredSpeakerSpanID: String?
    private var hoveredAudioSpanID: String?
    private var speakerTrackingArea: NSTrackingArea?

    override func setFrameSize(_ newSize: NSSize) {
        if abs(newSize.width - frame.size.width) >= 0.5 {
            cachedSummaryCardRect = nil
        }
        super.setFrameSize(newSize)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = speakerTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        speakerTrackingArea = area
    }

    private func audioPillHit(at viewPoint: NSPoint) -> MacSourceTranscriptComposer.AudioPlayPill? {
        guard !audioPills.isEmpty,
              let lm = layoutManager, let tc = textContainer, let ts = textStorage, ts.length > 0 else {
            return nil
        }
        let origin = textContainerOrigin
        let containerPt = NSPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)
        let probeRect = NSRect(x: containerPt.x - 6, y: containerPt.y - 6, width: 12, height: 12)
        let glyphBand = lm.glyphRange(forBoundingRectWithoutAdditionalLayout: probeRect, in: tc)
        guard glyphBand.length > 0 else { return nil }
        let charBand = lm.characterRange(forGlyphRange: glyphBand, actualGlyphRange: nil)
        let totalLen = ts.length
        for pill in audioPills where pill.range.location >= 0 && NSMaxRange(pill.range) <= totalLen {
            guard NSIntersectionRange(pill.range, charBand).length > 0 else { continue }
            let gr = lm.glyphRange(forCharacterRange: pill.range, actualCharacterRange: nil)
            let rect = lm.boundingRect(forGlyphRange: gr, in: tc).insetBy(dx: -4, dy: -3)
            if rect.contains(containerPt) {
                return pill
            }
        }
        return nil
    }

    private func speakerPillHit(at viewPoint: NSPoint) -> (spanID: String, rectInView: NSRect)? {
        guard !speakerPills.isEmpty,
              let lm = layoutManager, let tc = textContainer, let ts = textStorage, ts.length > 0 else {
            return nil
        }
        let origin = textContainerOrigin
        let containerPt = NSPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)
        var fraction: CGFloat = 0
        let charIndex = lm.characterIndex(for: containerPt, in: tc, fractionOfDistanceBetweenInsertionPoints: &fraction)
        guard charIndex < ts.length,
              let spanID = ts.attribute(.momoSpeakerSpanID, at: charIndex, effectiveRange: nil) as? String else {
            return nil
        }
        var effective = NSRange(location: 0, length: 0)
        _ = ts.attribute(.momoSpeakerSpanID, at: charIndex, effectiveRange: &effective)
        let glyphRange = lm.glyphRange(forCharacterRange: effective, actualCharacterRange: nil)
        let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc).insetBy(dx: -4, dy: -3)
        guard rect.contains(containerPt) else { return nil }
        let viewRect = rect.offsetBy(dx: origin.x, dy: origin.y)
        return (spanID, viewRect)
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let nextAudioHit = audioPillHit(at: pt)?.spanID
        let nextSpeakerHit = (nextAudioHit == nil) ? speakerPillHit(at: pt)?.spanID : nil
        var changed = false
        if nextAudioHit != hoveredAudioSpanID {
            hoveredAudioSpanID = nextAudioHit
            changed = true
        }
        if nextSpeakerHit != hoveredSpeakerSpanID {
            hoveredSpeakerSpanID = nextSpeakerHit
            changed = true
        }
        if changed {
            if let aid = nextAudioHit {
                let isPlayingThis = (activePlayingSpanID == aid && isAudioPlaying)
                toolTip = isPlayingThis ? String(localized: "暂停回听该句原音") : String(localized: "点击回听该句原音")
            } else {
                toolTip = nil
            }
            needsDisplay = true
        }
        if nextAudioHit != nil || nextSpeakerHit != nil {
            NSCursor.pointingHand.set()
        } else {
            super.mouseMoved(with: event)
        }
    }

    override func mouseExited(with event: NSEvent) {
        var changed = false
        if hoveredAudioSpanID != nil {
            hoveredAudioSpanID = nil
            changed = true
        }
        if hoveredSpeakerSpanID != nil {
            hoveredSpeakerSpanID = nil
            changed = true
        }
        if changed {
            toolTip = nil
            needsDisplay = true
        }
        super.mouseExited(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let audioHit = audioPillHit(at: pt) {
            onSelectAudioPill?(audioHit)
            return
        }
        if let hit = speakerPillHit(at: pt) {
            onSelectSpeakerPill?(hit.spanID, hit.rectInView)
            return
        }
        super.mouseDown(with: event)
    }

    private static func drawTintedSymbol(_ symbolName: String, color: NSColor, in rect: NSRect) {
        let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) else { return }
        let size = image.size
        let drawRect = NSRect(
            x: rect.midX - size.width * 0.5,
            y: rect.midY - size.height * 0.5,
            width: size.width,
            height: size.height
        )
        image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
    }

    private func resolvedSummaryCardRect() -> NSRect? {
        guard let cardRange = summaryCardRange,
              let lm = layoutManager, let tc = textContainer, let ts = textStorage,
              cardRange.location >= 0, NSMaxRange(cardRange) <= ts.length else {
            return nil
        }
        let cw = tc.containerSize.width
        let origin = textContainerOrigin
        if let cached = cachedSummaryCardRect,
           abs(cachedSummaryWidth - cw) < 0.5,
           abs(cachedSummaryOrigin.x - origin.x) < 0.5,
           abs(cachedSummaryOrigin.y - origin.y) < 0.5 {
            return cached
        }
        let glyphRange = lm.glyphRange(forCharacterRange: cardRange, actualCharacterRange: nil)
        let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        guard rect.height > 4 else { return nil }
        let bgRect = NSRect(
            x: origin.x,
            y: origin.y + rect.minY - 18,
            width: cw,
            height: rect.height + 36
        )
        cachedSummaryCardRect = bgRect
        cachedSummaryWidth = cw
        cachedSummaryOrigin = origin
        return bgRect
    }

    override func draw(_ dirtyRect: NSRect) {
        if let bgRect = resolvedSummaryCardRect(), bgRect.intersects(dirtyRect) {
            let path = NSBezierPath(roundedRect: bgRect, xRadius: 14, yRadius: 14)
            (NSColor(named: "PhoneSurface") ?? .quaternaryLabelColor).setFill()
            path.fill()
            (NSColor(named: "PhoneInk") ?? .labelColor).withAlphaComponent(0.065).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
        if let lm = layoutManager, let tc = textContainer, let ts = textStorage {
            let origin = textContainerOrigin
            let totalLen = ts.length
            let containerDirty = dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y)
            let visibleGlyphs = lm.glyphRange(forBoundingRectWithoutAdditionalLayout: containerDirty, in: tc)
            if visibleGlyphs.length > 0 {
                let visibleChars = lm.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
                let inkBase = NSColor(named: "PhoneInk") ?? .labelColor

                // Subtle left margin bar next to the currently active/playing sentence
                if let activeID = activePlayingSpanID,
                   let spanRange = spanCharRanges[activeID],
                   spanRange.location >= 0, NSMaxRange(spanRange) <= totalLen,
                   NSIntersectionRange(spanRange, visibleChars).length > 0 {
                    let gr = lm.glyphRange(forCharacterRange: spanRange, actualCharacterRange: nil)
                    let rect = lm.boundingRect(forGlyphRange: gr, in: tc)
                    if rect.height > 4 {
                        let barRect = NSRect(
                            x: max(6, origin.x - 10),
                            y: origin.y + rect.minY + 1,
                            width: 2.5,
                            height: max(8, rect.height - 14)
                        )
                        if barRect.intersects(dirtyRect) {
                            inkBase.withAlphaComponent(isAudioPlaying ? 0.55 : 0.28).setFill()
                            NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25).fill()
                        }
                    }
                }

                // Draw soft rounded capsule backgrounds behind inline clickable audio timestamp pills
                for pill in audioPills where pill.range.location >= 0 && NSMaxRange(pill.range) <= totalLen {
                    guard NSIntersectionRange(pill.range, visibleChars).length > 0 else { continue }
                    let glyphRange = lm.glyphRange(forCharacterRange: pill.range, actualCharacterRange: nil)
                    let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                    guard rect.width > 4, rect.height > 4 else { continue }
                    let pillRect = NSRect(
                        x: origin.x + rect.minX - 2.0,
                        y: origin.y + rect.minY - 1.5,
                        width: rect.width + 4.5,
                        height: rect.height + 3.0
                    )
                    guard pillRect.intersects(dirtyRect) else { continue }
                    let isHovered = (hoveredAudioSpanID == pill.spanID)
                    let isActive = (activePlayingSpanID == pill.spanID)
                    let fillAlpha: CGFloat = if isActive && isAudioPlaying {
                        isHovered ? 0.14 : 0.11
                    } else if isActive {
                        isHovered ? 0.11 : 0.075
                    } else if isHovered {
                        0.09
                    } else {
                        0.04
                    }
                    let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillRect.height * 0.5, yRadius: pillRect.height * 0.5)
                    inkBase.withAlphaComponent(fillAlpha).setFill()
                    pillPath.fill()
                    if isActive {
                        inkBase.withAlphaComponent(isAudioPlaying ? 0.22 : 0.14).setStroke()
                        pillPath.lineWidth = 0.65
                        pillPath.stroke()
                    }
                }

                // Draw soft rounded capsule backgrounds behind inline clickable speaker pills
                if !speakerPills.isEmpty {
                    let successBg = NSColor(named: "PhoneSuccess") ?? .systemGreen
                    for pill in speakerPills where pill.range.location >= 0 && NSMaxRange(pill.range) <= totalLen {
                        guard NSIntersectionRange(pill.range, visibleChars).length > 0 else { continue }
                        let glyphRange = lm.glyphRange(forCharacterRange: pill.range, actualCharacterRange: nil)
                        let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                        guard rect.width > 4, rect.height > 4 else { continue }
                        let pillRect = NSRect(
                            x: origin.x + rect.minX - 2.5,
                            y: origin.y + rect.minY - 1.5,
                            width: rect.width + 5.0,
                            height: rect.height + 3.0
                        )
                        guard pillRect.intersects(dirtyRect) else { continue }
                        let isHovered = (hoveredSpeakerSpanID == pill.spanID)
                        let fill: NSColor = if pill.isOwner {
                            successBg.withAlphaComponent(isHovered ? 0.18 : 0.11)
                        } else if pill.isBound {
                            inkBase.withAlphaComponent(isHovered ? 0.11 : 0.06)
                        } else {
                            inkBase.withAlphaComponent(isHovered ? 0.095 : 0.045)
                        }
                        fill.setFill()
                        NSBezierPath(roundedRect: pillRect, xRadius: pillRect.height * 0.5, yRadius: pillRect.height * 0.5).fill()
                    }
                }
            }
        }
        super.draw(dirtyRect)
        if let lm = layoutManager, let tc = textContainer, let ts = textStorage {
            let origin = textContainerOrigin
            let totalLen = ts.length
            let containerDirty = dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y)
            let visibleGlyphs = lm.glyphRange(forBoundingRectWithoutAdditionalLayout: containerDirty, in: tc)
            if visibleGlyphs.length > 0 {
                let visibleChars = lm.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
                let inkBase = NSColor(named: "PhoneInk") ?? .labelColor
                let mutedBase = NSColor(named: "PhoneMuted") ?? .secondaryLabelColor

                // Render crisp speaker / play / pause SF Symbols inside each visible audio timestamp pill
                for pill in audioPills where pill.range.location >= 0 && NSMaxRange(pill.range) <= totalLen {
                    guard NSIntersectionRange(pill.range, visibleChars).length > 0 else { continue }
                    let glyphRange = lm.glyphRange(forCharacterRange: pill.range, actualCharacterRange: nil)
                    let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                    guard rect.width > 12, rect.height > 4 else { continue }
                    let iconBox = NSRect(
                        x: origin.x + rect.maxX - 15.0,
                        y: origin.y + rect.minY,
                        width: 14.0,
                        height: rect.height
                    )
                    guard iconBox.intersects(dirtyRect) else { continue }
                    let isHovered = (hoveredAudioSpanID == pill.spanID)
                    let isActive = (activePlayingSpanID == pill.spanID)
                    let symbol: String
                    let tint: NSColor
                    if isActive && isAudioPlaying {
                        symbol = "pause.fill"
                        tint = inkBase
                    } else if isActive {
                        symbol = "play.fill"
                        tint = inkBase
                    } else if isHovered {
                        symbol = "play.fill"
                        tint = inkBase
                    } else {
                        symbol = "speaker.wave.2"
                        tint = mutedBase.withAlphaComponent(0.9)
                    }
                    Self.drawTintedSymbol(symbol, color: tint, in: iconBox)
                }

                if !summaryQuoteRanges.isEmpty {
                    (NSColor(named: "PhoneLine") ?? .separatorColor).setFill()
                    for charRange in summaryQuoteRanges where charRange.location >= 0 && NSMaxRange(charRange) <= totalLen {
                        guard NSIntersectionRange(charRange, visibleChars).length > 0 else { continue }
                        let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
                        let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                        guard rect.height > 1 else { continue }
                        let barRect = NSRect(
                            x: origin.x + 22.5,
                            y: origin.y + rect.minY + 1,
                            width: 2.0,
                            height: max(4, rect.height - 2)
                        )
                        if barRect.intersects(dirtyRect) {
                            NSBezierPath(roundedRect: barRect, xRadius: 1.0, yRadius: 1.0).fill()
                        }
                    }
                }
            }
        }
    }
}

private final class MacSourceDocumentScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let tv = documentView as? MacSourceDocumentTextView else { return }
        let vw = max(220, contentView.bounds.width)
        let readableWidth = max(180, min(632, floor(vw - 48)))
        let sideInset = max(24, floor((vw - readableWidth) * 0.5))
        if abs(tv.textContainerInset.width - sideInset) >= 0.5 || abs(tv.textContainerInset.height - 28) >= 0.5 {
            tv.textContainerInset = NSSize(width: sideInset, height: 28)
        }
        if abs(tv.frame.width - vw) >= 0.5 {
            tv.setFrameSize(NSSize(width: vw, height: tv.frame.height))
        }
    }
}

private struct MacSourceTranscriptReader: NSViewRepresentable {
    let composed: MacSourceTranscriptComposer.ComposedTranscript?
    var activePlayingSpanID: String? = nil
    var isAudioPlaying: Bool = false
    let scrollSpanID: String?
    let onConsumedScrollSpan: () -> Void
    var onToggleSpanPlayback: ((MacSourceTranscriptComposer.AudioPlayPill) -> Void)? = nil
    var makeSpeakerPopoverView: ((String, @escaping () -> Void) -> AnyView?)? = nil

    final class Coordinator: NSObject {
        weak var textView: MacSourceDocumentTextView?
        var activePopover: NSPopover?
        var onToggleSpanPlayback: ((MacSourceTranscriptComposer.AudioPlayPill) -> Void)?
        var makeSpeakerPopoverView: ((String, @escaping () -> Void) -> AnyView?)?

        @MainActor
        func showSpeakerPopover(spanID: String, relativeTo rect: NSRect) {
            guard let textView, let makeView = makeSpeakerPopoverView else { return }
            activePopover?.performClose(nil)
            let popover = NSPopover()
            popover.behavior = .transient
            popover.animates = true
            let closeFn: () -> Void = { [weak popover] in
                popover?.performClose(nil)
            }
            guard let content = makeView(spanID, closeFn) else { return }
            let host = NSHostingController(rootView: content)
            host.sizingOptions = [.preferredContentSize]
            popover.contentViewController = host
            activePopover = popover
            popover.show(relativeTo: rect, of: textView, preferredEdge: .maxY)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MacSourceDocumentScrollView {
        let scrollView = MacSourceDocumentScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder

        let textView = MacSourceDocumentTextView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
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
        textView.textContainerInset = NSSize(width: 24, height: 28)
        textView.textContainer?.containerSize = NSSize(width: 592, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.setAccessibilityIdentifier("desktop.source.text")

        let coord = context.coordinator
        coord.textView = textView
        coord.onToggleSpanPlayback = onToggleSpanPlayback
        coord.makeSpeakerPopoverView = makeSpeakerPopoverView
        textView.onSelectAudioPill = { [weak coord] pill in
            Task { @MainActor in
                coord?.onToggleSpanPlayback?(pill)
            }
        }
        textView.onSelectSpeakerPill = { [weak coord] spanID, rect in
            Task { @MainActor in
                coord?.showSpeakerPopover(spanID: spanID, relativeTo: rect)
            }
        }
        scrollView.documentView = textView
        apply(to: textView, in: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: MacSourceDocumentScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        context.coordinator.onToggleSpanPlayback = onToggleSpanPlayback
        context.coordinator.makeSpeakerPopoverView = makeSpeakerPopoverView
        apply(to: textView, in: scrollView)
    }

    private func apply(to textView: MacSourceDocumentTextView, in scrollView: MacSourceDocumentScrollView) {
        var needsRedraw = false
        if textView.activePlayingSpanID != activePlayingSpanID {
            textView.activePlayingSpanID = activePlayingSpanID
            needsRedraw = true
        }
        if textView.isAudioPlaying != isAudioPlaying {
            textView.isAudioPlaying = isAudioPlaying
            needsRedraw = true
        }
        guard let composed else {
            if needsRedraw { textView.needsDisplay = true }
            return
        }
        let documentChanged = textView.currentDocumentID != composed.documentID
        if textView.currentComposedKey != composed.key {
            let previousOrigin = scrollView.contentView.bounds.origin
            textView.currentComposedKey = composed.key
            textView.currentDocumentID = composed.documentID
            textView.summaryCardRange = composed.summaryCardRange
            textView.summaryQuoteRanges = composed.summaryQuoteRanges
            textView.spanCharRanges = composed.spanCharRanges
            textView.speakerPills = composed.speakerPills
            textView.audioPills = composed.audioPills
            if documentChanged, textView.selectedRange().length > 0 {
                textView.setSelectedRange(NSRange(location: 0, length: 0))
            }
            textView.textStorage?.setAttributedString(composed.attributedString)
            textView.needsDisplay = true
            if documentChanged {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            } else if previousOrigin.y > 0 {
                scrollView.contentView.scroll(to: previousOrigin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        } else if needsRedraw {
            textView.needsDisplay = true
        }
        if let targetID = scrollSpanID,
           let charRange = composed.spanCharRanges[targetID],
           let lm = textView.layoutManager,
           let tc = textView.textContainer {
            lm.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(charRange)))
            let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            let targetY = max(0, textView.textContainerOrigin.y + rect.minY - 14)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            DispatchQueue.main.async {
                onConsumedScrollSpan()
            }
        }
    }
}

/// Keep source navigation inside MoMo; Launch Services cannot resolve private recording URLs.
struct DesktopRecordingCitation: View {
    let model: DesktopModel
    let citation: RecordingCitation
    @Environment(\.dismiss) private var dismiss
    @State private var state: LoadState = .loading
    @State private var retry = 0
    @State private var showingFullTranscript = false
    @State private var citationPlayer = DesktopRecordingAudioPlayer()

    private enum LoadState {
        case loading, loaded(ResolvedRecordingCitation), failed(String)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("录音原文").font(.headline)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(24)
            Divider()
            switch state {
            case .loading:
                ProgressView("正在读取原文").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView {
                    Label("暂时无法打开录音", systemImage: "waveform")
                } description: { Text(message) } actions: {
                    Button("重试") { retry += 1 }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let resolved):
                if showingFullTranscript {
                    DesktopSourceReader(model: model, source: resolved.source, close: { showingFullTranscript = false }, onDiscuss: { dismiss() })
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if let time = resolved.span.recordedAt {
                                Text(Date(timeIntervalSince1970: time).formatted(.dateTime.year().month().day().hour().minute().second()))
                                    .phoneText(.caption).foregroundStyle(MoMoPalette.muted)
                            }
                            if resolved.showsUpdatedTranscript {
                                Text("录音已有更新，以下为当前原文。")
                                    .phoneText(.caption).foregroundStyle(MoMoPalette.muted)
                            }
                            TranscriptParagraphText(text: resolved.span.text ?? "", accessibilityID: "desktop.citation.text")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if citationPlayer.hasAudio {
                                VStack(alignment: .leading, spacing: 8) {
                                    DesktopAudioPlaybackBar(player: citationPlayer)
                                    if let ts = resolved.span.recordedAt {
                                        Button {
                                            citationPlayer.play(atWallClock: ts, endWallClock: resolved.span.endAt)
                                        } label: {
                                            Label("从该句位置播放原音", systemImage: "play.circle")
                                                .font(.system(size: 12.5, weight: .medium))
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }
                        }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    HStack {
                        Spacer()
                        Button("查看完整转录") { showingFullTranscript = true }
                    }.padding(20)
                }
            }
        }
        .frame(width: 640, height: 540)
        .background(MoMoPalette.canvas)
        .onDisappear { citationPlayer.stop() }
        .task(id: retry) {
            state = .loading
            do {
                let result = try await model.readRecordingCitation(citation)
                try Task.checkCancellation()
                state = .loaded(result)
                if let chunks = try? await model.sourceAudioChunks(sourceID: result.source.id) {
                    citationPlayer.load(sourceID: result.source.id, chunks: chunks)
                }
            } catch is CancellationError { }
            catch { state = .failed(error.localizedDescription) }
        }
    }
}
