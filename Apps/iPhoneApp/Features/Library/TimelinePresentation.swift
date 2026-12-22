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

    static func yearDay(_ day: TimelineDay, calendar: Calendar = .current) -> String {
        let date = day.date(calendar: calendar)
        let ordinal = calendar.ordinality(of: .day, in: .year, for: date) ?? 1
        let currentYear = calendar.component(.year, from: Date())
        if day.year == currentYear {
            return String(localized: "今年第 \(ordinal) 天")
        }
        return String(localized: "\(day.year) 年第 \(ordinal) 天")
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

enum TimelineSpineEntry: Identifiable {
    case window(TimelineWindow)
    case sunset(timeLabel: String, timestamp: Date)
    case workout(id: String, timeLabel: String, timestamp: Date, symbolName: String, title: String, durationMinutes: Int)
    case exercise(minutes: Int, workoutCount: Int)

    var id: String {
        switch self {
        case .window(let w): return "window:\(w.id.key)"
        case .sunset(_, let date): return "sunset:\(Int(date.timeIntervalSince1970))"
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

    /// Merges chronological transcript windows with timed workouts and the day's sunset anchor
    /// (each positioned at its real wall-clock timestamp). Falls back to an all-day exercise row at
    /// the bottom only when the day has Exercise ring minutes without explicit HKWorkout entries.
    static func spineEntries(
        windows: [TimelineWindow],
        dayContext: TimelineDayContext?,
        fallbackTimeZone: TimeZone = .current
    ) -> [TimelineSpineEntry] {
        let workouts = (dayContext?.exercise?.workouts ?? []).sorted(by: DayWorkoutItem.chronologicalOrder)
        let hasExercise = (dayContext?.exercise?.totalMinutes ?? 0) > 0 || !workouts.isEmpty
        let sunsetDate = dayContext?.sun?.sunset
        let showSunset = sunsetDate != nil && (!windows.isEmpty || hasExercise || dayContext?.weather != nil)

        var timed: [(timestamp: TimeInterval, priority: Int, order: Int, entry: TimelineSpineEntry)] = []
        timed.reserveCapacity(windows.count + workouts.count + (showSunset ? 1 : 0))

        if showSunset, let sunset = sunsetDate {
            let sunsetOffset = dayContext?.sun?.timezoneOffsetSeconds
                ?? fallbackTimeZone.secondsFromGMT(for: sunset)
            timed.append((
                timestamp: sunset.timeIntervalSince1970,
                priority: 0,
                order: 0,
                entry: .sunset(
                    timeLabel: TimelineDate.time(sunset, offset: sunsetOffset),
                    timestamp: sunset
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

        for (idx, window) in windows.enumerated() {
            timed.append((
                timestamp: window.id.start.timeIntervalSince1970,
                priority: 2,
                order: idx,
                entry: .window(window)
            ))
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
        var text = ""
        for paragraph in window.paragraphs where paragraph.hasReadableText {
            if !text.isEmpty { text += "  " }
            text += paragraph.text.prefix(max(0, 256 - text.count))
            if text.count >= 256 { break }
        }
        if !text.isEmpty { return String(text.prefix(256)).replacingOccurrences(of: "\n", with: " ") }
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
        let trailing: String? = if let status {
            status
        } else if window.speechDuration > 0, window.state == .complete {
            TimelineDate.compactDuration(window.speechDuration)
        } else {
            nil
        }
        let resolvedTitle: String? = if let title = digest.title, !title.isEmpty {
            title
        } else if includeUTCOffset {
            TimelineDate.range(window.id, end: window.end, includeUTCOffset: true)
        } else {
            nil
        }
        return TimelineTranscriptSpineRow(
            timeLabel: startClock,
            title: resolvedTitle,
            lead: digest.lead,
            trailingLabel: trailing,
            isStatusTrailing: status != nil,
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
