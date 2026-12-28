import Foundation

public struct ScheduledTask: Codable, Sendable, Equatable, Identifiable {
    public enum RunStatus: String, Sendable, Equatable {
        case running, completed, skipped, cancelled, failed, unknown
        public init(rawStatus: String) { self = Self(rawValue: rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .unknown }
    }

    public let id: String
    public var title, prompt, scheduleKind, time: String, weekdays: [Int], onceDate: String?, enabled: Bool
    public var nextRunAt: Double?, createdAt, updatedAt: Double, lastRunAt: Double?, lastRunStatus, lastRunSummary: String?, scheduleLabel: String

    public var runStatus: RunStatus? { lastRunStatus.flatMap { $0.isEmpty ? nil : RunStatus(rawStatus: $0) } }
    public var isRunning: Bool { runStatus == .running }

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
