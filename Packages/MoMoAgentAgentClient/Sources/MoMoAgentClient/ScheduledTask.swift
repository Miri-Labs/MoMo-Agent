import Foundation

public struct ScheduledTask: Codable, Sendable, Equatable, Identifiable {
    public enum RunStatus: String, Sendable, Equatable {
        case running, completed, skipped, cancelled, failed, unknown
        public init(rawStatus: String) { self = Self(rawValue: rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .unknown }
    }

    public let id: String
    public var title, prompt, scheduleKind, time: String, weekdays: [Int], onceDate: String?, enabled: Bool
    public var nextRunAt: Double?, createdAt, updatedAt: Double, lastRunAt: Double?, lastRunStatus, lastRunSummary: String?, scheduleLabel: String

    public enum NextRunBucket: Sendable, Equatable {
        case today(String)
        case tomorrow(String)
        case date(String)
    }

    public var runStatus: RunStatus? { lastRunStatus.flatMap { $0.isEmpty ? nil : RunStatus(rawStatus: $0) } }
    public var isRunning: Bool { runStatus == .running }
    public var isOnce: Bool {
        scheduleKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "once"
    }

    /// Parses the local scheduled fire date for a one-time task from `onceDate` (`YYYY-MM-DD`) and `time` (`HH:MM`).
    public func scheduledOnceDate(calendar: Calendar = .current) -> Date? {
        guard isOnce, let onceDate else { return nil }
        let dateParts = onceDate.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        let timeParts = time.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard dateParts.count == 3, timeParts.count == 2,
              let year = Int(dateParts[0]), let month = Int(dateParts[1]), let day = Int(dateParts[2]),
              let hour = Int(timeParts[0]), let minute = Int(timeParts[1]) else {
            return nil
        }
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))
    }

    /// A one-time reminder whose slot passed without firing (e.g. Mac slept past the grace window),
    /// leaving it disabled with `nextRunAt == nil` and `lastRunStatus == nil`.
    public func isExpiredOnce(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard isOnce, !enabled, nextRunAt == nil, runStatus == nil,
              let scheduled = scheduledOnceDate(calendar: calendar) else {
            return false
        }
        return scheduled <= now
    }

    /// A one-time reminder that has finished (completed, skipped, cancelled) or expired past its
    /// scheduled slot without a remaining run, and therefore no longer belongs in the active list.
    public func isFinishedOnce(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard isOnce, !enabled else { return false }
        switch runStatus {
        case .completed, .skipped, .cancelled:
            return true
        case nil:
            return isExpiredOnce(now: now, calendar: calendar)
        case .running, .failed, .unknown:
            return false
        }
    }

    public var isFinishedOnce: Bool { isFinishedOnce() }

    /// Whether the enabled switch can meaningfully schedule or pause this task.
    /// Recurring tasks can always toggle; disabled one-time tasks can only re-enable while upcoming.
    public func canToggle(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard isOnce else { return true }
        if enabled { return true }
        return !isFinishedOnce(now: now, calendar: calendar) && !isRunning && runStatus != .failed
    }

    public var canToggle: Bool { canToggle() }

    /// Classifies `nextRunAt` into a compact display bucket relative to `now`.
    /// Returns `nil` when disabled, running, missing/stale, or for non-near one-time tasks
    /// whose `scheduleLabel` already carries the full date and time.
    public func nextRunBucket(now: Date = Date(), calendar: Calendar = .current) -> NextRunBucket? {
        guard enabled, !isRunning, let nextTs = nextRunAt, nextTs > 0 else {
            return nil
        }
        let nextDate = Date(timeIntervalSince1970: nextTs)
        let startOfToday = calendar.startOfDay(for: now)
        guard nextDate > now.addingTimeInterval(-60), nextDate >= startOfToday else { return nil }
        let hm = calendar.dateComponents([.hour, .minute], from: nextDate)
        let hhmm = String(format: "%02d:%02d", hm.hour ?? 0, hm.minute ?? 0)
        if calendar.isDate(nextDate, inSameDayAs: now) {
            return .today(hhmm)
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday),
           calendar.isDate(nextDate, inSameDayAs: tomorrow) {
            return .tomorrow(hhmm)
        }
        if isOnce {
            return nil
        }
        let md = calendar.dateComponents([.month, .day], from: nextDate)
        guard let month = md.month, let day = md.day else { return nil }
        return .date("\(month)/\(day) \(hhmm)")
    }

    public init(id: String, title: String, prompt: String, scheduleKind: String = "daily", time: String = "22:00",
                weekdays: [Int] = [], onceDate: String? = nil, enabled: Bool = true, nextRunAt: Double? = nil,
                createdAt: Double = 0, updatedAt: Double = 0, lastRunAt: Double? = nil, lastRunStatus: String? = nil,
                lastRunSummary: String? = nil, scheduleLabel: String? = nil) {
        self.id = id; self.title = title; self.prompt = prompt; self.scheduleKind = scheduleKind; self.time = time
        self.weekdays = weekdays; self.onceDate = onceDate; self.enabled = enabled; self.nextRunAt = nextRunAt
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.lastRunAt = lastRunAt
        self.lastRunStatus = lastRunStatus; self.lastRunSummary = lastRunSummary; self.scheduleLabel = scheduleLabel ?? time
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); title = try c.decode(String.self, forKey: .title)
        prompt = try c.decode(String.self, forKey: .prompt); scheduleKind = try c.decodeIfPresent(String.self, forKey: .scheduleKind) ?? "daily"
        time = try c.decodeIfPresent(String.self, forKey: .time) ?? "22:00"
        weekdays = try c.decodeIfPresent([Int].self, forKey: .weekdays) ?? []
        onceDate = try c.decodeIfPresent(String.self, forKey: .onceDate); enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        nextRunAt = try c.decodeIfPresent(Double.self, forKey: .nextRunAt)
        createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        lastRunAt = try c.decodeIfPresent(Double.self, forKey: .lastRunAt)
        lastRunStatus = try c.decodeIfPresent(String.self, forKey: .lastRunStatus)
        lastRunSummary = try c.decodeIfPresent(String.self, forKey: .lastRunSummary)
        scheduleLabel = try c.decodeIfPresent(String.self, forKey: .scheduleLabel) ?? time
    }

    enum CodingKeys: String, CodingKey {
        case id, title, prompt, time, weekdays, enabled, scheduleKind = "schedule_kind", onceDate = "once_date"
        case nextRunAt = "next_run_at", createdAt = "created_at", updatedAt = "updated_at", lastRunAt = "last_run_at"
        case lastRunStatus = "last_run_status", lastRunSummary = "last_run_summary", scheduleLabel = "schedule_label"
    }
}

public struct ScheduledTaskRunReceipt: Codable, Sendable, Equatable {
    public let runID, taskID, state: String, startedAt: Double
    enum CodingKeys: String, CodingKey { case runID = "run_id", taskID = "task_id", state, startedAt = "started_at" }
}

extension AgentClient {
    public func scheduledTasks(timeout: TimeInterval = 12) async throws -> [ScheduledTask] {
        struct Envelope: Decodable { let tasks: [ScheduledTask] }
        return try await decode(Envelope.self, path: ["momo", "v1", "scheduled-tasks"], timeout: timeout).tasks
    }

    public func toggleScheduledTask(id: String, enabled: Bool, timeout: TimeInterval = 15) async throws -> ScheduledTask {
        struct Envelope: Decodable { let task: ScheduledTask }
        return try await postJSON(Envelope.self, path: ["momo", "v1", "scheduled-tasks", id, "toggle"], json: ["enabled": enabled], timeout: timeout).task
    }

    public func deleteScheduledTask(id: String, timeout: TimeInterval = 15) async throws {
        _ = try await request(path: ["momo", "v1", "scheduled-tasks", id, "delete"], method: "POST", body: Data("{}".utf8), timeout: timeout)
    }

    public func runScheduledTask(id: String, timeout: TimeInterval = 15) async throws -> ScheduledTaskRunReceipt {
        struct Envelope: Decodable { let run: ScheduledTaskRunReceipt }
        return try await decode(Envelope.self, path: ["momo", "v1", "scheduled-tasks", id, "run"], method: "POST", body: Data("{}".utf8), timeout: timeout).run
    }
}
