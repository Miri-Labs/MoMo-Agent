import AppKit
import Foundation
import Observation
import UserNotifications
import MoMoAgentClient

enum DesktopNotificationCategory: Equatable, Sendable {
    case suppressed, taskResult, scheduledTask, proactive, confirmation, failure, briefing, weeklyWrapped

    var title: String {
        switch self {
        case .suppressed, .taskResult: String(localized: "MoMo 有新回复")
        case .scheduledTask: String(localized: "定时任务结果")
        case .proactive: String(localized: "MoMo 主动提醒")
        case .confirmation: String(localized: "需要你的确认")
        case .failure: String(localized: "任务未完成")
        case .briefing: String(localized: "今日简报")
        case .weeklyWrapped: String(localized: "本周周记已生成")
        }
    }
}

struct DesktopNotificationQuietHours: Equatable, Sendable {
    let enabled: Bool
    let start: String
    let end: String

    func contains(date: Date, calendar: Calendar = .current) -> Bool {
        guard enabled, let startMin = Self.minutes(from: start), let endMin = Self.minutes(from: end), startMin != endMin else { return false }
        let c = calendar.dateComponents([.hour, .minute], from: date)
        guard let h = c.hour, let m = c.minute else { return false }
        let local = h * 60 + m
        return startMin < endMin ? (local >= startMin && local < endMin) : (local >= startMin || local < endMin)
    }

    private static func minutes(from hhmm: String) -> Int? {
        let p = hhmm.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard p.count == 2, let h = Int(p[0]), let m = Int(p[1]), (0..<24).contains(h), (0..<60).contains(m) else { return nil }
        return h * 60 + m
    }
}

enum DesktopNotificationDecision: Equatable, Sendable { case suppress, badgeOnly, bannerAndBadge }

enum DesktopNotificationPolicy {
    static let maxPreviewCharacters = 140
    static let recentMessageWindow: TimeInterval = 15 * 60
    private static let allowedTargetIDScalars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))

    static func classify(message: ConversationMessage) -> DesktopNotificationCategory {
        guard message.role == "assistant", message.sourceSession == nil else { return .suppressed }
        if let kind = message.notificationKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !kind.isEmpty {
            switch kind {
            case "acknowledgement", "progress": return .suppressed
            case "briefing": return .briefing
            case "weekly_wrapped": return .weeklyWrapped
            case "failure": return .failure
            case "confirmation": return .confirmation
            case "scheduled": return .scheduledTask
            case "proactive": return ChatReplyReference.containsMomoChoicesBlock(message.content) ? .confirmation : .proactive
            case "result": return ChatReplyReference.containsMomoChoicesBlock(message.content) ? .confirmation : .taskResult
            default: break
            }
        }
        if let key = message.sourceKey {
            if key.hasPrefix("superagent:agy-ack-") || key.hasPrefix("speaker-decision:") { return .suppressed }
            if key.hasPrefix("superagent:agy-router-") && key.contains("-seg-") { return .suppressed }
            if key.hasPrefix("dream-briefing:") { return .briefing }
            if key.hasPrefix("weekly-wrapped:") { return .weeklyWrapped }
            if key.hasPrefix("chat-failure:") { return .failure }
            if key.hasPrefix("superagent:attention-") || key.hasPrefix("speaker-proposal:") { return .confirmation }
        }
        if ChatReplyReference.containsMomoChoicesBlock(message.content) { return .confirmation }
        if message.runID?.hasPrefix("run_proactive_") == true { return .proactive }
        return .taskResult
    }

    /// Allows `.notDetermined` through so `dispatchNotification` can verify live OS status asynchronously
    /// (covers cold-launch cache lag and deferred acceptance from macOS Notification Center).
    static func evaluate(
        category: DesktopNotificationCategory,
        systemAuthorization: UNAuthorizationStatus,
        briefingsEnabled: Bool,
        quietHours: @autoclosure () -> DesktopNotificationQuietHours,
        isChatActivelyViewed: Bool,
        now: Date,
        calendar: Calendar = .current
    ) -> DesktopNotificationDecision {
        guard systemAuthorization != .denied, category != .suppressed, !isChatActivelyViewed else { return .suppress }
        if (category == .briefing || category == .weeklyWrapped) && !briefingsEnabled { return .suppress }
        return quietHours().contains(date: now, calendar: calendar) ? .badgeOnly : .bannerAndBadge
    }

    static func previewBody(content: String, attachments: [AgentAttachment]?, category: DesktopNotificationCategory) -> String {
        var cleaned = ChatReplyReference.compactExcerpt(content, maxCharacters: maxPreviewCharacters + 40)
        for token in ["```", "**", "__", "~~", "`"] { cleaned = cleaned.replacingOccurrences(of: token, with: "") }
        while cleaned.hasPrefix("#") { cleaned = String(cleaned.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces) }
        cleaned = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !cleaned.isEmpty {
            return cleaned.count > maxPreviewCharacters
                ? String(cleaned.prefix(maxPreviewCharacters - 1)).trimmingCharacters(in: .whitespaces) + "…"
                : cleaned
        }
        if let name = attachments?.first?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return String(localized: "附件：\(name)")
        }
        switch category {
        case .confirmation: return String(localized: "打开 MoMo 查看并确认")
        case .failure: return String(localized: "打开 MoMo 查看详情")
        default: return String(localized: "打开 MoMo 查看新消息")
        }
    }

    static func sanitizedID(raw: String?, fallback: String) -> String {
        let candidate = (raw?.isEmpty == false ? raw! : fallback)
        var out = ""; out.reserveCapacity(min(candidate.count, 200))
        for scalar in candidate.unicodeScalars {
            if allowedTargetIDScalars.contains(scalar) { out.unicodeScalars.append(scalar) } else { out.append("-") }
            if out.utf8.count >= 196 { break }
        }
        return out.isEmpty ? "local-message" : out
    }

    static func parseTarget(from userInfo: [AnyHashable: Any]) -> AgentNotificationTarget? {
        (userInfo["momo"] as? [AnyHashable: Any]).flatMap(AgentNotificationTarget.parse)
    }

    private static func makeTarget(
        kind: String, connection: AgentConnection, deliveryID: UUID, runID: String,
        messageID: String? = nil, controlID: String? = nil, executionGeneration: Int? = nil
    ) -> AgentNotificationTarget {
        AgentNotificationTarget(
            kind: kind, instanceID: connection.instanceID, assistantID: connection.assistantID,
            conversationID: "conversation-" + connection.assistantID.uuidString.lowercased(),
            deliveryID: deliveryID, messageID: messageID, runID: runID, controlID: controlID,
            executionGeneration: executionGeneration
        )
    }

    static func makeMessageTarget(message: ConversationMessage, connection: AgentConnection, deliveryID: UUID = UUID()) -> AgentNotificationTarget {
        makeTarget(kind: "final", connection: connection, deliveryID: deliveryID,
                   runID: sanitizedID(raw: message.runID, fallback: message.sourceKey ?? message.id), messageID: message.id)
    }

    static func makeControlTarget(run: AgentRun, control: AgentControl, connection: AgentConnection, deliveryID: UUID = UUID()) -> AgentNotificationTarget? {
        guard !control.promptID.isEmpty, let gen = run.executionGeneration, gen > 0 else { return nil }
        return makeTarget(kind: "needs_input", connection: connection, deliveryID: deliveryID,
                          runID: sanitizedID(raw: run.runID, fallback: "run"),
                          controlID: sanitizedID(raw: control.promptID, fallback: "control"), executionGeneration: gen)
    }

    static func makeFailedRunTarget(run: AgentRun, connection: AgentConnection, deliveryID: UUID = UUID()) -> AgentNotificationTarget {
        makeTarget(kind: "failed", connection: connection, deliveryID: deliveryID,
                   runID: sanitizedID(raw: run.runID, fallback: "failed-run"))
    }
}

struct DesktopNotificationPayload: Equatable, Sendable {
    let identifier: String, title: String, body: String, threadIdentifier: String
    let target: AgentNotificationTarget
}

@MainActor
protocol DesktopNotificationDelivery: AnyObject {
    func installDelegate(_ delegate: UNUserNotificationCenterDelegate)
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization() async -> UNAuthorizationStatus
    func deliver(_ payload: DesktopNotificationPayload) async throws
    func removeDelivered(identifiers: [String])
    func deliveredIdentifiers(matching connection: AgentConnection) async -> [String]
}

@MainActor
final class SystemDesktopNotificationDelivery: DesktopNotificationDelivery {
    static let notificationSoundFilename = "momo_notify.caf"

    static func canUseUserNotificationCenter(bundleURL: URL, bundleIdentifier: String?) -> Bool {
        bundleURL.pathExtension.lowercased() == "app"
            && bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    static func resolveNotificationSound(in bundle: Bundle = .main) -> UNNotificationSound {
        bundle.url(forResource: notificationSoundFilename, withExtension: nil) != nil
            ? UNNotificationSound(named: UNNotificationSoundName(rawValue: notificationSoundFilename))
            : .default
    }

    static func makeNotificationContent(for payload: DesktopNotificationPayload, bundle: Bundle = .main) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = payload.title; content.body = payload.body
        content.sound = resolveNotificationSound(in: bundle)
        content.threadIdentifier = payload.threadIdentifier
        content.userInfo = ["momo": payload.target.userInfoPayload()]
        return content
    }

    private var center: UNUserNotificationCenter? {
        Self.canUseUserNotificationCenter(bundleURL: Bundle.main.bundleURL, bundleIdentifier: Bundle.main.bundleIdentifier)
            ? UNUserNotificationCenter.current()
            : nil
    }

    func installDelegate(_ delegate: UNUserNotificationCenterDelegate) { center?.delegate = delegate }
    func authorizationStatus() async -> UNAuthorizationStatus {
        guard let center else { return .notDetermined }
        return await center.notificationSettings().authorizationStatus
    }
    func requestAuthorization() async -> UNAuthorizationStatus {
        guard let center else { return .notDetermined }
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        return await center.notificationSettings().authorizationStatus
    }
    func deliver(_ payload: DesktopNotificationPayload) async throws {
        guard let center else { return }
        let content = Self.makeNotificationContent(for: payload)
        try await center.add(UNNotificationRequest(identifier: payload.identifier, content: content, trigger: nil))
    }
    func removeDelivered(identifiers: [String]) {
        guard !identifiers.isEmpty, let center else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
    func deliveredIdentifiers(matching connection: AgentConnection) async -> [String] {
        guard let center else { return [] }
        return await center.deliveredNotifications().compactMap { n in
            guard let t = DesktopNotificationPolicy.parseTarget(from: n.request.content.userInfo), t.matches(connection) else { return nil }
            return n.request.identifier
        }
    }
}

@MainActor @Observable
final class DesktopNotifications: NSObject {
    private struct UnreadEntry { let seq: Int?; var deliveredID: String? }
    private struct Runtime {
        private static let maxTrackedKeys = 512
        var attachedConnection: AgentConnection?
        var route = AgentNotificationRoute()
        var pendingColdTarget: AgentNotificationTarget?
        var notifiedKeyOrder: [String] = []
        var notifiedKeySet: Set<String> = []
        var unreadEntries: [String: UnreadEntry] = [:]
        var lastVisibleMessageIDs: Set<String> = []
        var lastAnchorMessageID: String?
        var pendingFailedRunTasks: [String: Task<Void, Never>] = [:]
        var staleCleanupTask: Task<Void, Never>?
        var cleanedStaleDeliveredOnLaunch = false
        var delegateInstalled = false
        var disabledForPreview = false
        var pendingWindowReveal = false
        var pendingScrollToLatest = false
        var unreadClearGeneration: UInt64 = 0

        mutating func recordNotifiedKey(_ key: String) {
            guard notifiedKeySet.insert(key).inserted else { return }
            notifiedKeyOrder.append(key)
            if notifiedKeyOrder.count > Self.maxTrackedKeys {
                notifiedKeySet.remove(notifiedKeyOrder.removeFirst())
            }
        }
    }

    private static let briefingsDefaultsKey = "desktopNotifications.briefingsEnabled.v1"
    private static let autoPromptedDefaultsKey = "desktopNotifications.autoPrompted.v1"

    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    private(set) var requestingAuthorization = false
    private(set) var focusedTarget: AgentNotificationTarget?
    private(set) var scrollToLatestRevision = 0
    private(set) var unreadCount = 0

    var briefingsEnabled: Bool {
        didSet {
            guard briefingsEnabled != oldValue else { return }
            defaults.set(briefingsEnabled, forKey: Self.briefingsDefaultsKey)
        }
    }

    var isDenied: Bool { authorizationStatus == .denied }
    var isNotDetermined: Bool { authorizationStatus == .notDetermined }
    private var isAuthorized: Bool { authorizationStatus == .authorized || authorizationStatus == .provisional }

    @ObservationIgnored private let delivery: DesktopNotificationDelivery
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let setDockBadge: @MainActor (String?) -> Void
    @ObservationIgnored private let openURL: (URL) -> Bool
    @ObservationIgnored private let failureCoalesceDelay: Duration

    @ObservationIgnored var isChatActivelyViewed: () -> Bool = { false }
    @ObservationIgnored var quietHoursProvider: () -> DesktopNotificationQuietHours = {
        DesktopNotificationQuietHours(enabled: true, start: "00:00", end: "06:30")
    }
    @ObservationIgnored private var openMainChatWindow: (@MainActor () -> Void)?
    @ObservationIgnored private weak var taskStore: RemoteTaskStore?
    @ObservationIgnored private var rt = Runtime()

    init(
        delivery: DesktopNotificationDelivery? = nil,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        calendar: Calendar = .current,
        setDockBadge: (@MainActor (String?) -> Void)? = nil,
        openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        failureCoalesceDelay: Duration = .milliseconds(350)
    ) {
        self.delivery = delivery ?? SystemDesktopNotificationDelivery()
        self.defaults = defaults; self.now = now; self.calendar = calendar
        self.setDockBadge = setDockBadge ?? { NSApplication.shared.dockTile.badgeLabel = $0 }
        self.openURL = openURL; self.failureCoalesceDelay = failureCoalesceDelay
        self.briefingsEnabled = defaults.object(forKey: Self.briefingsDefaultsKey) as? Bool ?? false
        super.init()
    }

    /// Synchronously installs UNUserNotificationCenterDelegate during launch so cold-start clicks are never dropped.
    func configure(isPreview: Bool) {
        rt.disabledForPreview = isPreview
        guard !isPreview, !rt.delegateInstalled else { return }
        rt.delegateInstalled = true
        delivery.installDelegate(self)
    }

    func installMainWindowOpener(_ opener: @escaping @MainActor () -> Void) {
        openMainChatWindow = opener
        if rt.pendingWindowReveal { rt.pendingWindowReveal = false; opener() }
    }

    func start(setupCompleted: Bool) {
        guard !rt.disabledForPreview else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.rt.disabledForPreview else { return }
            await self.refreshAuthorizationStatus()
            if setupCompleted { await self.autoRequestAuthorizationIfNeeded() }
            self.reconcileViewingState()
        }
    }

    func attach(store: RemoteTaskStore?) {
        if let prev = rt.attachedConnection, let next = store?.connection, !prev.hasSameIdentity(as: next) {
            resetForMigration(clearState: true)
        }
        taskStore = store
        guard let store else { cancelBackgroundTasks(); return }
        rt.attachedConnection = store.connection
        let pending = rt.pendingColdTarget
        rt.pendingColdTarget = nil
        if let pending, pending.matches(store.connection) { open(pending) } else { reconcileViewingState() }
    }

    func resetForMigration(clearState: Bool = true) {
        cancelBackgroundTasks()
        guard clearState else { return }
        clearUnreadAndDelivered()
        let keepPreview = rt.disabledForPreview, keepDelegate = rt.delegateInstalled
        let keepClearGeneration = rt.unreadClearGeneration
        rt = Runtime()
        rt.disabledForPreview = keepPreview; rt.delegateInstalled = keepDelegate
        rt.unreadClearGeneration = keepClearGeneration
        focusedTarget = nil
    }

    func refreshAuthorizationStatus() async {
        guard !rt.disabledForPreview else { return }
        let wasAuthorized = isAuthorized
        let status = await delivery.authorizationStatus()
        if authorizationStatus != status { authorizationStatus = status }
        if status == .denied || (wasAuthorized && !isAuthorized) { clearUnreadAndDelivered() }
    }

    func requestAuthorization() async {
        guard !rt.disabledForPreview, !requestingAuthorization else { return }
        requestingAuthorization = true; defer { requestingAuthorization = false }
        let wasAuthorized = isAuthorized
        authorizationStatus = await delivery.requestAuthorization()
        if authorizationStatus == .denied || (wasAuthorized && !isAuthorized) { clearUnreadAndDelivered() }
    }

    func openSystemNotificationSettings() {
        let bundleID = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        for raw in (bundleID.isEmpty ? [base] : ["\(base)?id=\(bundleID)", base]) {
            if let url = URL(string: raw), openURL(url) { return }
        }
    }

    func handleIncomingAssistantMessage(_ message: ConversationMessage) {
        guard !rt.disabledForPreview, let store = taskStore else { return }
        notifyAssistantMessage(message, category: DesktopNotificationPolicy.classify(message: message), store: store)
    }

    func handleLiveRunUpdated(previous: AgentRun?, current: AgentRun) {
        guard !rt.disabledForPreview, let store = taskStore else { return }
        if let controls = current.pendingControls, !controls.isEmpty, let gen = current.executionGeneration, gen > 0 {
            let previousIDs = previous?.executionGeneration == gen ? Set(previous?.pendingControls?.map(\.promptID) ?? []) : []
            for control in controls where !previousIDs.contains(control.promptID) {
                guard let target = DesktopNotificationPolicy.makeControlTarget(run: current, control: control, connection: store.connection) else { continue }
                let key = "ctrl:\(current.runID):\(gen):\(control.promptID)"
                guard !rt.notifiedKeySet.contains(key) else { continue }
                dispatchNotification(
                    category: .confirmation, dedupKey: key, identifier: "momo-ctrl-\(current.runID)-\(gen)-\(control.promptID)",
                    target: target, content: control.question ?? control.prompt ?? control.command ?? "",
                    attachments: nil, messageSeq: nil, connection: store.connection, now: now()
                )
            }
        }

        // Promote a retroactively-finalized segmented reply whose last bubble arrived while pacing was still open,
        // skipping runs aborted by a user barge-in (indicated by a newer user message in the strictly ordered transcript).
        if current.status == "completed", previous?.status != "completed", previous?.waitReason == "segmented_reply",
           let lastMsg = store.messages.last(where: { $0.runID == current.runID && $0.role == "assistant" && $0.sourceSession == nil }),
           lastMsg.notificationKind == "progress",
           !store.messages.contains(where: { $0.role == "user" && $0.sourceSession == nil && $0.seq > lastMsg.seq }) {
            let category: DesktopNotificationCategory = ChatReplyReference.containsMomoChoicesBlock(lastMsg.content)
                ? .confirmation
                : (current.runID.hasPrefix("run_proactive_") ? .proactive : .taskResult)
            notifyAssistantMessage(lastMsg, category: category, store: store)
        }

        if current.status == "failed", previous?.status != "failed",
           current.error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            let runID = current.runID, key = "fail:\(runID)"
            guard !rt.notifiedKeySet.contains(key), rt.pendingFailedRunTasks[runID] == nil else { return }
            let delay = failureCoalesceDelay
            rt.pendingFailedRunTasks[runID] = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !self.rt.disabledForPreview else { return }
                self.rt.pendingFailedRunTasks.removeValue(forKey: runID)
                guard !self.rt.notifiedKeySet.contains(key), let store = self.taskStore else { return }
                self.dispatchNotification(
                    category: .failure, dedupKey: key,
                    identifier: "momo-fail-\(DesktopNotificationPolicy.sanitizedID(raw: runID, fallback: "failed"))",
                    target: DesktopNotificationPolicy.makeFailedRunTarget(run: current, connection: store.connection),
                    content: current.error ?? "", attachments: nil, messageSeq: nil, connection: store.connection, now: self.now()
                )
            }
        }
    }

    func reconcileViewingState() {
        guard !rt.disabledForPreview, isChatActivelyViewed() else { return }
        if let id = focusedTarget?.messageID, isMessageCurrentlyVisible(id) { focusedTarget = nil }
        clearUnreadAndDelivered()
        guard !rt.cleanedStaleDeliveredOnLaunch, rt.staleCleanupTask == nil, let connection = taskStore?.connection else { return }
        rt.staleCleanupTask = Task { @MainActor [weak self] in
            defer { self?.rt.staleCleanupTask = nil }
            guard let self else { return }
            let stale = await self.delivery.deliveredIdentifiers(matching: connection)
            guard !Task.isCancelled, self.isChatActivelyViewed(),
                  self.taskStore?.connection.hasSameIdentity(as: connection) == true else { return }
            self.rt.cleanedStaleDeliveredOnLaunch = true
            let active = Set(self.rt.unreadEntries.values.compactMap(\.deliveredID))
            let toRemove = stale.filter { !active.contains($0) }
            if !toRemove.isEmpty { self.delivery.removeDelivered(identifiers: toRemove) }
        }
    }

    func reconcileReadSequence(_ lastSeenSequence: Int?) {
        guard !rt.disabledForPreview, let lastSeenSequence, !rt.unreadEntries.isEmpty else { return }
        var readKeys: [String] = [], readIdentifiers: [String] = []
        for (key, entry) in rt.unreadEntries where entry.seq.map({ $0 <= lastSeenSequence }) == true {
            readKeys.append(key)
            if let id = entry.deliveredID { readIdentifiers.append(id) }
        }
        guard !readKeys.isEmpty else { return }
        for key in readKeys { rt.unreadEntries.removeValue(forKey: key) }
        syncDockBadge()
        if !readIdentifiers.isEmpty { delivery.removeDelivered(identifiers: readIdentifiers) }
    }

    func markReadingPosition(visibleIDs: Set<String>, anchorID: String? = nil) {
        rt.lastVisibleMessageIDs = visibleIDs
        rt.lastAnchorMessageID = anchorID.map { $0.hasSuffix(":reply") ? String($0.dropLast(6)) : $0 }
        if let id = focusedTarget?.messageID, isMessageCurrentlyVisible(id) { focusedTarget = nil }
        reconcileViewingState()
    }

    func clearFocus() { focusedTarget = nil }

    func clearVisibleMessages() {
        rt.lastVisibleMessageIDs.removeAll()
        rt.lastAnchorMessageID = nil
        focusedTarget = nil
    }

    func consumePendingScrollToLatest() -> Bool {
        guard rt.pendingScrollToLatest else { return false }
        rt.pendingScrollToLatest = false
        return true
    }

    func open(_ target: AgentNotificationTarget) {
        guard !rt.disabledForPreview else { return }
        guard let store = taskStore else { rt.pendingColdTarget = target; revealMainChat(); return }
        guard store.canContactServer, rt.route.open(target, connection: store.connection) else { revealMainChat(); return }
        clearUnreadAndDelivered()
        if target.kind == "final", let messageID = target.messageID {
            focusedTarget = isMessageCurrentlyVisible(messageID) ? nil : target
            revealMainChat()
            store.requestNotificationCatchUp(throughMessageID: messageID) { [weak self] outcome in
                if outcome == .exhausted, self?.focusedTarget?.deliveryID == target.deliveryID { self?.focusedTarget = nil }
            }
        } else {
            focusedTarget = nil; rt.pendingScrollToLatest = true; scrollToLatestRevision &+= 1
            revealMainChat()
            store.requestNotificationSnapshotCatchUp()
        }
    }

    func shutdown() {
        cancelBackgroundTasks()
        if !rt.disabledForPreview { setDockBadge(nil) }
    }

    private func autoRequestAuthorizationIfNeeded() async {
        guard authorizationStatus == .notDetermined,
              !requestingAuthorization,
              !defaults.bool(forKey: Self.autoPromptedDefaultsKey) else { return }
        defaults.set(true, forKey: Self.autoPromptedDefaultsKey)
        await requestAuthorization()
    }

    private func revealMainChat() {
        if let opener = openMainChatWindow { opener() } else { rt.pendingWindowReveal = true }
    }

    private func isMessageCurrentlyVisible(_ messageID: String) -> Bool {
        rt.lastVisibleMessageIDs.contains(messageID) || rt.lastAnchorMessageID == messageID
    }

    private func notifyAssistantMessage(_ message: ConversationMessage, category: DesktopNotificationCategory, store: RemoteTaskStore) {
        guard category != .suppressed else { return }
        let key = "msg:\(message.id)"
        if category == .failure, let runID = message.runID, !runID.isEmpty {
            let failKey = "fail:\(runID)"
            rt.pendingFailedRunTasks.removeValue(forKey: runID)?.cancel()
            if rt.notifiedKeySet.contains(failKey) {
                rt.recordNotifiedKey(key)
                return
            }
            rt.recordNotifiedKey(failKey)
        }
        if let seen = store.lastSeenMessageSequence, message.seq <= seen { return }
        guard !rt.notifiedKeySet.contains(key) else { return }
        let currentDate = now()
        if message.createdAt > 0, currentDate.timeIntervalSince1970 - message.createdAt > DesktopNotificationPolicy.recentMessageWindow { return }
        dispatchNotification(
            category: category, dedupKey: key, identifier: "momo-msg-\(message.id)",
            target: DesktopNotificationPolicy.makeMessageTarget(message: message, connection: store.connection),
            content: message.content, attachments: message.attachments, messageSeq: message.seq,
            connection: store.connection, now: currentDate
        )
    }

    private func dispatchNotification(
        category: DesktopNotificationCategory, dedupKey: String, identifier: String, target: AgentNotificationTarget,
        content: String, attachments: [AgentAttachment]?, messageSeq: Int?, connection: AgentConnection, now currentDate: Date
    ) {
        let decision = DesktopNotificationPolicy.evaluate(
            category: category, systemAuthorization: authorizationStatus, briefingsEnabled: briefingsEnabled,
            quietHours: quietHoursProvider(), isChatActivelyViewed: isChatActivelyViewed(), now: currentDate, calendar: calendar
        )
        guard decision != .suppress else {
            if category != .suppressed { rt.recordNotifiedKey(dedupKey) }
            return
        }
        rt.recordNotifiedKey(dedupKey)
        let alreadyAuthorized = isAuthorized
        let clearGeneration = rt.unreadClearGeneration
        if alreadyAuthorized {
            rt.unreadEntries[dedupKey] = UnreadEntry(seq: messageSeq, deliveredID: nil)
            syncDockBadge()
        }

        let payload = decision == .bannerAndBadge ? DesktopNotificationPayload(
            identifier: identifier, title: category.title,
            body: DesktopNotificationPolicy.previewBody(content: content, attachments: attachments, category: category),
            threadIdentifier: "momo-chat-\(connection.assistantID.uuidString.lowercased())", target: target
        ) : nil
        Task { @MainActor [weak self] in
            guard let self, !self.rt.disabledForPreview else { return }
            await self.refreshAuthorizationStatus()
            guard self.isAuthorized, !self.isChatActivelyViewed(),
                  self.rt.unreadClearGeneration == clearGeneration,
                  self.taskStore?.connection.hasSameIdentity(as: connection) == true else { return }
            if !alreadyAuthorized {
                if let seq = messageSeq, let seen = self.taskStore?.lastSeenMessageSequence, seq <= seen { return }
                self.rt.unreadEntries[dedupKey] = UnreadEntry(seq: messageSeq, deliveredID: nil)
                self.syncDockBadge()
            } else if self.rt.unreadEntries[dedupKey] == nil {
                return
            }
            guard let payload else { return }
            guard (try? await self.delivery.deliver(payload)) != nil else { return }
            if var entry = self.rt.unreadEntries[dedupKey], self.isAuthorized, !self.isChatActivelyViewed(),
               self.rt.unreadClearGeneration == clearGeneration,
               self.taskStore?.connection.hasSameIdentity(as: connection) == true {
                entry.deliveredID = identifier
                self.rt.unreadEntries[dedupKey] = entry
            } else {
                self.delivery.removeDelivered(identifiers: [identifier])
            }
        }
    }

    private func syncDockBadge() {
        let count = min(999, rt.unreadEntries.count)
        if unreadCount != count { unreadCount = count }
        setDockBadge(count > 0 ? String(count) : nil)
    }

    private func clearUnreadAndDelivered() {
        rt.unreadClearGeneration &+= 1
        let delivered = rt.unreadEntries.values.compactMap(\.deliveredID)
        if !rt.unreadEntries.isEmpty || unreadCount != 0 {
            rt.unreadEntries.removeAll()
            unreadCount = 0
            setDockBadge(nil)
        }
        if !delivered.isEmpty { delivery.removeDelivered(identifiers: delivered) }
    }

    private func cancelBackgroundTasks() {
        for task in rt.pendingFailedRunTasks.values { task.cancel() }
        rt.pendingFailedRunTasks.removeAll()
        rt.staleCleanupTask?.cancel()
        rt.staleCleanupTask = nil
    }
}

extension DesktopNotifications: UNUserNotificationCenterDelegate {
    // Explicit completion-handler signatures match PhoneAppDelegate for Swift 6 MainActor safety.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let target = DesktopNotificationPolicy.parseTarget(from: notification.request.content.userInfo)
        nonisolated(unsafe) let finish = completionHandler
        Task { @MainActor [weak self] in
            guard let self, !self.rt.disabledForPreview, let target,
                  let connection = self.taskStore?.connection, target.matches(connection),
                  !self.isChatActivelyViewed() else { finish([]); return }
            finish([.banner, .sound, .list])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let target: AgentNotificationTarget? = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? DesktopNotificationPolicy.parseTarget(from: response.notification.request.content.userInfo) : nil
        nonisolated(unsafe) let finish = completionHandler
        Task { @MainActor [weak self] in
            if let target { self?.open(target) }
            finish()
        }
    }
}
