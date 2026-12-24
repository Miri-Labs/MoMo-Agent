import SwiftUI
import MoMoAgentClient
import MoMoArchive
import MoMoContracts

enum TimelineDateRange: Equatable {
    case unknown, empty
    case known(ClosedRange<TimelineDay>)

    init(earliestDay: TimelineDay?, hasLoaded: Bool, latestDay: TimelineDay? = nil, today: TimelineDay = TimelineDay(Date())) {
        if !hasLoaded { self = .unknown }
        else if let earliestDay { self = .known(min(earliestDay, today)...max(today, latestDay ?? today)) }
        else { self = .empty }
    }

    var isUnknown: Bool { if case .unknown = self { true } else { false } }

    func canRequest(_ day: TimelineDay, today: TimelineDay = TimelineDay(Date())) -> Bool {
        switch self {
        case .unknown: return day <= today // Wait for the real lower bound before admitting navigation.
        case .empty: return day == today
        case .known(let bounds): return bounds.contains(day)
        }
    }
}

@MainActor
enum TimelineDate {
    private struct Clock: Hashable { let offset: Int; let seconds: Bool }
    private static var clocks: [Clock: DateFormatter] = [:]
    static func day(_ day: TimelineDay) -> String {
        let today = TimelineDay(Date())
        let prefix = day == today ? String(localized: "今天 · ") : day == today.adding(days: -1) ? String(localized: "昨天 · ") : ""
        let date = day.date()
        let style = Date.FormatStyle.dateTime.locale(AppLanguage.current.locale).month().day()
        let formatted = day.year == today.year ? date.formatted(style) : date.formatted(style.year())
        return prefix + formatted
    }

    static func monthWeekday(_ day: TimelineDay, calendar: Calendar = .current) -> String {
        let date = day.date(calendar: calendar)
        let locale = AppLanguage.current.locale
        let monthText = date.formatted(.dateTime.locale(locale).month(.abbreviated))
        let weekdayText = date.formatted(.dateTime.locale(locale).weekday(.abbreviated))
        return "\(monthText) · \(weekdayText)"
    }

    static func time(_ date: Date, offset: Int, seconds: Bool = false) -> String {
        let key = Clock(offset: offset, seconds: seconds)
        let formatter: DateFormatter
        if let cached = clocks[key] { formatter = cached }
        else {
            formatter = DateFormatter()
            formatter.locale = AppLanguage.current.locale
            formatter.timeZone = TimeZone(secondsFromGMT: offset)
            formatter.dateFormat = seconds ? "HH:mm:ss" : "HH:mm"
            if clocks.count >= 32 { clocks.removeAll(keepingCapacity: true) }
            clocks[key] = formatter
        }
        return formatter.string(from: date)
    }

    static func range(_ id: TimelineWindowID, end: Date, includeUTCOffset: Bool = true) -> String {
        let first = time(id.start, offset: id.timezoneOffset)
        let last = time(end, offset: id.timezoneOffset)
        let clock = first == last ? first : "\(first)–\(last)"
        return includeUTCOffset ? "\(clock) · \(utcOffset(id.timezoneOffset))" : clock
    }

    nonisolated static func repeatedClockRanges(in windows: [TimelineWindow]) -> Set<TimelineWindowID> {
        // The archive stores capture offsets, not zone identifiers. Compare recorded wall
        // minutes instead of guessing a historical zone from the phone's current settings.
        guard Set(windows.map(\.id.timezoneOffset)).count > 1 else { return [] }
        let local = windows.map { window in
            (id: window.id,
             first: floor((window.id.start.timeIntervalSince1970 + Double(window.id.timezoneOffset)) / 60),
             last: floor((window.end.timeIntervalSince1970 + Double(window.id.timezoneOffset)) / 60))
        }.sorted { $0.first < $1.first }
        var repeated: Set<TimelineWindowID> = []
        // Forward: an earlier interval reaches this start. Backward: a later start
        // lies within this interval. Two maxima suffice to exclude the current offset.
        for backward in [false, true] {
            var maxima: [(offset: Int, value: Double)] = []
            for index in local.indices {
                let value = local[backward ? local.count - 1 - index : index]
                let threshold = backward ? -value.last : value.first
                if let other = maxima.first(where: { $0.offset != value.id.timezoneOffset }), other.value >= threshold {
                    repeated.insert(value.id)
                }
                let candidate = backward ? -value.first : value.last
                if let existing = maxima.firstIndex(where: { $0.offset == value.id.timezoneOffset }) {
                    maxima[existing].value = max(maxima[existing].value, candidate)
                } else {
                    maxima.append((value.id.timezoneOffset, candidate))
                }
                maxima.sort { $0.value > $1.value }
                if maxima.count > 2 { maxima.removeLast() }
            }
        }
        return repeated
    }

    private static func utcOffset(_ offset: Int) -> String {
        let magnitude = abs(offset)
        let result = String(format: "UTC%@%02d:%02d", offset < 0 ? "−" : "+", magnitude / 3_600, magnitude % 3_600 / 60)
        return magnitude % 60 == 0 ? result : result + String(format: ":%02d", magnitude % 60)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return String(localized: "\(max(1, Int(seconds.rounded()))) 秒") }
        let totalMinutes = Int((seconds / 60).rounded())
        if totalMinutes < 60 { return String(localized: "\(totalMinutes) 分钟") }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if minutes == 0 { return String(localized: "\(hours) 小时") }
        return String(localized: "\(hours) 小时 \(minutes) 分钟")
    }

    static func compactDuration(_ seconds: TimeInterval) -> String {
        guard seconds > 0 else { return "" }
        if seconds < 60 { return "\(max(1, Int(seconds.rounded())))s" }
        let totalMinutes = Int((seconds / 60).rounded())
        return compactMinutes(totalMinutes)
    }

    static func compactMinutes(_ minutes: Int) -> String {
        guard minutes > 0 else { return "" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let mins = minutes % 60
        return mins == 0 ? "\(hours)h" : String(format: "%dh%02dm", hours, mins)
    }

    static func liveDuration(_ seconds: TimeInterval) -> String {
        let totalSeconds = max(1, Int(seconds.rounded(.up)))
        if totalSeconds < 60 {
            return String(localized: "\(totalSeconds) 秒")
        }
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(localized: "\(hours) 小时 \(minutes) 分 \(String(format: "%02d", secs)) 秒")
        }
        return String(localized: "\(minutes) 分 \(String(format: "%02d", secs)) 秒")
    }
}

enum HistoricalBackfillDisplay: Equatable {
    case flat
    case collapsed
    case expanded
}

enum TimelineSpineEntry: Identifiable {
    case window(TimelineWindow)
    case backfillGroup(id: String, timeLabel: String, count: Int, totalDuration: TimeInterval, timestamp: Date)
    case sun(kind: DaySunSummary.EventKind, timeLabel: String, timestamp: Date)
    case workout(id: String, timeLabel: String, timestamp: Date, symbolName: String, title: String, durationMinutes: Int)
    case exercise(minutes: Int, workoutCount: Int)

    var id: String {
        switch self {
        case .window(let w): return "window:\(w.id.key)"
        case .backfillGroup(let id, _, _, _, _): return id
        case .sun(let kind, _, let date): return "\(kind.rawValue):\(Int(date.timeIntervalSince1970))"
        case .workout(let id, _, _, _, _, _): return id
        case .exercise(let minutes, _): return "exercise:\(minutes)"
        }
    }
}

@MainActor
enum TimelinePresentation {
    static func activity(_ intervals: [DateInterval], from start: Date, to end: Date, count: Int) -> [Double] {
        let duration = end.timeIntervalSince(start)
        guard count > 0, duration.isFinite, duration > 0 else { return [] }
        let step = duration / Double(count)
        var edges = [Double](repeating: 0, count: count)
        var fullBins = [Double](repeating: 0, count: count + 1)
        for interval in intervals {
            let lower = max(0, min(duration, interval.start.timeIntervalSince(start))) / step
            let upper = max(0, min(duration, interval.end.timeIntervalSince(start))) / step
            guard upper > lower else { continue }
            let first = min(count - 1, Int(lower)), last = min(count - 1, Int(upper))
            if first == last { edges[first] += upper - lower }
            else {
                edges[first] += Double(first + 1) - lower
                edges[last] += upper - Double(last)
                fullBins[first + 1] += 1
                fullBins[last] -= 1
            }
        }
        var full = 0.0
        return edges.indices.map { index in
            full += fullBins[index]
            return min(1, max(0, edges[index] + full))
        }
    }

    static func digest(_ window: TimelineWindow, summary: String?) -> MarkdownDocument.SummaryDigest {
        if window.canSummarize, let summary {
            let parsed = MarkdownDocument.summaryDigest(summary)
            if parsed.title != nil || !parsed.lead.isEmpty {
                return parsed
            }
        }
        let fallback = preview(window, summary: nil)
        return MarkdownDocument.SummaryDigest(title: nil, lead: fallback)
    }

    static func speakerSummary(_ window: TimelineWindow) -> String? {
        var names: [String] = []
        var seen = Set<String>()
        for paragraph in window.paragraphs where paragraph.hasReadableText {
            guard let raw = paragraph.speaker?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            if seen.insert(raw).inserted {
                names.append(raw)
                if names.count == 4 { break }
            }
        }
        guard !names.isEmpty else { return nil }
        return names.joined(separator: "、")
    }

    /// Merges chronological transcript windows with timed workouts and the day's solar anchors
    /// (sunrise & sunset positioned at their real wall-clock timestamps once `timestamp <= now`).
    /// Falls back to an all-day exercise row at the bottom only when the day has Exercise ring
    /// minutes without explicit HKWorkout entries.
    static func isHistoricalPendingBackfill(_ window: TimelineWindow, latestTranscribedStart: Date?) -> Bool {
        guard let latestTranscribedStart else { return false }
        guard window.state == .waitingForSync || window.state == .waitingForTranscription else { return false }
        guard window.marks.isEmpty, !window.paragraphs.contains(where: \.hasReadableText) else { return false }
        return window.end <= latestTranscribedStart
    }

    static func spineEntries(
        windows: [TimelineWindow],
        dayContext: TimelineDayContext?,
        historicalBackfillDisplay: HistoricalBackfillDisplay = .flat,
        hasAnyWindows: Bool? = nil,
        now: Date = Date(),
        fallbackTimeZone: TimeZone = .current
    ) -> [TimelineSpineEntry] {
        let workouts = (dayContext?.exercise?.workouts ?? []).sorted(by: DayWorkoutItem.chronologicalOrder)
        let hasExercise = (dayContext?.exercise?.totalMinutes ?? 0) > 0 || !workouts.isEmpty
        let hasTimelineContent = (hasAnyWindows ?? !windows.isEmpty) || hasExercise || dayContext?.weather != nil
        let sunEvents = hasTimelineContent ? (dayContext?.sun?.occurredEvents(by: now) ?? []) : []

        let latestTranscribedStart: Date? = historicalBackfillDisplay != .flat
            ? windows.filter { $0.paragraphs.contains(where: \.hasReadableText) }.map(\.id.start).max()
            : nil
        var primaryWindows: [TimelineWindow] = []
        var historicalBackfill: [TimelineWindow] = []
        if historicalBackfillDisplay != .flat, latestTranscribedStart != nil {
            primaryWindows.reserveCapacity(windows.count)
            for window in windows {
                if isHistoricalPendingBackfill(window, latestTranscribedStart: latestTranscribedStart) {
                    historicalBackfill.append(window)
                } else {
                    primaryWindows.append(window)
                }
            }
        } else {
            primaryWindows = windows
        }
        let showExpandedBackfill = historicalBackfillDisplay == .expanded

        var timed: [(timestamp: TimeInterval, priority: Int, order: Int, entry: TimelineSpineEntry)] = []
        timed.reserveCapacity(
            primaryWindows.count
                + workouts.count
                + sunEvents.count
                + (historicalBackfill.isEmpty ? 0 : 1 + (showExpandedBackfill ? historicalBackfill.count : 0))
        )

        for (idx, event) in sunEvents.enumerated() {
            let offset = dayContext?.sun?.timezoneOffsetSeconds
                ?? fallbackTimeZone.secondsFromGMT(for: event.timestamp)
            timed.append((
                timestamp: event.timestamp.timeIntervalSince1970,
                priority: 0,
                order: idx,
                entry: .sun(
                    kind: event.kind,
                    timeLabel: TimelineDate.time(event.timestamp, offset: offset),
                    timestamp: event.timestamp
                )
            ))
        }

        for (idx, workout) in workouts.enumerated() {
            let offset = workout.timezoneOffsetSeconds
                ?? fallbackTimeZone.secondsFromGMT(for: workout.startAt)
            timed.append((
                timestamp: workout.startAt.timeIntervalSince1970,
                priority: 1,
                order: idx,
                entry: .workout(
                    id: "workout:\(Int(workout.startAt.timeIntervalSince1970)):\(idx)",
                    timeLabel: TimelineDate.time(workout.startAt, offset: offset),
                    timestamp: workout.startAt,
                    symbolName: workout.symbolName,
                    title: workout.displayTitle,
                    durationMinutes: workout.durationMinutes
                )
            ))
        }

        for (idx, window) in primaryWindows.enumerated() {
            timed.append((
                timestamp: window.id.start.timeIntervalSince1970,
                priority: 2,
                order: idx,
                entry: .window(window)
            ))
        }

        if let earliestBackfill = historicalBackfill.min(by: { $0.id.start < $1.id.start }) {
            let totalDuration = historicalBackfill.reduce(0.0) { $0 + max(0, $1.end.timeIntervalSince($1.id.start)) }
            let timeLabel = TimelineDate.time(earliestBackfill.id.start, offset: earliestBackfill.id.timezoneOffset)
            timed.append((
                timestamp: earliestBackfill.id.start.timeIntervalSince1970,
                priority: 2,
                order: -1,
                entry: .backfillGroup(
                    id: "backfill:\(earliestBackfill.id.key):\(historicalBackfill.count)",
                    timeLabel: timeLabel,
                    count: historicalBackfill.count,
                    totalDuration: totalDuration,
                    timestamp: earliestBackfill.id.start
                )
            ))
            if showExpandedBackfill {
                for (idx, window) in historicalBackfill.enumerated() {
                    timed.append((
                        timestamp: window.id.start.timeIntervalSince1970,
                        priority: 2,
                        order: primaryWindows.count + idx,
                        entry: .window(window)
                    ))
                }
            }
        }

        timed.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.order < rhs.order
        }

        var entries = timed.map(\.entry)
        if let exercise = dayContext?.exercise, exercise.workouts.isEmpty, exercise.totalMinutes > 0 {
            entries.append(.exercise(minutes: exercise.totalMinutes, workoutCount: exercise.workoutCount))
        }

        return entries
    }

    static func preview(_ window: TimelineWindow, summary: String?) -> String {
        if window.canSummarize, let summary {
            let preview = MarkdownDocument.plainTextPreview(summary)
            if !preview.isEmpty { return preview }
        }
        let readable = window.paragraphs.filter(\.hasReadableText)
        if !readable.isEmpty {
            // For long still-active unsummarized events, show recent tail speech instead of 2-hour-old opening lines.
            let useTail = !window.isFinal
                && window.end.timeIntervalSince(window.id.start) >= 15 * 60
                && readable.count >= 6
            let sourceParagraphs: [TimelineParagraph] = useTail ? Array(readable.suffix(4)) : readable
            var text = ""
            for paragraph in sourceParagraphs {
                if !text.isEmpty { text += "  " }
                text += paragraph.text.prefix(max(0, 256 - text.count))
                if text.count >= 256 { break }
            }
            if !text.isEmpty {
                let normalized = String(text.prefix(256)).replacingOccurrences(of: "\n", with: " ")
                return useTail ? String(localized: "最新 · \(normalized)") : normalized
            }
        }
        switch window.state {
        case .waitingForTranscription: return ""
        case .waitingForSync: return String(localized: "原音同步后会自动转录。")
        case .failed: return String(localized: "暂未生成文字，原音仍保留。")
        case .complete:
            return window.speechDuration > 0 ? String(localized: "这段有语音，可回听原音。") : String(localized: "未识别到语音")
        }
    }

    private enum PreparationStatus {
        case partialFailure, failed, waitingForSync, pending
        var title: String {
            switch self {
            case .partialFailure: String(localized: "部分未完成")
            case .failed: String(localized: "未能整理")
            case .waitingForSync: String(localized: "等待同步")
            case .pending: String(localized: "等待转录")
            }
        }
    }

    static func status(_ window: TimelineWindow) -> String? {
        statusKind(window)?.title
    }

    private static func statusKind(_ window: TimelineWindow) -> PreparationStatus? {
        switch window.state {
        case .failed: return window.paragraphs.contains(where: \.hasReadableText) ? .partialFailure : .failed
        case .waitingForSync: return .waitingForSync
        case .complete: return nil
        case .waitingForTranscription: return .pending
        }
    }

    static func recordedDuration(_ window: TimelineWindow) -> TimeInterval {
        window.sources.reduce(0.0) { total, source in
            guard source.timebaseHz > 0 else { return total }
            return total + max(0, Double(source.frames.count) / source.timebaseHz)
        }
    }

    static func explanation(_ window: TimelineWindow) -> String? {
        switch statusKind(window) {
        case .waitingForSync: String(localized: "还有原音尚未传到手机，已收到的文字和原音可以先查看。")
        case .pending: String(localized: "原音已收到，将自动上传到 Mac 完成 Core ML 转录与声纹识别。")
        case .partialFailure, .failed: String(localized: "部分文字未能生成，已有文字和原音会保留。")
        default: nil
        }
    }
}

struct TimelineRow: View {
    let window: TimelineWindow
    let summary: String?
    let status: String?
    let connected: Bool
    var continuesFromPrevious = false
    var includeUTCOffset = false

    var body: some View {
        let digest = TimelinePresentation.digest(window, summary: summary)
        let startClock = TimelineDate.time(window.id.start, offset: window.id.timezoneOffset)
        let endClock = TimelineDate.time(window.end, offset: window.id.timezoneOffset)
        let spanSeconds = window.end.timeIntervalSince(window.id.start)
        let showEndSpan = spanSeconds >= 15 * 60 && endClock != startClock
        let resolvedTitle: String? = if let title = digest.title, !title.isEmpty {
            title
        } else if includeUTCOffset {
            TimelineDate.range(window.id, end: window.end, includeUTCOffset: true)
        } else {
            nil
        }
        let isStatusOnly = status != nil && resolvedTitle == nil && digest.lead.isEmpty
        let trailing: String? = {
            if isStatusOnly {
                if showEndSpan {
                    return String(localized: "至 \(endClock)")
                }
                let recordedSeconds = TimelinePresentation.recordedDuration(window)
                let durationSeconds = recordedSeconds > 0 ? recordedSeconds : max(0, spanSeconds)
                let compact = TimelineDate.compactDuration(durationSeconds)
                return compact.isEmpty ? nil : compact
            }
            if let status {
                return showEndSpan ? String(localized: "\(status) · 至 \(endClock)") : status
            }
            guard window.state == .complete else { return nil }
            if showEndSpan {
                let dur = window.speechDuration > 0
                    ? TimelineDate.compactDuration(window.speechDuration)
                    : TimelineDate.compactDuration(spanSeconds)
                return dur.isEmpty ? String(localized: "至 \(endClock)") : String(localized: "至 \(endClock) · \(dur)")
            }
            if window.speechDuration > 0 {
                return TimelineDate.compactDuration(window.speechDuration)
            }
            return nil
        }()
        return TimelineTranscriptSpineRow(
            timeLabel: startClock,
            title: resolvedTitle,
            lead: digest.lead,
            statusLabel: isStatusOnly ? status : nil,
            trailingLabel: trailing,
            isStatusTrailing: !isStatusOnly && status != nil,
            speakersText: TimelinePresentation.speakerSummary(window),
            markCount: window.marks.count,
            connected: connected,
            continuesFromPrevious: continuesFromPrevious,
            canvasColor: MoMoPalette.canvas,
            bottomSpacing: 22
        )
    }
}

@MainActor
enum RecordingDatePresentation {
    static func day(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let target = TimelineDay(date, calendar: calendar)
        let today = TimelineDay(now, calendar: calendar)
        if target == today { return String(localized: "今天") }
        if target == today.adding(days: -1) { return String(localized: "昨天") }
        return target.date(calendar: calendar).formatted(.dateTime.locale(AppLanguage.current.locale).year().month().day())
    }

    static func title(_ date: Date, offset: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: offset) ?? .gmt
        let target = TimelineDay(date, calendar: calendar)
        return "\(TimelineDate.day(target)) \(TimelineDate.time(date, offset: offset))"
    }

    static func title(_ date: Date) -> String {
        "\(day(date)) \(date.formatted(.dateTime.hour().minute()))"
    }
}
