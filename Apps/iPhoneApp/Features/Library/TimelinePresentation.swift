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
        TimelineSpineFormatting.compactDuration(seconds)
    }

    static func compactMinutes(_ minutes: Int) -> String {
        TimelineSpineFormatting.compactMinutes(minutes)
    }
}

struct TimelineDayAlertBanner: Equatable {
    let title: String
    let subtitle: String
    let isDisconnected: Bool
}

struct TimelineDayProjection {
    let anchorEnd: Date?
    let visibleWindows: [TimelineWindow]
    let earlyWindows: [TimelineWindow]
    let daytimeWindows: [TimelineWindow]
    let alertBanner: TimelineDayAlertBanner?
    let nextPendingDeadline: Date?
}

enum TimelineSpineEntry: Identifiable {
    case window(TimelineWindow)
    case alertPendingGroup(
        id: String,
        windows: [TimelineWindow],
        timeLabel: String,
        endTimeLabel: String?,
        statusLabel: String,
        trailingLabel: String?,
        timestamp: Date
    )
    case sun(kind: DaySunSummary.EventKind, timeLabel: String, timestamp: Date)
    case workout(id: String, timeLabel: String, timestamp: Date, symbolName: String, title: String, durationMinutes: Int)
    case exercise(minutes: Int, workoutCount: Int)

    var id: String {
        switch self {
        case .window(let w): return "window:\(w.id.key)"
        case .alertPendingGroup(let id, _, _, _, _, _, _): return id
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

    /// Minimum elapsed span required before showing a V2 vertical micro-tick end clock on the left rail.
    static let spanDisplayThreshold: TimeInterval = TimelineSpineFormatting.spanDisplayThreshold
    /// Freshly spoken pure-pending tail segments within this age render in L1 calm breathing state.
    static let liveTailThreshold: TimeInterval = 2 * 60
    /// Online pending tail segments stalled beyond this age escalate from L1 to L2 warm-orange alert.
    static let pendingStallThreshold: TimeInterval = 5 * 60

    /// Returns the latest wall-clock end timestamp of any readable transcribed paragraph in `window`.
    static func latestReadableEnd(in window: TimelineWindow) -> Date? {
        var latest: Date?
        for paragraph in window.paragraphs where paragraph.hasReadableText {
            let candidate = paragraph.audioSource?.endDate ?? paragraph.recordedAt
            if let existing = latest {
                if candidate > existing { latest = candidate }
            } else {
                latest = candidate
            }
        }
        return latest
    }

    /// Formats a V2 end-clock string when `end - start >= 5m` and start/end fall on different wall minutes.
    static func spanEndClock(start: Date, end: Date, offset: Int) -> String? {
        TimelineSpineFormatting.spanEndClock(
            startClock: TimelineDate.time(start, offset: offset),
            endClock: TimelineDate.time(end, offset: offset),
            elapsed: end.timeIntervalSince(start)
        )
    }

    /// V2 vertical micro-tick end clock for a transcript window: uses the latest readable utterance's
    /// real end time (never pending tail padding) so the user can tell at a glance what minute is done.
    static func spanEndClock(for window: TimelineWindow) -> String? {
        guard let endDate = latestReadableEnd(in: window) else { return nil }
        return spanEndClock(start: window.id.start, end: endDate, offset: window.id.timezoneOffset)
    }

    static func latestTranscribedEnd(in windows: [TimelineWindow]) -> Date? {
        windows.compactMap { window -> Date? in
            guard let readableEnd = latestReadableEnd(in: window) else { return nil }
            return window.state == .complete ? max(readableEnd, window.end) : readableEnd
        }.max()
    }

    static func isUnreadablePending(_ window: TimelineWindow) -> Bool {
        (window.state == .waitingForSync || window.state == .waitingForTranscription)
            && !window.paragraphs.contains(where: \.hasReadableText)
    }

    static func isPurePending(_ window: TimelineWindow) -> Bool {
        isUnreadablePending(window) && window.marks.isEmpty
    }

    /// Pure pending backfill windows ending at or before the latest transcribed end time belong to
    /// L0 silent self-healing and never appear as pending rows on the timeline.
    static func isHistoricalPendingBackfill(_ window: TimelineWindow, latestTranscribedEnd: Date?) -> Bool {
        guard let latestTranscribedEnd, isPurePending(window) else { return false }
        return window.end <= latestTranscribedEnd
    }

    /// Pure-pending windows classified as L0 (silent): historical backfill or likely-silent slices.
    static func isSilentPending(_ window: TimelineWindow, latestTranscribedEnd: Date?) -> Bool {
        guard isPurePending(window) else { return false }
        if window.isLikelySilentPending == true { return true }
        return isHistoricalPendingBackfill(window, latestTranscribedEnd: latestTranscribedEnd)
    }

    private static func classifyWindows(
        _ windows: [TimelineWindow],
        anchorEnd: Date?,
        isMacDisconnected: Bool,
        now: Date
    ) -> (primary: [TimelineWindow], alertPending: [TimelineWindow]) {
        var primary: [TimelineWindow] = []
        var alertPending: [TimelineWindow] = []
        primary.reserveCapacity(windows.count)
        for window in windows {
            if isSilentPending(window, latestTranscribedEnd: anchorEnd) {
                // L0: silent self-healing (historical backfill, internal holes, likely-silent slices).
                continue
            }
            if isPurePending(window) {
                let isStalled = now.timeIntervalSince(window.end) > pendingStallThreshold
                if isMacDisconnected || isStalled {
                    // L2: real disconnect or >5m stall — aggregate into a single calm alert row.
                    alertPending.append(window)
                } else {
                    // L1: freshly spoken live tail — calm neutral-gray breathing row.
                    primary.append(window)
                }
            } else {
                primary.append(window)
            }
        }
        return (primary, alertPending)
    }

    private static func effectiveDuration(for window: TimelineWindow) -> TimeInterval {
        let recorded = recordedDuration(window)
        let span = max(0, window.end.timeIntervalSince(window.id.start))
        return recorded > 0 ? recorded : span
    }

    static func alertStatusLabel(for alertPending: [TimelineWindow], isMacDisconnected: Bool) -> String {
        let hasWaitingForSync = alertPending.contains { $0.state == .waitingForSync }
        let allWaitingForSync = !alertPending.isEmpty && alertPending.allSatisfy { $0.state == .waitingForSync }
        if allWaitingForSync {
            return String(localized: "等待手表同步原音")
        }
        if hasWaitingForSync {
            return isMacDisconnected
                ? String(localized: "待同步与转录 · 等 Mac 连接")
                : String(localized: "等待同步与转录 · 处理较慢")
        }
        return isMacDisconnected
            ? String(localized: "已暂存手机 · 等 Mac 连接后转录")
            : String(localized: "等待转录 · 处理较慢")
    }

    private static func makeAlertBanner(
        for alertPending: [TimelineWindow],
        isMacDisconnected: Bool
    ) -> TimelineDayAlertBanner? {
        guard !alertPending.isEmpty else { return nil }
        let totalDuration = alertPending.reduce(0.0) { $0 + effectiveDuration(for: $1) }
        let compact = TimelineDate.compactDuration(totalDuration)
        let durationPrefix = compact.isEmpty ? "" : "\(compact) "
        let hasWaitingForSync = alertPending.contains { $0.state == .waitingForSync }
        let allWaitingForSync = alertPending.allSatisfy { $0.state == .waitingForSync }
        if allWaitingForSync {
            return TimelineDayAlertBanner(
                title: String(localized: "\(durationPrefix)手表原音待同步"),
                subtitle: String(localized: "靠近手表后会自动传到手机并继续转录"),
                isDisconnected: false
            )
        }
        if hasWaitingForSync {
            if isMacDisconnected {
                return TimelineDayAlertBanner(
                    title: String(localized: "Mac 暂未连接 · \(durationPrefix)原音待同步与转录"),
                    subtitle: String(localized: "已同步到手机的片段可先回听，恢复连接后自动按有声优先转录"),
                    isDisconnected: true
                )
            }
            return TimelineDayAlertBanner(
                title: String(localized: "\(durationPrefix)原音待同步与转录"),
                subtitle: String(localized: "已同步到手机的片段可先回听，完成后自动补全文字"),
                isDisconnected: false
            )
        }
        if isMacDisconnected {
            return TimelineDayAlertBanner(
                title: String(localized: "Mac 暂未连接 · \(durationPrefix)原音已安全暂存手机"),
                subtitle: String(localized: "恢复连接后自动按有声优先转录，现在也可回听原音"),
                isDisconnected: true
            )
        }
        return TimelineDayAlertBanner(
            title: String(localized: "\(durationPrefix)原音暂未完成转录"),
            subtitle: String(localized: "原音已安全保存在本机，完成后自动补全文字，现在也可回听原音"),
            isDisconnected: false
        )
    }

    /// Computes a single day's non-silent projection BEFORE early/daytime splitting so early folds,
    /// empty-day states, top L2 banners, and timeline spine rows stay 100% consistent.
    static func projectDay(
        windows: [TimelineWindow],
        earlyHour: Int,
        isMacDisconnected: Bool,
        now: Date = Date()
    ) -> TimelineDayProjection {
        let anchorEnd = latestTranscribedEnd(in: windows)
        let visible = windows.filter { !isSilentPending($0, latestTranscribedEnd: anchorEnd) }
        let early = visible.filter {
            TranscriptReadingBoundary.isEarly($0.id.start, offset: $0.id.timezoneOffset, hour: earlyHour)
        }
        let daytime = visible.filter {
            !TranscriptReadingBoundary.isEarly($0.id.start, offset: $0.id.timezoneOffset, hour: earlyHour)
        }
        let (_, alertPending) = classifyWindows(
            visible,
            anchorEnd: anchorEnd,
            isMacDisconnected: isMacDisconnected,
            now: now
        )
        var nextDeadline: Date?
        if !isMacDisconnected {
            for window in visible where isUnreadablePending(window) {
                for threshold in [liveTailThreshold, pendingStallThreshold] {
                    let candidate = window.end.addingTimeInterval(threshold)
                    guard candidate > now else { continue }
                    if let current = nextDeadline {
                        if candidate < current { nextDeadline = candidate }
                    } else {
                        nextDeadline = candidate
                    }
                }
            }
        }
        return TimelineDayProjection(
            anchorEnd: anchorEnd,
            visibleWindows: visible,
            earlyWindows: early,
            daytimeWindows: daytime,
            alertBanner: makeAlertBanner(for: alertPending, isMacDisconnected: isMacDisconnected),
            nextPendingDeadline: nextDeadline
        )
    }

    /// Top L2 warm-orange banner shown ONLY when Mac is truly disconnected or non-historical speech
    /// has been stalled >5m. Zero banners during normal live tail or silent historical backfill.
    static func alertBanner(
        windows: [TimelineWindow],
        isMacDisconnected: Bool,
        now: Date = Date()
    ) -> TimelineDayAlertBanner? {
        let anchorEnd = latestTranscribedEnd(in: windows)
        let (_, alertPending) = classifyWindows(windows, anchorEnd: anchorEnd, isMacDisconnected: isMacDisconnected, now: now)
        return makeAlertBanner(for: alertPending, isMacDisconnected: isMacDisconnected)
    }

    /// Merges chronological transcript windows with timed workouts and the day's solar anchors
    /// (sunrise & sunset positioned at their real wall-clock timestamps once `timestamp <= now`).
    /// Falls back to an all-day exercise row at the bottom only when the day has Exercise ring
    /// minutes without explicit HKWorkout entries.
    static func spineEntries(
        windows: [TimelineWindow],
        dayContext: TimelineDayContext?,
        isMacDisconnected: Bool = false,
        hasAnyWindows: Bool? = nil,
        anchorEnd: Date? = nil,
        now: Date = Date(),
        fallbackTimeZone: TimeZone = .current
    ) -> [TimelineSpineEntry] {
        let resolvedAnchorEnd = anchorEnd ?? latestTranscribedEnd(in: windows)
        let (primaryWindows, alertPending) = classifyWindows(
            windows,
            anchorEnd: resolvedAnchorEnd,
            isMacDisconnected: isMacDisconnected,
            now: now
        )
        let workouts = (dayContext?.exercise?.workouts ?? []).sorted(by: DayWorkoutItem.chronologicalOrder)
        let hasExercise = (dayContext?.exercise?.totalMinutes ?? 0) > 0 || !workouts.isEmpty
        let hasTimelineContent = (hasAnyWindows ?? (!primaryWindows.isEmpty || !alertPending.isEmpty)) || hasExercise || dayContext?.weather != nil
        let sunEvents = hasTimelineContent ? (dayContext?.sun?.occurredEvents(by: now) ?? []) : []

        var timed: [(timestamp: TimeInterval, priority: Int, order: Int, entry: TimelineSpineEntry)] = []
        timed.reserveCapacity(primaryWindows.count + workouts.count + sunEvents.count + (alertPending.isEmpty ? 0 : 1))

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

        let sortedAlerts = alertPending.sorted { $0.id.start < $1.id.start }
        if let earliestAlert = sortedAlerts.first,
           let latestAlert = sortedAlerts.max(by: { $0.end < $1.end }) {
            let totalDuration = sortedAlerts.reduce(0.0) { $0 + effectiveDuration(for: $1) }
            let compact = TimelineDate.compactDuration(totalDuration)
            let timeLabel = TimelineDate.time(earliestAlert.id.start, offset: earliestAlert.id.timezoneOffset)
            let endTimeLabel = spanEndClock(
                start: earliestAlert.id.start,
                end: latestAlert.end,
                offset: earliestAlert.id.timezoneOffset
            )
            let label = alertStatusLabel(for: sortedAlerts, isMacDisconnected: isMacDisconnected)
            timed.append((
                timestamp: earliestAlert.id.start.timeIntervalSince1970,
                priority: 2,
                order: primaryWindows.count,
                entry: .alertPendingGroup(
                    id: "alert-pending:\(earliestAlert.id.key):\(sortedAlerts.count)",
                    windows: sortedAlerts,
                    timeLabel: timeLabel,
                    endTimeLabel: endTimeLabel,
                    statusLabel: label,
                    trailingLabel: compact.isEmpty ? nil : compact,
                    timestamp: earliestAlert.id.start
                )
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
                return String(text.prefix(256)).replacingOccurrences(of: "\n", with: " ")
            }
        }
        switch window.state {
        case .waitingForTranscription, .waitingForSync: return ""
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

    static func trailingLabel(for window: TimelineWindow, status: String?, isStatusOnly: Bool) -> String? {
        if isStatusOnly {
            let compact = TimelineDate.compactDuration(effectiveDuration(for: window))
            return compact.isEmpty ? nil : compact
        }
        // Bug 3 fix: windows with readable text keep their speech duration instead of being
        // overwritten by an orange "等待转录" tag when internal backfill holes are still pending.
        let hasReadable = window.paragraphs.contains(where: \.hasReadableText)
        if hasReadable && window.state != .failed {
            guard window.speechDuration > 0 else { return nil }
            return TimelineDate.compactDuration(window.speechDuration)
        }
        if let status {
            return status
        }
        guard window.state == .complete, window.speechDuration > 0 else { return nil }
        return TimelineDate.compactDuration(window.speechDuration)
    }

    static func liveTailStatusLabel(for window: TimelineWindow, now: Date = Date()) -> String {
        let isFresh = now.timeIntervalSince(window.end) <= liveTailThreshold
        if window.state == .waitingForSync {
            return isFresh ? String(localized: "刚说完 · 同步中") : String(localized: "等待同步")
        }
        return isFresh ? String(localized: "刚说完 · 整理中") : String(localized: "正在整理文字")
    }

    static func explanation(_ window: TimelineWindow) -> String? {
        let hasReadable = window.paragraphs.contains(where: \.hasReadableText)
        switch statusKind(window) {
        case .waitingForSync:
            return hasReadable ? nil : String(localized: "还有原音尚未传到手机，已收到的文字和原音可以先查看。")
        case .pending:
            return hasReadable ? nil : String(localized: "原音已收到，将自动上传到 Mac 完成 Core ML 转录与声纹识别。")
        case .partialFailure, .failed:
            return String(localized: "部分文字未能生成，已有文字和原音会保留。")
        default:
            return nil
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
    var isMacDisconnected = false
    var now: Date = Date()

    var body: some View {
        let digest = TimelinePresentation.digest(window, summary: summary)
        let startClock = TimelineDate.time(window.id.start, offset: window.id.timezoneOffset)
        let endClock = TimelinePresentation.spanEndClock(for: window)
        let hasReadable = window.paragraphs.contains(where: \.hasReadableText)
        let isUnreadablePending = TimelinePresentation.isUnreadablePending(window)
        let resolvedTitle: String? = if let title = digest.title, !title.isEmpty {
            title
        } else if includeUTCOffset && !isUnreadablePending {
            TimelineDate.range(window.id, end: window.end, includeUTCOffset: true)
        } else {
            nil
        }
        let isStatusOnly = status != nil && resolvedTitle == nil && digest.lead.isEmpty
        let isPendingStatus = isStatusOnly && isUnreadablePending
        let isPendingAlert = isPendingStatus && (isMacDisconnected || now.timeIntervalSince(window.end) > TimelinePresentation.pendingStallThreshold)
        let rowStatusLabel: String? = if isPendingStatus {
            isPendingAlert
                ? TimelinePresentation.alertStatusLabel(for: [window], isMacDisconnected: isMacDisconnected)
                : TimelinePresentation.liveTailStatusLabel(for: window, now: now)
        } else if isStatusOnly {
            status
        } else {
            nil
        }
        let trailing = TimelinePresentation.trailingLabel(for: window, status: status, isStatusOnly: isStatusOnly)
        let showsStatusTrailing = !isStatusOnly && status != nil && (!hasReadable || window.state == .failed)
        return TimelineTranscriptSpineRow(
            timeLabel: startClock,
            endTimeLabel: endClock,
            title: resolvedTitle,
            lead: digest.lead,
            statusLabel: rowStatusLabel,
            statusTone: (isPendingStatus && !isPendingAlert) ? .live : .alert,
            trailingLabel: trailing,
            isStatusTrailing: showsStatusTrailing,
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
