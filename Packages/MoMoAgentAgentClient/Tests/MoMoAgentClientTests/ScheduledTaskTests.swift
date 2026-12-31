import Foundation
import XCTest
@testable import MoMoAgentClient

final class ScheduledTaskTests: XCTestCase {
    private final class StubTransport: AgentTransport, @unchecked Sendable {
        var handler: @Sendable (URLRequest) -> (Int, Data)
        var captured: [URLRequest] = []
        private let lock = NSLock()

        init(handler: @escaping @Sendable (URLRequest) -> (Int, Data)) {
            self.handler = handler
        }

        func open(_ request: URLRequest) async throws -> AgentByteStream? {
            lock.withLock { captured.append(request) }
            let (status, body) = handler(request)
            return AgentByteStream(
                status: status,
                contentType: "application/json",
                retryAfter: nil,
                chunks: AsyncThrowingStream { continuation in
                    continuation.yield(body)
                    continuation.finish()
                },
                cancel: {}
            )
        }
    }

    func testDecodesFullAndMinimalScheduledTaskAndTypedRunStatus() throws {
        let fullJSON = """
        {
          "id": "st_abc123",
          "title": "晚间承诺与思考复盘",
          "prompt": "结合今天的录音整理答应别人的事",
          "schedule_kind": "daily",
          "time": "22:00",
          "weekdays": [],
          "once_date": null,
          "enabled": true,
          "next_run_at": 1700090000.0,
          "created_at": 1700000000.0,
          "updated_at": 1700000000.0,
          "last_run_at": 1700003600.0,
          "last_run_status": "completed",
          "last_run_summary": "已整理 2 项承诺",
          "schedule_label": "每天 22:00"
        }
        """
        let full = try JSONDecoder().decode(ScheduledTask.self, from: Data(fullJSON.utf8))
        XCTAssertEqual(full.id, "st_abc123")
        XCTAssertEqual(full.time, "22:00")
        XCTAssertEqual(full.scheduleLabel, "每天 22:00")
        XCTAssertEqual(full.runStatus, .completed)
        XCTAssertFalse(full.isRunning)
        XCTAssertTrue(full.enabled)

        XCTAssertEqual(ScheduledTask.RunStatus(rawStatus: "cancelled"), .cancelled)
        XCTAssertEqual(ScheduledTask.RunStatus(rawStatus: "RUNNING"), .running)
        XCTAssertEqual(ScheduledTask.RunStatus(rawStatus: "weird"), .unknown)

        let minimalJSON = """
        {
          "id": "st_min",
          "title": "极简任务",
          "prompt": "写一封信"
        }
        """
        let minimal = try JSONDecoder().decode(ScheduledTask.self, from: Data(minimalJSON.utf8))
        XCTAssertEqual(minimal.id, "st_min")
        XCTAssertEqual(minimal.time, "22:00")
        XCTAssertEqual(minimal.scheduleLabel, "22:00")
        XCTAssertNil(minimal.runStatus)
        XCTAssertTrue(minimal.enabled)
    }

    func testAgentClientScheduledTaskEndpoints() async throws {
        let taskJSON = """
        {"id":"st_1","title":"睡前来信","prompt":"写一封信","schedule_kind":"daily","time":"23:00","enabled":true,"schedule_label":"每天 23:00"}
        """
        let pausedJSON = """
        {"id":"st_1","title":"睡前来信","prompt":"写一封信","schedule_kind":"daily","time":"23:00","enabled":false,"schedule_label":"每天 23:00"}
        """
        let transport = StubTransport { req in
            let path = req.url?.path ?? ""
            if path == "/momo/v1/scheduled-tasks" {
                return (200, Data("{\"tasks\":[\(taskJSON)]}".utf8))
            }
            if path == "/momo/v1/scheduled-tasks/st_1/toggle" {
                return (200, Data("{\"task\":\(pausedJSON)}".utf8))
            }
            if path == "/momo/v1/scheduled-tasks/st_1/run" {
                return (202, Data("{\"ok\":true,\"run\":{\"run_id\":\"sched-st_1-manual-1\",\"task_id\":\"st_1\",\"state\":\"running\",\"started_at\":1700000000.0}}".utf8))
            }
            if path == "/momo/v1/scheduled-tasks/st_1/delete" {
                return (200, Data("{\"ok\":true,\"deleted\":\"st_1\"}".utf8))
            }
            return (404, Data("{\"error\":{\"code\":\"not_found\",\"message\":\"nope\"}}".utf8))
        }

        let client = try AgentClient(
            baseURL: URL(string: "http://127.0.0.1:8788")!,
            credential: "secret",
            assistantID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            transport: transport
        )

        let list = try await client.scheduledTasks()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].id, "st_1")

        let toggled = try await client.toggleScheduledTask(id: "st_1", enabled: false)
        XCTAssertFalse(toggled.enabled)

        let receipt = try await client.runScheduledTask(id: "st_1")
        XCTAssertEqual(receipt.runID, "sched-st_1-manual-1")
        XCTAssertEqual(receipt.state, "running")

        try await client.deleteScheduledTask(id: "st_1")

        XCTAssertEqual(transport.captured.map { $0.url?.path }, [
            "/momo/v1/scheduled-tasks",
            "/momo/v1/scheduled-tasks/st_1/toggle",
            "/momo/v1/scheduled-tasks/st_1/run",
            "/momo/v1/scheduled-tasks/st_1/delete",
        ])
        XCTAssertEqual(transport.captured.map(\.timeoutInterval), [12, 15, 15, 15])
    }

    @MainActor
    func testStoreToggleRollbackAndPrefillFocusSeam() async throws {
        let task1 = """
        {"id":"st_1","title":"晚间复盘","prompt":"p1","enabled":true,"schedule_label":"每天 22:00"}
        """
        let task2 = """
        {"id":"st_2","title":"睡前来信","prompt":"p2","enabled":true,"schedule_label":"每天 23:00"}
        """
        let transport = StubTransport { req in
            let path = req.url?.path ?? ""
            if path == "/momo/v1/scheduled-tasks" {
                return (200, Data("{\"tasks\":[\(task1),\(task2)]}".utf8))
            }
            if path == "/momo/v1/scheduled-tasks/st_1/toggle" {
                return (500, Data("{\"error\":{\"code\":\"internal\",\"message\":\"boom\"}}".utf8))
            }
            return (404, Data("{}".utf8))
        }

        let assistantID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let url = URL(string: "http://127.0.0.1:8788")!
        let client = try AgentClient(baseURL: url, credential: "secret", assistantID: assistantID, transport: transport)
        let conn = AgentConnection(workspaceID: UUID(), assistantID: assistantID, instanceID: UUID(), baseURL: url)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("momo-sched-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try RemoteTaskStore(file: tmp, connection: conn, client: client)

        // Single focus seam updates draft and always bumps composerFocusRevision even on repeated prefill
        let initialFocus = store.composerFocusRevision
        let initialDraftRev = store.draftExternalRevision
        store.prefillDraftAndFocus("帮我建一个定时任务：每天 22:00，")
        XCTAssertEqual(store.draft, "帮我建一个定时任务：每天 22:00，")
        XCTAssertEqual(store.draftExternalRevision, initialDraftRev + 1)
        XCTAssertEqual(store.composerFocusRevision, initialFocus + 1)
        store.prefillDraftAndFocus("帮我建一个定时任务：每天 22:00，")
        XCTAssertEqual(store.composerFocusRevision, initialFocus + 2)

        try await store.refreshScheduledTasks()
        XCTAssertEqual(store.scheduledTasks.count, 2)
        XCTAssertTrue(store.scheduledTasks[0].enabled)

        do {
            try await store.toggleScheduledTask(store.scheduledTasks[0], enabled: false)
            XCTFail("Expected toggle to fail with HTTP 500")
        } catch {
            XCTAssertTrue(store.scheduledTasks.first(where: { $0.id == "st_1" })?.enabled == true)
            XCTAssertTrue(store.scheduledTasks.first(where: { $0.id == "st_2" })?.enabled == true)
        }
    }

    func testDomainResourceDecodesScheduledTasks() {
        XCTAssertEqual(ConversationDomainResource(rawValue: "scheduled_tasks"), .scheduledTasks)
    }

    func testFinishedOnceClassificationHandlesAllLifecycleStates() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 12, minute: 0)))

        // Completed, skipped, cancelled, and missed-window expired one-time tasks fold into history.
        let completedOnce = ScheduledTask(
            id: "once_done", title: "Tapien 评审", prompt: "提醒参会",
            scheduleKind: "once", time: "10:45", onceDate: "2026-12-31",
            enabled: false, lastRunStatus: "completed"
        )
        XCTAssertTrue(completedOnce.isOnce)
        XCTAssertTrue(completedOnce.isFinishedOnce(now: now, calendar: cal))
        XCTAssertFalse(completedOnce.canToggle(now: now, calendar: cal))

        let skippedOnce = ScheduledTask(
            id: "once_skip", title: "检查同步", prompt: "无变化则跳过",
            scheduleKind: "ONCE", time: "20:00", onceDate: "2026-12-31",
            enabled: false, lastRunStatus: "skipped"
        )
        XCTAssertTrue(skippedOnce.isOnce)
        XCTAssertTrue(skippedOnce.isFinishedOnce(now: now, calendar: cal))
        XCTAssertFalse(skippedOnce.canToggle(now: now, calendar: cal))

        let cancelledOnce = ScheduledTask(
            id: "once_cancel", title: "取消的单次", prompt: "提醒",
            scheduleKind: "once", time: "10:00", onceDate: "2026-12-31",
            enabled: false, lastRunStatus: "cancelled"
        )
        XCTAssertTrue(cancelledOnce.isFinishedOnce(now: now, calendar: cal))
        XCTAssertFalse(cancelledOnce.canToggle(now: now, calendar: cal))

        let missedGraceOnce = ScheduledTask(
            id: "once_missed", title: "休眠错过单次", prompt: "出发",
            scheduleKind: "once", time: "09:00", onceDate: "2026-12-31",
            enabled: false, nextRunAt: nil, lastRunStatus: nil
        )
        XCTAssertTrue(missedGraceOnce.isExpiredOnce(now: now, calendar: cal))
        XCTAssertTrue(missedGraceOnce.isFinishedOnce(now: now, calendar: cal))
        XCTAssertFalse(missedGraceOnce.canToggle(now: now, calendar: cal))

        // Upcoming, paused-before-run, currently-running, or failed one-time tasks stay visible in active list.
        let upcomingOnce = ScheduledTask(
            id: "once_up", title: "机场提醒", prompt: "出发",
            scheduleKind: "once", time: "15:00", onceDate: "2027-01-02",
            enabled: true, nextRunAt: 1800000000
        )
        XCTAssertFalse(upcomingOnce.isFinishedOnce(now: now, calendar: cal))
        XCTAssertTrue(upcomingOnce.canToggle(now: now, calendar: cal))

        let pausedBeforeRunOnce = ScheduledTask(
            id: "once_paused", title: "未跑暂停", prompt: "出发",
            scheduleKind: "once", time: "15:00", onceDate: "2027-01-02",
            enabled: false, lastRunStatus: nil
        )
        XCTAssertFalse(pausedBeforeRunOnce.isExpiredOnce(now: now, calendar: cal))
        XCTAssertFalse(pausedBeforeRunOnce.isFinishedOnce(now: now, calendar: cal))
        XCTAssertTrue(pausedBeforeRunOnce.canToggle(now: now, calendar: cal))

        let runningOnce = ScheduledTask(
            id: "once_run", title: "执行中单次", prompt: "出发",
            scheduleKind: "once", time: "15:00", onceDate: "2026-12-31",
            enabled: false, lastRunStatus: "running"
        )
        XCTAssertFalse(runningOnce.isFinishedOnce(now: now, calendar: cal))
        XCTAssertFalse(runningOnce.canToggle(now: now, calendar: cal))

        let failedOnce = ScheduledTask(
            id: "once_fail", title: "失败单次", prompt: "出发",
            scheduleKind: "once", time: "15:00", onceDate: "2026-12-31",
            enabled: false, lastRunStatus: "failed"
        )
        XCTAssertFalse(failedOnce.isFinishedOnce(now: now, calendar: cal))
        XCTAssertFalse(failedOnce.canToggle(now: now, calendar: cal))

        // Recurring tasks are never folded as finished-once and can always toggle.
        let pausedDaily = ScheduledTask(
            id: "daily_paused", title: "每日梦境", prompt: "记录梦境",
            scheduleKind: "daily", time: "10:00",
            enabled: false, lastRunStatus: "completed"
        )
        XCTAssertFalse(pausedDaily.isOnce)
        XCTAssertFalse(pausedDaily.isFinishedOnce(now: now, calendar: cal))
        XCTAssertTrue(pausedDaily.canToggle(now: now, calendar: cal))
    }

    func testNextRunBucketHandlesTodayTomorrowFutureOnceAndInactiveTasks() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        func makeDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) throws -> Date {
            try XCTUnwrap(cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)))
        }
        let now = try makeDate(2026, 12, 31, 9, 0)

        let todayTask = ScheduledTask(
            id: "t1", title: "梦境", prompt: "p", scheduleKind: "daily", time: "10:00",
            enabled: true, nextRunAt: try makeDate(2026, 12, 31, 10, 0).timeIntervalSince1970
        )
        XCTAssertEqual(todayTask.nextRunBucket(now: now, calendar: cal), .today("10:00"))

        let tomorrowTask = ScheduledTask(
            id: "t2", title: "梦境", prompt: "p", scheduleKind: "daily", time: "10:00",
            enabled: true, nextRunAt: try makeDate(2027, 1, 1, 10, 0).timeIntervalSince1970
        )
        XCTAssertEqual(tomorrowTask.nextRunBucket(now: now, calendar: cal), .tomorrow("10:00"))

        let futureWeekly = ScheduledTask(
            id: "t3", title: "复盘", prompt: "p", scheduleKind: "weekly", time: "15:30",
            enabled: true, nextRunAt: try makeDate(2027, 1, 8, 15, 30).timeIntervalSince1970
        )
        XCTAssertEqual(futureWeekly.nextRunBucket(now: now, calendar: cal), .date("1/8 15:30"))

        // Near one-time task gets relative Today/Tomorrow hint; distant one-time avoids duplicating scheduleLabel.
        let tomorrowOnce = ScheduledTask(
            id: "t4", title: "提醒", prompt: "p", scheduleKind: "once", time: "10:45", onceDate: "2027-01-01",
            enabled: true, nextRunAt: try makeDate(2027, 1, 1, 10, 45).timeIntervalSince1970
        )
        XCTAssertEqual(tomorrowOnce.nextRunBucket(now: now, calendar: cal), .tomorrow("10:45"))

        let distantOnce = ScheduledTask(
            id: "t5", title: "远期", prompt: "p", scheduleKind: "once", time: "10:45", onceDate: "2027-01-15",
            enabled: true, nextRunAt: try makeDate(2027, 1, 15, 10, 45).timeIntervalSince1970
        )
        XCTAssertNil(distantOnce.nextRunBucket(now: now, calendar: cal))

        // Disabled, running, or stale past nextRunAt return nil.
        var disabled = todayTask
        disabled.enabled = false
        XCTAssertNil(disabled.nextRunBucket(now: now, calendar: cal))

        var running = todayTask
        running.lastRunStatus = "running"
        XCTAssertNil(running.nextRunBucket(now: now, calendar: cal))

        let stale = ScheduledTask(
            id: "t6", title: "过期", prompt: "p", scheduleKind: "daily", time: "08:00",
            enabled: true, nextRunAt: try makeDate(2026, 12, 31, 8, 0).timeIntervalSince1970
        )
        XCTAssertNil(stale.nextRunBucket(now: now, calendar: cal))

        // Just past midnight: a nextRunAt from 40s ago on yesterday must never fall through to `.date("12/30 23:59")`.
        let justAfterMidnight = try makeDate(2026, 12, 31, 0, 0, 30)
        let yesterdaySlot = ScheduledTask(
            id: "t7", title: "跨午夜", prompt: "p", scheduleKind: "daily", time: "23:59",
            enabled: true, nextRunAt: try makeDate(2026, 12, 30, 23, 59, 50).timeIntervalSince1970
        )
        XCTAssertNil(yesterdaySlot.nextRunBucket(now: justAfterMidnight, calendar: cal))

        // Same-day 30s grace window still classifies cleanly as `.today`.
        let sameDayGrace = ScheduledTask(
            id: "t8", title: "当日宽限", prompt: "p", scheduleKind: "daily", time: "22:00",
            enabled: true, nextRunAt: try makeDate(2026, 12, 31, 22, 0, 0).timeIntervalSince1970
        )
        XCTAssertEqual(sameDayGrace.nextRunBucket(now: try makeDate(2026, 12, 31, 22, 0, 30), calendar: cal), .today("22:00"))
    }

    @MainActor
    func testConnectionReadyRevisionIncrementsOnlyOnReconnectConfirmation() async throws {
        let workspaceID = UUID()
        let assistantID = UUID()
        let instanceID = UUID()
        let sessionID = "momo-main-\(assistantID.uuidString.lowercased())"
        let convJSON = """
        {
          "conversation_id": "shared",
          "assistant_id": "\(assistantID.uuidString)",
          "instance_id": "\(instanceID.uuidString)",
          "session_id": "\(sessionID)",
          "capabilities": {
            "shared_conversation": true,
            "server_owned_completion": true,
            "durable_steering": true,
            "independent_chat_while_waiting": false,
            "system_push": false
          }
        }
        """
        let snapJSON = """
        {
          "conversation_id": "shared",
          "cursor": 0,
          "messages": { "data": [], "next_cursor": 0, "has_more": false },
          "runs": [],
          "background_work": [],
          "message_states": {}
        }
        """
        let transport = StubTransport { req in
            let path = req.url?.path ?? ""
            if path == "/momo/v1/conversation" {
                return (200, Data(convJSON.utf8))
            }
            if path == "/momo/v1/conversation/snapshot" {
                return (200, Data(snapJSON.utf8))
            }
            if path == "/momo/v1/conversation/messages" {
                return (200, Data("{\"data\":[],\"next_cursor\":0,\"has_more\":false}".utf8))
            }
            if path == "/momo/v1/conversation/runs" {
                return (200, Data("{\"data\":[]}".utf8))
            }
            return (404, Data("{}".utf8))
        }
        let url = URL(string: "http://127.0.0.1:8788")!
        let client = try AgentClient(baseURL: url, credential: "secret", assistantID: assistantID, transport: transport)
        let conn = AgentConnection(workspaceID: workspaceID, assistantID: assistantID, instanceID: instanceID, baseURL: url)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("momo-conn-rev-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try RemoteTaskStore(file: tmp, connection: conn, client: client)

        XCTAssertEqual(store.connectionReadyRevision, 0)
        await store.refresh()
        XCTAssertEqual(store.connectionState, .ready)
        XCTAssertEqual(store.connectionReadyRevision, 1)

        // Repeated steady-state refresh in the same foreground must not spuriously bump the revision.
        await store.refresh()
        XCTAssertEqual(store.connectionReadyRevision, 1)

        // After a transient link failure, recovering back to `.ready` must bump the revision.
        store.recordConnectionFailure(URLError(.timedOut))
        XCTAssertEqual(store.connectionState, .retrying)
        await store.refresh(userInitiated: true)
        XCTAssertEqual(store.connectionState, .ready)
        XCTAssertEqual(store.connectionReadyRevision, 2)
    }
}
