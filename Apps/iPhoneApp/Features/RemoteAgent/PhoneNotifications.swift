import Foundation
import Observation
import UIKit
import UserNotifications
import MoMoAgentClient

@MainActor @Observable
final class PhoneNotifications {
    private struct Runtime {
        var token: String?, registrationID = UUID(), lastRegistrationAttempt: Date?, registeredID: UUID?
        var refreshing = false, revokePending = UserDefaults.standard.bool(forKey: "notifications.revokePending")
        var polling: Task<Void, Never>?, failureReceiptIdentity: UUID?
        var reportedFailures: Set<String> = [], reportingFailures: Set<String> = []
        var badgeAuthTask: Task<Void, Never>?, badgeDebounceTask: Task<Void, Never>?, badgeDrainTask: Task<Void, Never>?
        var pendingBadgeTarget: (count: Int, force: Bool)?, lastAppliedBadge: Int?
        var lastObservedUnreadCount = 0, reconciledBadgeInCurrentForeground = false
    }

    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    private var lastStatus: (clientID: UUID, value: AgentPushStatus)?
    var status: AgentPushStatus? {
        guard let s = lastStatus, agent?.connection != nil, s.clientID == agent?.desktopClientID else { return nil }
        return s.value
    }
    private(set) var busy = false
    private(set) var navigationRevision = 0
    private(set) var route = AgentNotificationRoute()
    private(set) var focusedTarget: AgentNotificationTarget?
    var chatVisible = false {
        didSet {
            if !chatVisible { visibleMessageIDs = []; visibleFailedRuns = []; if oldValue { flushDebouncedBadgeIfNeeded() } }
        }
    }
    var desktopVisible = false { didSet { if desktopVisible && !oldValue { flushDebouncedBadgeIfNeeded() } } }
    private(set) var visibleMessageIDs: Set<String> = []
    private(set) var visibleControlKeys: Set<String> = []
    private(set) var visibleFailedRuns: Set<String> = []
    private var enabled = UserDefaults.standard.object(forKey: "notifications.enabled") as? Bool ?? true

    @ObservationIgnored weak var agent: PhoneRemoteAgent?
    @ObservationIgnored private var rt = Runtime()
    @ObservationIgnored var setSystemBadgeCount: @MainActor (Int) async throws -> Void = { try await UNUserNotificationCenter.current().setBadgeCount($0) }
    @ObservationIgnored var fetchDeliveredNotifications: @MainActor () async -> [UNNotification] = { await UNUserNotificationCenter.current().deliveredNotifications() }
    @ObservationIgnored var currentApplicationState: @MainActor () -> UIApplication.State = { UIApplication.shared.applicationState }

    private static let badgeOptionKey = "notifications.badgeOptionRequested.v1"
    private static func clampedBadge(_ count: Int) -> Int { min(999, max(0, count)) }
    private var center: UNUserNotificationCenter { .current() }
    private var allowed: Bool { [.authorized, .provisional, .ephemeral].contains(authorization) }
    var isOn: Bool { enabled && allowed }
    var needsSystemSettings: Bool { authorization == .denied }
    var title: String {
        if !enabled || authorization == .denied { return String(localized: "已关闭") }
        if status?.configured != true { return String(localized: "暂未启用") }
        return isOn && status?.registered == true ? String(localized: "已开启") : String(localized: "未开启")
    }

    func start() { Task { await ensureBadgeAuthorizationIfNeeded(); registerIfNeeded(); syncAppBadge() } }

    private func ensureBadgeAuthorizationIfNeeded() async {
        if let existing = rt.badgeAuthTask { await existing.value; return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let settings = await self.center.notificationSettings()
            self.authorization = settings.authorizationStatus
            guard self.allowed, self.enabled else { return }
            if settings.badgeSetting == .enabled { UserDefaults.standard.set(true, forKey: Self.badgeOptionKey); return }
            guard self.currentApplicationState() == .active, !UserDefaults.standard.bool(forKey: Self.badgeOptionKey) else { return }
            if (try? await self.center.requestAuthorization(options: [.alert, .sound, .badge])) != nil {
                UserDefaults.standard.set(true, forKey: Self.badgeOptionKey)
                self.authorization = await self.center.notificationSettings().authorizationStatus
            }
        }
        rt.badgeAuthTask = task; await task.value
        if rt.badgeAuthTask == task { rt.badgeAuthTask = nil }
    }

    private var foregroundPollInterval: Duration {
        guard !rt.revokePending, route.pending == nil, let status else { return .seconds(15) }
        if !status.configured { return .seconds(300) }
        if !enabled || authorization == .denied { return rt.registeredID == nil ? .seconds(300) : .seconds(15) }
        return (allowed && rt.token != nil && rt.registeredID == rt.registrationID && status.enabled && status.registered) ? .seconds(300) : .seconds(15)
    }

    func foreground() {
        rt.lastAppliedBadge = nil; rt.reconciledBadgeInCurrentForeground = false; syncAppBadge()
        guard rt.polling == nil else { return }
        rt.polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard (try? await Task.sleep(for: self?.foregroundPollInterval ?? .seconds(300))) != nil else { return }
            }
        }
    }

    func background() {
        rt.polling?.cancel(); rt.polling = nil
        let hadChat = chatVisible; chatVisible = false
        if !hadChat { flushDebouncedBadgeIfNeeded() }
    }

    func registered(_ data: Data) {
        rt.token = data.map { String(format: "%02x", $0) }.joined()
        rt.registrationID = UUID(); rt.registeredID = nil
        Task { await refresh() }
    }

    func registrationFailed() { rt.registeredID = nil; rt.token = nil }

    private func registerIfNeeded() {
        guard allowed, enabled, rt.token == nil, rt.lastRegistrationAttempt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true else { return }
        rt.lastRegistrationAttempt = Date(); UIApplication.shared.registerForRemoteNotifications()
    }

    func refresh() async {
        await ensureBadgeAuthorizationIfNeeded(); registerIfNeeded()
        guard !Task.isCancelled, !rt.refreshing, let agent, agent.store?.canContactServer != false, let client = agent.desktopClient else { return }
        rt.refreshing = true; let identity = agent.desktopClientID; defer { rt.refreshing = false }
        var gotStatus = false
        do {
            if rt.revokePending || !enabled || authorization == .denied {
                try await client.revokePush()
                guard identity == agent.desktopClientID else { return }
                rt.revokePending = false; UserDefaults.standard.set(false, forKey: "notifications.revokePending"); rt.registeredID = nil
            }
            let found = try await client.pushStatus()
            guard !Task.isCancelled, identity == agent.desktopClientID else { return }
            gotStatus = true; lastStatus = (identity, found)
            if allowed && enabled, let token = rt.token, rt.registeredID != rt.registrationID || !found.enabled {
                guard let topic = Bundle.main.bundleIdentifier, ["com.xiyee.momoagent.ios", "com.momoagent.ios", "com.momoagent.ios.beta"].contains(topic),
                      let env = Bundle.main.object(forInfoDictionaryKey: "MoMoPushEnvironment") as? String, ["development", "production"].contains(env) else { return }
                let reg = rt.registrationID
                let result = try await client.registerPush(token: token, registrationID: reg, topic: topic, environment: env)
                guard !Task.isCancelled, identity == agent.desktopClientID else { return }
                rt.registeredID = reg; lastStatus = (identity, result)
            }
            await restoreTarget()
        } catch {
            guard !Task.isCancelled, identity == agent.desktopClientID else { return }
            if !gotStatus { lastStatus = nil }
            if case AgentClientError.http(401, _, _, _) = error { agent.store?.recordConnectionFailure(error); route.clear() }
        }
    }

    func enable() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        authorization = await center.notificationSettings().authorizationStatus
        if needsSystemSettings {
            if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
            return
        }
        guard let granted = try? await center.requestAuthorization(options: [.alert, .sound, .badge]) else { return }
        UserDefaults.standard.set(true, forKey: Self.badgeOptionKey)
        authorization = await center.notificationSettings().authorizationStatus
        if granted {
            enabled = true; UserDefaults.standard.set(true, forKey: "notifications.enabled")
            UIApplication.shared.registerForRemoteNotifications(); syncAppBadge(force: true)
        }
    }

    func disable() async {
        enabled = false; rt.revokePending = true
        UserDefaults.standard.set(false, forKey: "notifications.enabled")
        UserDefaults.standard.set(true, forKey: "notifications.revokePending")
        UIApplication.shared.unregisterForRemoteNotifications(); clearAppBadge()
        await refresh()
    }

    func open(_ target: AgentNotificationTarget) {
        guard agent?.store?.canContactServer != false, route.open(target, connection: agent?.connection) else { return }
        focusedTarget = target; navigationRevision += 1
        guard let agent, let store = agent.store, target.matches(store.connection) else { return }
        agent.connectionManager.wakeIfBackedOff(); agent.prepareForNotificationOpen()
        if target.kind == "final", let messageID = target.messageID {
            store.requestNotificationCatchUp(throughMessageID: messageID) { [weak self] outcome in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if outcome == .exhausted, self.route.pending?.messageID == messageID { self.route.clear() }
                    await self.restoreTarget()
                }
            }
        } else {
            store.requestNotificationSnapshotCatchUp { [weak self] _ in Task { @MainActor [weak self] in await self?.restoreTarget() } }
        }
    }

    func shouldSuppress(_ target: AgentNotificationTarget) -> Bool {
        guard let conn = agent?.connection, target.matches(conn), chatVisible, !desktopVisible, currentApplicationState() == .active else { return false }
        return target.isVisible(messageIDs: visibleMessageIDs, controlKeys: visibleControlKeys, failedRunIDs: visibleFailedRuns)
    }

    func handleUnreadStateChanged(unread: Int, initialSynced: Bool) {
        let clamped = Self.clampedBadge(unread), droppedToZero = rt.lastObservedUnreadCount > 0 && clamped == 0
        rt.lastObservedUnreadCount = clamped
        let initialReconcile = initialSynced && !rt.reconciledBadgeInCurrentForeground
        if initialReconcile { rt.reconciledBadgeInCurrentForeground = true }
        syncAppBadge(force: initialReconcile || (droppedToZero && !initialSynced))
    }

    private func resolvedBadgeTarget(force: Bool) -> (count: Int, force: Bool)? {
        guard let agent, agent.connection != nil, let store = agent.store, enabled else { return (0, force || rt.lastAppliedBadge == nil) }
        let unread = Self.clampedBadge(store.unreadMessageCount)
        return (unread == 0 && !store.initialMessagesSynced && !force) ? nil : (unread, force)
    }

    func syncAppBadge(force: Bool = false, immediate: Bool = false) {
        guard let target = resolvedBadgeTarget(force: force) else { return }
        if !immediate && target.count > 0 && chatVisible && !desktopVisible && currentApplicationState() == .active {
            rt.badgeDebounceTask?.cancel()
            rt.badgeDebounceTask = Task { @MainActor [weak self] in
                guard (try? await Task.sleep(for: .milliseconds(350))) != nil, let self, !Task.isCancelled else { return }
                self.rt.badgeDebounceTask = nil; self.syncAppBadge(force: target.force, immediate: true)
            }
        } else {
            rt.badgeDebounceTask?.cancel(); rt.badgeDebounceTask = nil
            enqueueBadge(target.count, force: target.force)
        }
    }

    func syncAppBadgeNow(force: Bool = false) async {
        rt.badgeDebounceTask?.cancel(); rt.badgeDebounceTask = nil
        guard let target = resolvedBadgeTarget(force: force) else { return }
        await applyBadgeSerialized(target.count, force: target.force)
    }

    func clearAppBadge() {
        rt.badgeDebounceTask?.cancel(); rt.badgeDebounceTask = nil; rt.lastObservedUnreadCount = 0
        enqueueBadge(0, force: rt.lastAppliedBadge == nil)
    }

    private func flushDebouncedBadgeIfNeeded() { if rt.badgeDebounceTask != nil { syncAppBadge(immediate: true) } }

    func handleBackgroundPush(target: AgentNotificationTarget, fetchResult: UIBackgroundFetchResult, apnsBadge: Int?) async {
        guard enabled, let conn = agent?.connection, target.matches(conn) else { return }
        if currentApplicationState() == .active { if !shouldSuppress(target) { syncAppBadge() }; return }
        let store = agent?.store, storeUnread = Self.clampedBadge(store?.unreadMessageCount ?? 0)
        if fetchResult != .failed {
            if storeUnread > 0 { await applyBadgeSerialized(storeUnread, force: true); return }
            if target.kind == "final", let id = target.messageID, store?.messages.contains(where: { $0.id == id }) == true {
                await applyBadgeSerialized(0, force: true); return
            }
        }
        if let apnsBadge {
            let norm = Self.clampedBadge(apnsBadge)
            if storeUnread > norm { await applyBadgeSerialized(storeUnread, force: true) } else { rt.lastAppliedBadge = norm }
        } else {
            let delivered = await matchingDelivered(for: conn) { _ in true }.count
            await applyBadgeSerialized(max(storeUnread, delivered, 1), force: true)
        }
    }

    private func enqueueBadge(_ count: Int, force: Bool) {
        rt.pendingBadgeTarget = (Self.clampedBadge(count), (rt.pendingBadgeTarget?.force ?? false) || force)
        _ = startBadgeDrainIfNeeded()
    }

    private func applyBadgeSerialized(_ count: Int, force: Bool) async {
        rt.pendingBadgeTarget = (Self.clampedBadge(count), (rt.pendingBadgeTarget?.force ?? false) || force)
        await startBadgeDrainIfNeeded().value
    }

    @discardableResult
    private func startBadgeDrainIfNeeded() -> Task<Void, Never> {
        if let existing = rt.badgeDrainTask { return existing }
        let task = Task { @MainActor [weak self] in
            defer { self?.rt.badgeDrainTask = nil }
            while let self, let next = self.rt.pendingBadgeTarget {
                self.rt.pendingBadgeTarget = nil
                guard next.force || self.rt.lastAppliedBadge != next.count else { continue }
                if (try? await self.setSystemBadgeCount(next.count)) != nil { self.rt.lastAppliedBadge = next.count }
            }
        }
        rt.badgeDrainTask = task; return task
    }

    func rendered(messageIDs: Set<String>, failedRunIDs: Set<String>) {
        visibleMessageIDs = messageIDs; visibleFailedRuns = failedRunIDs
        guard chatVisible, !desktopVisible, currentApplicationState() == .active, let store = agent?.store else { return }
        if let target = focusedTarget, target.messageID.map({ messageIDs.contains($0) }) == true { focusedTarget = nil }
        if let client = agent?.desktopClient, let id = agent?.desktopClientID {
            if rt.failureReceiptIdentity != id { rt.failureReceiptIdentity = id; rt.reportedFailures = []; rt.reportingFailures = [] }
            let fresh = failedRunIDs.subtracting(rt.reportedFailures).subtracting(rt.reportingFailures)
            if !fresh.isEmpty {
                rt.reportingFailures.formUnion(fresh)
                Task {
                    defer { if rt.failureReceiptIdentity == id { rt.reportingFailures.subtract(fresh) } }
                    if (try? await client.markFailedRunsVisible(fresh)) != nil, rt.failureReceiptIdentity == id {
                        rt.reportedFailures.formUnion(fresh); await removeVisibleNotifications()
                    }
                }
            }
        }
        guard let seq = store.messages.filter({ $0.sourceSession == nil && messageIDs.contains($0.id) }).map(\.seq).max() else { return }
        let prevSeen = store.lastSeenMessageSequence ?? 0
        Task {
            let ack = await store.markVisibleMessagesRead(through: seq)
            let curSeen = store.lastSeenMessageSequence ?? 0
            if ack || curSeen > prevSeen { await removeReadNotifications(through: max(store.acknowledgedReadSequence, curSeen)) }
            await restoreTarget()
        }
    }

    func controlVisible(_ run: AgentRun, _ control: AgentControl, visible: Bool) {
        guard let gen = run.executionGeneration else { return }
        let key = "\(run.runID):\(gen):\(control.promptID)"
        if visible { visibleControlKeys.insert(key) } else { visibleControlKeys.remove(key) }
        guard visible, chatVisible, !desktopVisible, currentApplicationState() == .active else { return }
        Task { try? await agent?.desktopClient?.markControlsVisible([(run, control)]); await removeVisibleNotifications(); await restoreTarget() }
    }

    private func restoreTarget() async {
        guard let target = route.pending, let store = agent?.store else { return }
        if !target.matches(store.connection) || !store.canContactServer { route.clear(); return }
        let received: Bool = switch target.kind {
        case "final": target.messageID.map { id in store.messages.contains { $0.id == id } } ?? false
        case "failed": store.sharedRuns.contains { $0.runID == target.runID && $0.status == "failed" }
        case "needs_input":
            store.sharedRuns.contains { r in
                r.runID == target.runID && (r.isTerminal || (r.executionGeneration ?? 0) > (target.executionGeneration ?? 0)
                    || (r.executionGeneration == target.executionGeneration && r.pendingControls?.contains { $0.promptID == target.controlID } == true))
            }
        default: false
        }
        if received { route.clear() }
    }

    private func matchingDelivered(for connection: AgentConnection, where predicate: (AgentNotificationTarget) -> Bool) async -> [String] {
        await fetchDeliveredNotifications().compactMap { n in
            guard let v = n.request.content.userInfo["momo"] as? [AnyHashable: Any],
                  let t = AgentNotificationTarget.parse(v), t.matches(connection), predicate(t) else { return nil }
            return n.request.identifier
        }
    }

    private func removeVisibleNotifications() async {
        guard chatVisible, !desktopVisible, let conn = agent?.connection else { return }
        let ids = await matchingDelivered(for: conn) { $0.isVisible(messageIDs: visibleMessageIDs, controlKeys: visibleControlKeys, failedRunIDs: visibleFailedRuns) }
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    private func removeReadNotifications(through seq: Int) async {
        guard let store = agent?.store else { return }
        let ids = await matchingDelivered(for: store.connection) { t in
            t.messageID.flatMap { id in store.messages.first { $0.id == id } }.map { $0.seq <= seq } ?? false
        }
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }
}
