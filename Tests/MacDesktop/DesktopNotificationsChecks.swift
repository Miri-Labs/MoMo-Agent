import Foundation
import Observation
import os
import UserNotifications
import MoMoAgentClient

@MainActor
private final class FakeNotificationDelivery: DesktopNotificationDelivery {
    var status: UNAuthorizationStatus = .authorized
    var nextRequestedStatus: UNAuthorizationStatus = .authorized
    var delegateInstalled = false
    var requestCount = 0
    var delivered: [DesktopNotificationPayload] = []
    var removedIdentifierBatches: [[String]] = []
    var staleDeliveredIdentifiers: [String] = []
    var onBeforeDeliver: (@MainActor (DesktopNotificationPayload) -> Void)?
    var onBeforeDeliveredLookup: (@MainActor () -> Void)?
    var onBeforeStatusCheck: (@MainActor () -> Void)?

    func installDelegate(_ delegate: UNUserNotificationCenterDelegate) {
        delegateInstalled = true
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        onBeforeStatusCheck?()
        return status
    }

    func requestAuthorization() async -> UNAuthorizationStatus {
        requestCount += 1
        status = nextRequestedStatus
        return status
    }

    func deliver(_ payload: DesktopNotificationPayload) async throws {
        onBeforeDeliver?(payload)
        delivered.append(payload)
    }

    func removeDelivered(identifiers: [String]) {
        removedIdentifierBatches.append(identifiers)
    }

    func deliveredIdentifiers(matching connection: AgentConnection) async -> [String] {
        onBeforeDeliveredLookup?()
        return staleDeliveredIdentifiers
    }
}

@main
enum DesktopNotificationsChecks {
    static func date(year: Int = 2026, month: Int = 12, day: Int = 28, hour: Int, minute: Int, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    static func makeMessage(
        id: String,
        seq: Int = 10,
        role: String = "assistant",
        content: String = "已经帮你核对完啦。",
        createdAt: Double = Date().timeIntervalSince1970,
        runID: String? = "run_momo_1",
        sourceKey: String? = "superagent:out-1",
        notificationKind: String? = nil,
        sourceSession: String? = nil,
        attachments: [AgentAttachment]? = nil
    ) -> ConversationMessage {
        ConversationMessage(
            id: id,
            seq: seq,
            role: role,
            content: content,
            createdAt: createdAt,
            operationID: nil,
            runID: runID,
            sourceKey: sourceKey,
            notificationKind: notificationKind,
            sourceSession: sourceSession,
            attachments: attachments
        )
    }

    static func decodeRun(_ json: [String: Any]) throws -> AgentRun {
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(AgentRun.self, from: data)
    }

    @MainActor
    static func main() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!

        // 1. Classification checks (explicit notificationKind + legacy fallbacks)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "u1", role: "user")) == .suppressed)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "leg", sourceSession: "old")) == .suppressed)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "ack1", notificationKind: "acknowledgement")) == .suppressed)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "prog1", notificationKind: "progress")) == .suppressed)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "ack2", sourceKey: "superagent:agy-ack-123")) == .suppressed)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "seg1", sourceKey: "superagent:agy-router-r1-seg-0")) == .suppressed)
        // Explicit notificationKind='result' on a final segmented reply must NOT be falsely suppressed by the legacy '-seg-' fallback.
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "seg2", sourceKey: "superagent:agy-router-r1-seg-1", notificationKind: "result")) == .taskResult)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "sd1", sourceKey: "speaker-decision:op1")) == .suppressed)

        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "res1", notificationKind: "result")) == .taskResult)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "sch1", notificationKind: "scheduled")) == .scheduledTask)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "pro1", notificationKind: "proactive")) == .proactive)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "pro2", runID: "run_proactive_abc")) == .proactive)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "conf1", notificationKind: "confirmation")) == .confirmation)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "conf2", sourceKey: "superagent:attention-xyz")) == .confirmation)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "conf3", sourceKey: "speaker-proposal:42")) == .confirmation)
        let choicesContent = "要推进这一项吗？\n```momo-choices\n{\"kind\":\"decision\",\"title\":\"确认\"}\n```"
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "conf4", content: choicesContent, notificationKind: "result")) == .confirmation)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "conf5", content: choicesContent, notificationKind: "proactive")) == .confirmation)
        let quotedChoices = "> ```momo\\-choices\n> {\"kind\":\"decision\",\"title\":\"引用确认\"}\n> ```"
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "conf6", content: quotedChoices, notificationKind: "result")) == .confirmation)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "fail1", notificationKind: "failure")) == .failure)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "fail2", sourceKey: "chat-failure:run_1")) == .failure)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "br1", runID: nil, sourceKey: "dream-briefing:2026-12-28")) == .briefing)
        precondition(DesktopNotificationPolicy.classify(message: makeMessage(id: "ww1", runID: nil, sourceKey: "weekly-wrapped:2026-W52")) == .weeklyWrapped)

        // 2. Quiet hours window checks (same-day, overnight, disabled, degenerate)
        let earlyMorning = DesktopNotificationQuietHours(enabled: true, start: "00:00", end: "06:30")
        precondition(earlyMorning.contains(date: date(hour: 0, minute: 0, calendar: cal), calendar: cal))
        precondition(earlyMorning.contains(date: date(hour: 3, minute: 15, calendar: cal), calendar: cal))
        precondition(!earlyMorning.contains(date: date(hour: 6, minute: 30, calendar: cal), calendar: cal))
        precondition(!earlyMorning.contains(date: date(hour: 14, minute: 0, calendar: cal), calendar: cal))

        let overnight = DesktopNotificationQuietHours(enabled: true, start: "23:00", end: "08:00")
        precondition(overnight.contains(date: date(hour: 23, minute: 30, calendar: cal), calendar: cal))
        precondition(overnight.contains(date: date(hour: 2, minute: 0, calendar: cal), calendar: cal))
        precondition(!overnight.contains(date: date(hour: 8, minute: 0, calendar: cal), calendar: cal))
        precondition(!overnight.contains(date: date(hour: 22, minute: 59, calendar: cal), calendar: cal))

        precondition(!DesktopNotificationQuietHours(enabled: false, start: "00:00", end: "23:30").contains(date: date(hour: 3, minute: 0, calendar: cal), calendar: cal))
        precondition(!DesktopNotificationQuietHours(enabled: true, start: "08:00", end: "08:00").contains(date: date(hour: 8, minute: 0, calendar: cal), calendar: cal))

        // 3. Policy decision matrix (system authorization as single source of truth)
        let daytime = date(hour: 15, minute: 0, calendar: cal)
        let night = date(hour: 2, minute: 30, calendar: cal)

        precondition(DesktopNotificationPolicy.evaluate(category: .taskResult, systemAuthorization: .denied, briefingsEnabled: true, quietHours: earlyMorning, isChatActivelyViewed: false, now: daytime, calendar: cal) == .suppress)
        precondition(DesktopNotificationPolicy.evaluate(category: .taskResult, systemAuthorization: .authorized, briefingsEnabled: false, quietHours: earlyMorning, isChatActivelyViewed: true, now: daytime, calendar: cal) == .suppress)
        precondition(DesktopNotificationPolicy.evaluate(category: .briefing, systemAuthorization: .authorized, briefingsEnabled: false, quietHours: earlyMorning, isChatActivelyViewed: false, now: daytime, calendar: cal) == .suppress)
        precondition(DesktopNotificationPolicy.evaluate(category: .weeklyWrapped, systemAuthorization: .authorized, briefingsEnabled: false, quietHours: earlyMorning, isChatActivelyViewed: false, now: daytime, calendar: cal) == .suppress)
        precondition(DesktopNotificationPolicy.evaluate(category: .briefing, systemAuthorization: .authorized, briefingsEnabled: true, quietHours: earlyMorning, isChatActivelyViewed: false, now: daytime, calendar: cal) == .bannerAndBadge)
        precondition(DesktopNotificationPolicy.evaluate(category: .taskResult, systemAuthorization: .authorized, briefingsEnabled: false, quietHours: earlyMorning, isChatActivelyViewed: false, now: night, calendar: cal) == .badgeOnly)
        precondition(DesktopNotificationPolicy.evaluate(category: .proactive, systemAuthorization: .provisional, briefingsEnabled: false, quietHours: earlyMorning, isChatActivelyViewed: false, now: daytime, calendar: cal) == .bannerAndBadge)
        precondition(DesktopNotificationPolicy.evaluate(category: .proactive, systemAuthorization: .notDetermined, briefingsEnabled: false, quietHours: earlyMorning, isChatActivelyViewed: false, now: daytime, calendar: cal) == .bannerAndBadge)

        // 4. Preview body cleanup (strips momo-choices, markdown syntax, momoagent://source/ URLs)
        let messy = "## **检查完成**\n请查看 [详情](https://example.com) momoagent://source/abc/def\n```momo-choices\n{\"kind\":\"decision\"}\n```"
        let cleanBody = DesktopNotificationPolicy.previewBody(content: messy, attachments: nil, category: .confirmation)
        precondition(!cleanBody.contains("momo-choices") && !cleanBody.contains("**") && !cleanBody.contains("momoagent://"))
        precondition(cleanBody.contains("检查完成") && cleanBody.contains("详情"))
        let emptyChoiceOnly = "```momo-choices\n{\"kind\":\"decision\"}\n```"
        precondition(!DesktopNotificationPolicy.previewBody(content: emptyChoiceOnly, attachments: nil, category: .confirmation).isEmpty)

        // 5. Target payload round-trip (including nil runID briefing message and control promptID punctuation)
        let connection = AgentConnection(
            workspaceID: UUID(),
            assistantID: UUID(),
            instanceID: UUID(),
            baseURL: URL(string: "http://127.0.0.1:18791")!
        )
        let briefingMsg = makeMessage(id: "assistant-0123456789abcdef", runID: nil, sourceKey: "dream-briefing:2026-12-28")
        let target = DesktopNotificationPolicy.makeMessageTarget(message: briefingMsg, connection: connection)
        let parsed = AgentNotificationTarget.parse(target.userInfoPayload())
        precondition(parsed == target && parsed?.matches(connection) == true)
        let punctRun = try decodeRun([
            "run_id": "run:punct.1",
            "session_id": "s1",
            "status": "waiting_for_approval",
            "execution_generation": 2,
            "pending_controls": [[
                "prompt_id": "ctrl:prompt.1",
                "kind": "approval",
                "prompt": "允许执行？",
                "choices": ["allow", "deny"],
            ]],
        ])
        let punctControl = punctRun.pendingControls![0]
        let ctrlTarget = DesktopNotificationPolicy.makeControlTarget(run: punctRun, control: punctControl, connection: connection)!
        precondition(AgentNotificationTarget.parse(ctrlTarget.userInfoPayload()) == ctrlTarget)

        // 6. Full @MainActor DesktopNotifications state machine checks
        let suiteName = "com.momoagent.tests.desktop-notifications.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("momo-notif-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let client = try AgentClient(baseURL: connection.baseURL, credential: "test-key", assistantID: connection.assistantID)
        let store = try RemoteTaskStore(file: tempDir.appendingPathComponent("tasks.json"), connection: connection, client: client)

        let fakeDelivery = FakeNotificationDelivery()
        var currentNow = daytime
        var viewingChat = false
        var dockBadges: [String?] = []
        var openedURLs: [URL] = []
        var openChatCount = 0

        let controller = DesktopNotifications(
            delivery: fakeDelivery,
            defaults: defaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { dockBadges.append($0) },
            openURL: { openedURLs.append($0); return true },
            failureCoalesceDelay: .milliseconds(40)
        )
        controller.configure(isPreview: false)
        precondition(fakeDelivery.delegateInstalled)
        controller.isChatActivelyViewed = { viewingChat }
        controller.quietHoursProvider = { earlyMorning }

        // 6-cold. Cold-start click BEFORE taskStore attaches and BEFORE installMainWindowOpener is wired
        let coldTarget = DesktopNotificationPolicy.makeMessageTarget(
            message: makeMessage(id: "assistant-cold1", seq: 9),
            connection: connection
        )
        controller.open(coldTarget)
        precondition(openChatCount == 0 && controller.focusedTarget == nil)
        controller.installMainWindowOpener { openChatCount += 1 }
        // Deferred window reveal replays immediately when full opener is installed.
        precondition(openChatCount == 1)
        // Attaching store replays pendingColdTarget and focuses the target message.
        controller.attach(store: store)
        precondition(controller.focusedTarget == coldTarget && openChatCount == 2)
        controller.markReadingPosition(visibleIDs: ["assistant-cold1"])
        precondition(controller.focusedTarget == nil)

        await controller.refreshAuthorizationStatus()

        // 6a. Acknowledgement is silently ignored (no banner, no badge)
        controller.handleIncomingAssistantMessage(makeMessage(id: "assistant-ack1", seq: 11, content: "好嘞，我去查一下～", createdAt: currentNow.timeIntervalSince1970, notificationKind: "acknowledgement"))
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.isEmpty && controller.unreadCount == 0 && dockBadges.isEmpty)

        // 6b. Background task result triggers banner + Dock badge "1"
        let resultMsg = makeMessage(id: "assistant-res1", seq: 12, content: "已经查清楚并修好啦。", createdAt: currentNow.timeIntervalSince1970, notificationKind: "result")
        controller.handleIncomingAssistantMessage(resultMsg)
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.count == 1)
        precondition(fakeDelivery.delivered[0].identifier == "momo-msg-assistant-res1")
        precondition(controller.unreadCount == 1 && dockBadges.last == "1")

        // 6c. Duplicate delivery for same message ID is deduplicated
        controller.handleIncomingAssistantMessage(resultMsg)
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.count == 1 && controller.unreadCount == 1)

        // 6d. Quiet hours: bumps badge silently to "2" with zero new banners
        currentNow = night
        controller.handleIncomingAssistantMessage(makeMessage(id: "assistant-pro1", seq: 13, content: "凌晨巡检提醒", createdAt: currentNow.timeIntervalSince1970, notificationKind: "proactive"))
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.count == 1)
        precondition(controller.unreadCount == 2 && dockBadges.last == "2")

        // 6d2. Read-sync reconciliation: advancing lastSeenSequence to 12 prunes seq 12 banner & drops badge from "2" to "1"
        currentNow = daytime
        controller.reconcileReadSequence(12)
        precondition(controller.unreadCount == 1 && dockBadges.last == "1")
        precondition(fakeDelivery.removedIdentifierBatches.last == ["momo-msg-assistant-res1"])

        // 6e. Activating window on Chat clears remaining Dock badge
        viewingChat = true
        controller.reconcileViewingState()
        precondition(controller.unreadCount == 0 && dockBadges.last == Optional<String>.none)

        // 6f. Notification click opens main window, sets focusedTarget when off-screen, clears once visible,
        // and does NOT stick focusedTarget when the message is already visible at bottom.
        viewingChat = false
        let clickTarget = DesktopNotificationPolicy.makeMessageTarget(message: resultMsg, connection: connection)
        controller.open(clickTarget)
        precondition(controller.focusedTarget == clickTarget)
        viewingChat = true
        controller.markReadingPosition(visibleIDs: ["assistant-res1"])
        precondition(controller.focusedTarget == nil)

        // Clicking another delivery for an already-visible message must NOT leave focusedTarget stuck.
        viewingChat = false
        let alreadyVisibleClick = DesktopNotificationPolicy.makeMessageTarget(message: resultMsg, connection: connection)
        controller.open(alreadyVisibleClick)
        precondition(controller.focusedTarget == nil)

        // Tall assistant message scrolled to top: anchorID ("<id>:reply") clears focusedTarget even when bottom is off-screen.
        let tallMsg = makeMessage(id: "assistant-tall1", seq: 130, content: "很长的分析报告")
        let tallClick = DesktopNotificationPolicy.makeMessageTarget(message: tallMsg, connection: connection)
        controller.open(tallClick)
        precondition(controller.focusedTarget == tallClick)
        viewingChat = true
        controller.markReadingPosition(visibleIDs: [], anchorID: "assistant-tall1:reply")
        precondition(controller.focusedTarget == nil)

        // Switching tabs calls clearFocus() without wiping lastVisibleMessageIDs (keep-alive WKWebView keeps its scroll/lastReading).
        let focusBeforeTabLeave = DesktopNotificationPolicy.makeMessageTarget(message: makeMessage(id: "assistant-other", seq: 131), connection: connection)
        controller.open(focusBeforeTabLeave)
        precondition(controller.focusedTarget == focusBeforeTabLeave)
        controller.clearFocus()
        precondition(controller.focusedTarget == nil)
        // Clicking a message still visible in the kept-alive viewport must NOT stick focusedTarget.
        let stillVisibleClick = DesktopNotificationPolicy.makeMessageTarget(message: tallMsg, connection: connection)
        controller.open(stillVisibleClick)
        precondition(controller.focusedTarget == nil)

        // Closing the window calls clearVisibleMessages() so clicking a previously visible message focuses it again.
        controller.clearVisibleMessages()
        viewingChat = false
        let reopenClick = DesktopNotificationPolicy.makeMessageTarget(message: resultMsg, connection: connection)
        controller.open(reopenClick)
        precondition(controller.focusedTarget == reopenClick)
        controller.markReadingPosition(visibleIDs: ["assistant-res1"])
        precondition(controller.focusedTarget == nil)

        // 6f2. Clicking a messageID == nil target (needs_input / failed) must NOT stick focusedTarget and triggers scroll-to-latest.
        let beforeScrollRev = controller.scrollToLatestRevision
        let failedClickRun = try decodeRun(["run_id": "run_click_fail", "session_id": "s1", "status": "failed", "error": "Boom"])
        controller.open(DesktopNotificationPolicy.makeFailedRunTarget(run: failedClickRun, connection: connection))
        precondition(controller.focusedTarget == nil)
        precondition(controller.scrollToLatestRevision == beforeScrollRev + 1)
        precondition(controller.consumePendingScrollToLatest() == true)
        precondition(controller.consumePendingScrollToLatest() == false)

        // 6g. Failure coalescing: failure message cancels pending failed-run banner (no duplicate!)
        viewingChat = false
        let failedRun = try decodeRun([
            "run_id": "run_fail_1",
            "session_id": "s1",
            "status": "failed",
            "error": "Network error",
        ])
        controller.handleLiveRunUpdated(previous: nil, current: failedRun)
        controller.handleIncomingAssistantMessage(makeMessage(id: "assistant-fail1", seq: 14, content: "这次请求未完成。", createdAt: currentNow.timeIntervalSince1970, runID: "run_fail_1", sourceKey: "chat-failure:run_fail_1", notificationKind: "failure"))
        try await Task.sleep(for: .milliseconds(90))
        precondition(fakeDelivery.delivered.filter { $0.target.runID == "run_fail_1" }.count == 1)
        precondition(fakeDelivery.delivered.last?.target.messageID == "assistant-fail1")

        // 6h. Message-less run failure fires after coalesce window
        let orphanFailedRun = try decodeRun([
            "run_id": "run_fail_2",
            "session_id": "s1",
            "status": "failed",
            "error": "Timeout",
        ])
        controller.handleLiveRunUpdated(previous: nil, current: orphanFailedRun)
        try await Task.sleep(for: .milliseconds(90))
        precondition(fakeDelivery.delivered.filter { $0.target.runID == "run_fail_2" }.count == 1)
        precondition(fakeDelivery.delivered.last?.target.kind == "failed")

        // 6i. Pending control (needs_input) triggers confirmation notification once
        let waitingRun = try decodeRun([
            "run_id": "run_ctrl_1",
            "session_id": "s1",
            "status": "waiting_for_approval",
            "execution_generation": 1,
            "pending_controls": [[
                "prompt_id": "p1",
                "kind": "approval",
                "prompt": "允许执行命令吗？",
                "command": "ls",
                "choices": ["allow", "deny"],
            ]],
        ])
        controller.handleLiveRunUpdated(previous: nil, current: waitingRun)
        controller.handleLiveRunUpdated(previous: waitingRun, current: waitingRun)
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.filter { $0.target.controlID == "p1" }.count == 1)

        // 6j. In-flight delivery race: switching to Chat during delivery removes the stale banner immediately
        viewingChat = false
        let raceMsg = makeMessage(id: "assistant-race1", seq: 15, content: "刚好切回聊天页的消息", createdAt: currentNow.timeIntervalSince1970, notificationKind: "result")
        fakeDelivery.onBeforeDeliver = { _ in
            viewingChat = true
            controller.reconcileViewingState()
        }
        controller.handleIncomingAssistantMessage(raceMsg)
        try await Task.sleep(for: .milliseconds(30))
        fakeDelivery.onBeforeDeliver = nil
        precondition(fakeDelivery.removedIdentifierBatches.last == ["momo-msg-assistant-race1"])
        precondition(controller.unreadCount == 0)

        // 6k. Migration reset & connection switch clears unread/dedup/pending failure tasks cleanly
        viewingChat = false
        let migMsg = makeMessage(id: "assistant-mig1", seq: 16, content: "迁移前消息", createdAt: currentNow.timeIntervalSince1970, notificationKind: "result")
        controller.handleIncomingAssistantMessage(migMsg)
        let pendingFailBeforeMig = try decodeRun(["run_id": "run_fail_mig", "session_id": "s1", "status": "failed", "error": "Err"])
        controller.handleLiveRunUpdated(previous: nil, current: pendingFailBeforeMig)
        precondition(controller.unreadCount == 1)
        let newConnection = AgentConnection(
            workspaceID: UUID(),
            assistantID: UUID(),
            instanceID: UUID(),
            baseURL: URL(string: "http://127.0.0.1:18791")!
        )
        let newClient = try AgentClient(baseURL: newConnection.baseURL, credential: "test-key", assistantID: newConnection.assistantID)
        let newStore = try RemoteTaskStore(file: tempDir.appendingPathComponent("tasks2.json"), connection: newConnection, client: newClient)
        controller.attach(store: newStore)
        try await Task.sleep(for: .milliseconds(80))
        precondition(controller.unreadCount == 0 && dockBadges.last == Optional<String>.none)
        precondition(fakeDelivery.delivered.filter { $0.target.runID == "run_fail_mig" }.isEmpty)

        // 6l. Live preview mode completely suppresses delegate install, banners, and Dock badge
        let previewDelivery = FakeNotificationDelivery()
        var previewBadges: [String?] = []
        let previewController = DesktopNotifications(
            delivery: previewDelivery,
            defaults: defaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { previewBadges.append($0) },
            openURL: { _ in true }
        )
        previewController.configure(isPreview: true)
        previewController.attach(store: store)
        previewController.handleIncomingAssistantMessage(makeMessage(id: "assistant-preview1", seq: 20, createdAt: currentNow.timeIntervalSince1970, notificationKind: "result"))
        try await Task.sleep(for: .milliseconds(30))
        precondition(!previewDelivery.delegateInstalled)
        precondition(previewDelivery.delivered.isEmpty && previewController.unreadCount == 0 && previewBadges.isEmpty)

        // 6m. System notification settings deep-link opens macOS Notifications extension
        fakeDelivery.status = .denied
        await controller.refreshAuthorizationStatus()
        precondition(controller.isDenied)
        controller.openSystemNotificationSettings()
        precondition(openedURLs.last?.absoluteString.hasPrefix("x-apple.systempreferences:com.apple.Notifications-Settings.extension") == true)
        fakeDelivery.status = .authorized
        await controller.refreshAuthorizationStatus()

        // 6n. Stale delivered notifications from prior launch are cleaned when attach(store:) sees active chat,
        // and NOT removed if chat goes inactive mid-await.
        let launchDelivery = FakeNotificationDelivery()
        launchDelivery.staleDeliveredIdentifiers = ["momo-msg-stale-prev-launch"]
        var launchViewing = true
        let launchController = DesktopNotifications(
            delivery: launchDelivery,
            defaults: defaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { _ in },
            openURL: { _ in true }
        )
        launchController.isChatActivelyViewed = { launchViewing }
        launchController.configure(isPreview: false)
        launchController.attach(store: store)
        try await Task.sleep(for: .milliseconds(30))
        precondition(launchDelivery.removedIdentifierBatches.last == ["momo-msg-stale-prev-launch"])
        launchViewing = false

        // 6o. Mismatched pendingColdTarget is discarded on attach(store:) so it cannot fire on a later re-attach.
        let coldDiscardController = DesktopNotifications(
            delivery: FakeNotificationDelivery(),
            defaults: defaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { _ in },
            openURL: { _ in true }
        )
        coldDiscardController.configure(isPreview: false)
        let foreignTarget = DesktopNotificationPolicy.makeMessageTarget(
            message: makeMessage(id: "assistant-foreign", seq: 1),
            connection: newConnection
        )
        coldDiscardController.open(foreignTarget)
        coldDiscardController.attach(store: store) // connection != newConnection -> must discard foreignTarget
        coldDiscardController.attach(store: newStore)
        precondition(coldDiscardController.focusedTarget == nil)

        // 6p. Snapshot-promoted progress -> result notifies once and deduplicates repeat arrival.
        viewingChat = false
        let segProgress = makeMessage(id: "assistant-seg-promo", seq: 17, content: "最后一段气泡", createdAt: currentNow.timeIntervalSince1970, runID: "run_seg_promo", sourceKey: "superagent:agy-router-run_seg_promo-seg-0", notificationKind: "progress")
        controller.handleIncomingAssistantMessage(segProgress)
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.filter { $0.target.messageID == "assistant-seg-promo" }.isEmpty)
        let segPromoted = makeMessage(id: "assistant-seg-promo", seq: 17, content: "最后一段气泡", createdAt: currentNow.timeIntervalSince1970, runID: "run_seg_promo", sourceKey: "superagent:agy-router-run_seg_promo-seg-0", notificationKind: "result")
        controller.handleIncomingAssistantMessage(segPromoted)
        controller.handleIncomingAssistantMessage(segPromoted)
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.filter { $0.target.messageID == "assistant-seg-promo" }.count == 1)

        // 6q. SystemDesktopNotificationDelivery bundle eligibility guard (requires .app + non-empty bundleIdentifier)
        precondition(SystemDesktopNotificationDelivery.canUseUserNotificationCenter(bundleURL: URL(fileURLWithPath: "/Applications/MoMo Agent.app"), bundleIdentifier: "com.momoagent.mac"))
        precondition(SystemDesktopNotificationDelivery.canUseUserNotificationCenter(bundleURL: URL(fileURLWithPath: "/Applications/MoMo Agent.APP"), bundleIdentifier: "com.momoagent.mac"))
        precondition(!SystemDesktopNotificationDelivery.canUseUserNotificationCenter(bundleURL: URL(fileURLWithPath: "/Applications/MoMo Agent.app"), bundleIdentifier: nil))
        precondition(!SystemDesktopNotificationDelivery.canUseUserNotificationCenter(bundleURL: URL(fileURLWithPath: "/Applications/MoMo Agent.app"), bundleIdentifier: "   "))
        precondition(!SystemDesktopNotificationDelivery.canUseUserNotificationCenter(bundleURL: URL(fileURLWithPath: "/usr/local/bin/check"), bundleIdentifier: "com.momoagent.mac"))

        // 6r. Late chat-failure message arriving AFTER fallback run-failure notification fired must NOT duplicate banner or bump badge.
        viewingChat = true
        controller.reconcileViewingState()
        viewingChat = false
        let lateFailRun = try decodeRun(["run_id": "run_fail_late", "session_id": "s1", "status": "failed", "error": "Late failure"])
        controller.handleLiveRunUpdated(previous: nil, current: lateFailRun)
        try await Task.sleep(for: .milliseconds(90))
        precondition(fakeDelivery.delivered.filter { $0.target.runID == "run_fail_late" }.count == 1)
        precondition(controller.unreadCount == 1)
        controller.handleIncomingAssistantMessage(makeMessage(id: "assistant-fail-late", seq: 18, content: "请求失败", createdAt: currentNow.timeIntervalSince1970, runID: "run_fail_late", sourceKey: "chat-failure:run_fail_late", notificationKind: "failure"))
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.filter { $0.target.runID == "run_fail_late" }.count == 1)
        precondition(controller.unreadCount == 1)

        // 6s. Event seen while actively viewing Chat must NOT phantom-notify on later reconnect/promotion after leaving Chat.
        viewingChat = true
        controller.reconcileViewingState()
        let seenLiveMsg = makeMessage(id: "assistant-seen-live", seq: 19, content: "你正在看这句", createdAt: currentNow.timeIntervalSince1970, runID: "run_seen_live", notificationKind: "result")
        controller.handleIncomingAssistantMessage(seenLiveMsg)
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.filter { $0.target.messageID == "assistant-seen-live" }.isEmpty && controller.unreadCount == 0)
        viewingChat = false
        controller.handleIncomingAssistantMessage(seenLiveMsg)
        try await Task.sleep(for: .milliseconds(30))
        precondition(fakeDelivery.delivered.filter { $0.target.messageID == "assistant-seen-live" }.isEmpty && controller.unreadCount == 0)

        // 6t. Stale launch cleanup aborted mid-await when Chat loses focus must NOT drop cleanup permanently; retrying when active succeeds.
        let retryDelivery = FakeNotificationDelivery()
        retryDelivery.staleDeliveredIdentifiers = ["momo-msg-stale-retry"]
        var retryViewing = true
        let retryController = DesktopNotifications(
            delivery: retryDelivery,
            defaults: defaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { _ in },
            openURL: { _ in true }
        )
        retryController.isChatActivelyViewed = { retryViewing }
        retryController.configure(isPreview: false)
        retryDelivery.onBeforeDeliveredLookup = { retryViewing = false }
        retryController.attach(store: store)
        try await Task.sleep(for: .milliseconds(30))
        precondition(retryDelivery.removedIdentifierBatches.isEmpty)
        retryDelivery.onBeforeDeliveredLookup = nil
        retryViewing = true
        retryController.reconcileViewingState()
        try await Task.sleep(for: .milliseconds(30))
        precondition(retryDelivery.removedIdentifierBatches.last == ["momo-msg-stale-retry"])

        // 6u. Sibling attached run settled as failed with error == nil (whose primary run already delivered failure message) must NOT emit a duplicate banner.
        viewingChat = false
        let siblingFailedRun = try decodeRun(["run_id": "run_fail_sibling_nil_err", "session_id": "s1", "status": "failed"])
        controller.handleLiveRunUpdated(previous: nil, current: siblingFailedRun)
        try await Task.sleep(for: .milliseconds(90))
        precondition(fakeDelivery.delivered.filter { $0.target.runID == "run_fail_sibling_nil_err" }.isEmpty)

        // 6v. Quiet-hours provider is evaluated lazily: suppressed / active-chat / disabled messages must trigger zero disk reads.
        var quietLookups = 0
        controller.quietHoursProvider = { quietLookups += 1; return earlyMorning }
        viewingChat = true
        controller.handleIncomingAssistantMessage(makeMessage(id: "assistant-lazy-active", seq: 21, createdAt: currentNow.timeIntervalSince1970, notificationKind: "result"))
        viewingChat = false
        controller.handleIncomingAssistantMessage(makeMessage(id: "assistant-lazy-ack", seq: 22, createdAt: currentNow.timeIntervalSince1970, notificationKind: "acknowledgement"))
        controller.handleIncomingAssistantMessage(makeMessage(id: "assistant-lazy-briefing", seq: 23, createdAt: currentNow.timeIntervalSince1970, notificationKind: "briefing"))
        precondition(quietLookups == 0)
        // Observable unreadCount triggers withObservationTracking when incremented and cleared.
        let observedUnreadChange = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = controller.unreadCount } onChange: { observedUnreadChange.withLock { $0 = true } }
        controller.handleIncomingAssistantMessage(makeMessage(id: "assistant-lazy-live", seq: 24, createdAt: currentNow.timeIntervalSince1970, notificationKind: "result"))
        precondition(quietLookups == 1)
        precondition(observedUnreadChange.withLock { $0 } && controller.unreadCount > 0)
        controller.quietHoursProvider = { earlyMorning }

        // 6w. System authorization as single source of truth:
        // - Revoking system permission clears active Dock badge & delivered banners immediately and suppresses subsequent alerts with zero quiet-hours disk reads.
        // - Fresh install with completed setup auto-requests system permission once without requiring any in-app toggle.
        // - Launch-race message arriving while cached status is .notDetermined silently promotes to badge+banner once async refresh confirms .authorized, and stays silent when still unauthorized.
        viewingChat = false
        precondition(controller.unreadCount > 0)
        fakeDelivery.status = .denied
        await controller.refreshAuthorizationStatus()
        precondition(controller.isDenied && controller.unreadCount == 0 && dockBadges.last == Optional<String>.none)
        quietLookups = 0
        controller.quietHoursProvider = { quietLookups += 1; return earlyMorning }
        controller.handleIncomingAssistantMessage(makeMessage(id: "assistant-denied-1", seq: 25, createdAt: currentNow.timeIntervalSince1970, notificationKind: "result"))
        try await Task.sleep(for: .milliseconds(30))
        precondition(quietLookups == 0 && controller.unreadCount == 0 && fakeDelivery.delivered.filter { $0.target.messageID == "assistant-denied-1" }.isEmpty)
        controller.quietHoursProvider = { earlyMorning }
        fakeDelivery.status = .authorized
        await controller.refreshAuthorizationStatus()

        let autoSuite = "com.momoagent.tests.desktop-notifications.auto.\(UUID().uuidString)"
        let autoDefaults = UserDefaults(suiteName: autoSuite)!
        defer { autoDefaults.removePersistentDomain(forName: autoSuite) }
        let autoDelivery = FakeNotificationDelivery()
        autoDelivery.status = .notDetermined
        autoDelivery.nextRequestedStatus = .authorized
        let autoController = DesktopNotifications(
            delivery: autoDelivery,
            defaults: autoDefaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { _ in },
            openURL: { _ in true }
        )
        autoController.configure(isPreview: false)
        autoController.start(setupCompleted: true)
        try await Task.sleep(for: .milliseconds(40))
        precondition(autoDelivery.requestCount == 1 && autoController.authorizationStatus == .authorized)

        let raceAuthDelivery = FakeNotificationDelivery()
        raceAuthDelivery.status = .authorized // OS already authorized, controller hasn't refreshed yet (.notDetermined)
        var raceBadges: [String?] = []
        let raceAuthController = DesktopNotifications(
            delivery: raceAuthDelivery,
            defaults: autoDefaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { raceBadges.append($0) },
            openURL: { _ in true }
        )
        raceAuthController.configure(isPreview: false)
        raceAuthController.isChatActivelyViewed = { false }
        raceAuthController.quietHoursProvider = { earlyMorning }
        raceAuthController.attach(store: store)
        precondition(raceAuthController.authorizationStatus == .notDetermined)
        raceAuthController.handleIncomingAssistantMessage(makeMessage(id: "assistant-race-auth-ok", seq: 26, createdAt: currentNow.timeIntervalSince1970, notificationKind: "result"))
        precondition(raceAuthController.unreadCount == 0 && raceBadges.isEmpty) // does not speculatively badge while .notDetermined
        try await Task.sleep(for: .milliseconds(40))
        precondition(raceAuthController.authorizationStatus == .authorized && raceAuthController.unreadCount == 1 && raceBadges.last == "1")
        precondition(raceAuthDelivery.delivered.filter { $0.target.messageID == "assistant-race-auth-ok" }.count == 1)

        let unauthDelivery = FakeNotificationDelivery()
        unauthDelivery.status = .notDetermined
        var unauthBadges: [String?] = []
        let unauthController = DesktopNotifications(
            delivery: unauthDelivery,
            defaults: autoDefaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { unauthBadges.append($0) },
            openURL: { _ in true }
        )
        unauthController.configure(isPreview: false)
        unauthController.isChatActivelyViewed = { false }
        unauthController.quietHoursProvider = { earlyMorning }
        unauthController.attach(store: store)
        unauthController.handleIncomingAssistantMessage(makeMessage(id: "assistant-unauth-still", seq: 27, createdAt: currentNow.timeIntervalSince1970, notificationKind: "result"))
        try await Task.sleep(for: .milliseconds(40))
        precondition(unauthController.unreadCount == 0 && unauthBadges.isEmpty && unauthDelivery.delivered.isEmpty)

        // 6x. Regression checks for single-source-of-truth authorization edge cases:
        // (1) Legacy beta UserDefaults key `desktopNotifications.enabled.v1 = false` is ignored when OS is authorized.
        let legacySuite = "com.momoagent.tests.desktop-notifications.legacy.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set(false, forKey: "desktopNotifications.enabled.v1")
        let legacyDelivery = FakeNotificationDelivery()
        legacyDelivery.status = .authorized
        var legacyBadges: [String?] = []
        let legacyController = DesktopNotifications(
            delivery: legacyDelivery,
            defaults: legacyDefaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { legacyBadges.append($0) },
            openURL: { _ in true }
        )
        legacyController.configure(isPreview: false)
        legacyController.isChatActivelyViewed = { false }
        legacyController.quietHoursProvider = { earlyMorning }
        legacyController.attach(store: store)
        await legacyController.refreshAuthorizationStatus()
        legacyController.handleIncomingAssistantMessage(makeMessage(id: "assistant-legacy-ignored", seq: 28, createdAt: currentNow.timeIntervalSince1970, notificationKind: "result"))
        try await Task.sleep(for: .milliseconds(40))
        precondition(legacyController.unreadCount == 1 && legacyBadges.last == "1")
        precondition(legacyDelivery.delivered.filter { $0.target.messageID == "assistant-legacy-ignored" }.count == 1)

        // (2) Quiet-hours message arriving while .notDetermined -> async .authorized behaves as .badgeOnly (zero banner).
        let quietRaceDelivery = FakeNotificationDelivery()
        quietRaceDelivery.status = .authorized
        var quietRaceBadges: [String?] = []
        let quietRaceController = DesktopNotifications(
            delivery: quietRaceDelivery,
            defaults: legacyDefaults,
            now: { night },
            calendar: cal,
            setDockBadge: { quietRaceBadges.append($0) },
            openURL: { _ in true }
        )
        quietRaceController.configure(isPreview: false)
        quietRaceController.isChatActivelyViewed = { false }
        quietRaceController.quietHoursProvider = { earlyMorning }
        quietRaceController.attach(store: store)
        quietRaceController.handleIncomingAssistantMessage(makeMessage(id: "assistant-quiet-race", seq: 29, createdAt: night.timeIntervalSince1970, notificationKind: "result"))
        try await Task.sleep(for: .milliseconds(40))
        precondition(quietRaceController.unreadCount == 1 && quietRaceBadges.last == "1" && quietRaceDelivery.delivered.isEmpty)

        // (3) Quiet-hours message when OS permission was revoked in background clears Dock badge after async refresh.
        quietRaceDelivery.status = .denied
        quietRaceController.handleIncomingAssistantMessage(makeMessage(id: "assistant-quiet-revoked", seq: 30, createdAt: night.timeIntervalSince1970, notificationKind: "result"))
        try await Task.sleep(for: .milliseconds(40))
        precondition(quietRaceController.isDenied && quietRaceController.unreadCount == 0 && quietRaceBadges.last == Optional<String>.none)

        // (4) Re-granting system permission in macOS Settings and returning to foreground (refreshAuthorizationStatus) restores alerts.
        quietRaceDelivery.status = .authorized
        await quietRaceController.refreshAuthorizationStatus()
        precondition(!quietRaceController.isDenied)
        quietRaceController.handleIncomingAssistantMessage(makeMessage(id: "assistant-recovered", seq: 31, createdAt: night.timeIntervalSince1970, notificationKind: "result"))
        try await Task.sleep(for: .milliseconds(40))
        precondition(quietRaceController.unreadCount == 1 && quietRaceBadges.last == "1")

        // (5) While .notDetermined async status check is in flight, peeking at Chat (reconcileViewingState) and leaving again
        // must cancel both message and control (messageSeq == nil) notifications so no phantom alert fires.
        let peekDelivery = FakeNotificationDelivery()
        peekDelivery.status = .authorized
        var peekViewing = false
        var peekBadges: [String?] = []
        let peekController = DesktopNotifications(
            delivery: peekDelivery,
            defaults: legacyDefaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { peekBadges.append($0) },
            openURL: { _ in true }
        )
        peekController.configure(isPreview: false)
        peekController.isChatActivelyViewed = { peekViewing }
        peekController.quietHoursProvider = { earlyMorning }
        peekController.attach(store: store)
        peekDelivery.onBeforeStatusCheck = {
            peekViewing = true
            peekController.reconcileViewingState()
            peekViewing = false
        }
        let peekCtrlRun = try decodeRun([
            "run_id": "run_ctrl_peek",
            "session_id": "s1",
            "status": "waiting_for_approval",
            "execution_generation": 1,
            "pending_controls": [[
                "prompt_id": "p_peek",
                "kind": "approval",
                "prompt": "确认？",
                "choices": ["allow", "deny"],
            ]],
        ])
        peekController.handleLiveRunUpdated(previous: nil, current: peekCtrlRun)
        try await Task.sleep(for: .milliseconds(40))
        precondition(peekController.unreadCount == 0 && peekBadges.isEmpty && peekDelivery.delivered.isEmpty)

        // (6) While .notDetermined async status check is in flight, resetForMigration + same-connection re-attach must not revive stale alert.
        let migRaceDelivery = FakeNotificationDelivery()
        migRaceDelivery.status = .authorized
        var migRaceBadges: [String?] = []
        let migRaceController = DesktopNotifications(
            delivery: migRaceDelivery,
            defaults: legacyDefaults,
            now: { currentNow },
            calendar: cal,
            setDockBadge: { migRaceBadges.append($0) },
            openURL: { _ in true }
        )
        migRaceController.configure(isPreview: false)
        migRaceController.isChatActivelyViewed = { false }
        migRaceController.quietHoursProvider = { earlyMorning }
        migRaceController.attach(store: store)
        migRaceDelivery.onBeforeStatusCheck = {
            migRaceDelivery.onBeforeStatusCheck = nil
            migRaceController.resetForMigration(clearState: true)
            migRaceController.attach(store: store)
        }
        migRaceController.handleIncomingAssistantMessage(makeMessage(id: "assistant-mig-race", seq: 32, createdAt: currentNow.timeIntervalSince1970, notificationKind: "result"))
        try await Task.sleep(for: .milliseconds(40))
        precondition(migRaceController.unreadCount == 0 && migRaceBadges.isEmpty && migRaceDelivery.delivered.isEmpty)

        // (7) Custom notification sound resolution: top-level Contents/Resources/momo_notify.caf resolves to named UNNotificationSound; missing or nested resource falls back to .default.
        let soundPlistData = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.momoagent.tests.soundbundle", "CFBundlePackageType": "BNDL"],
            format: .xml, options: 0
        )
        func makeSoundBundle(_ name: String, relativeSoundPath: String? = nil) throws -> Bundle {
            let root = tempDir.appendingPathComponent("\(name).bundle", isDirectory: true)
            let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try soundPlistData.write(to: root.appendingPathComponent("Contents/Info.plist"))
            if let rel = relativeSoundPath {
                let dst = resources.appendingPathComponent(rel)
                try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("caff".utf8).write(to: dst)
            }
            return Bundle(url: root)!
        }
        let soundName = SystemDesktopNotificationDelivery.notificationSoundFilename
        let expectedNamedSound = UNNotificationSound(named: UNNotificationSoundName(rawValue: soundName))
        let soundPayload = DesktopNotificationPayload(
            identifier: "momo-sound-check", title: "MoMo 有新回复", body: "团子轻蹦测试",
            threadIdentifier: "momo-chat-sound-test", target: target
        )
        let emptyBundle = try makeSoundBundle("EmptySoundTest")
        let nestedBundle = try makeSoundBundle("NestedSoundTest", relativeSoundPath: "Nested/\(soundName)")
        let populatedBundle = try makeSoundBundle("PopulatedSoundTest", relativeSoundPath: soundName)
        let populatedContent = SystemDesktopNotificationDelivery.makeNotificationContent(for: soundPayload, bundle: populatedBundle)
        precondition(populatedContent.title == soundPayload.title && populatedContent.body == soundPayload.body)
        precondition(populatedContent.threadIdentifier == soundPayload.threadIdentifier)
        precondition(populatedContent.sound == expectedNamedSound && expectedNamedSound != .default)
        precondition(DesktopNotificationPolicy.parseTarget(from: populatedContent.userInfo) == target)
        precondition(SystemDesktopNotificationDelivery.makeNotificationContent(for: soundPayload, bundle: emptyBundle).sound == .default)
        precondition(SystemDesktopNotificationDelivery.resolveNotificationSound(in: nestedBundle) == .default)

        print("PASS: DesktopNotificationsChecks")
    }
}
