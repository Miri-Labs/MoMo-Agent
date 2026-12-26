import Foundation
import Observation
import UIKit
import UserNotifications
import MoMoAgentClient

@MainActor @Observable
final class PhoneNotifications {
    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    private var lastStatus: (clientID: UUID, value: AgentPushStatus)?
    var status: AgentPushStatus? {
        guard let lastStatus, agent?.connection != nil, lastStatus.clientID == agent?.desktopClientID else { return nil }
        return lastStatus.value
    }
    private(set) var busy = false
    private(set) var navigationRevision = 0
    private(set) var route = AgentNotificationRoute()
    private(set) var focusedTarget: AgentNotificationTarget?
    var chatVisible = false {
        didSet {
            if !chatVisible {
                visibleMessageIDs = []
                visibleFailedRuns = []
                if oldValue { flushDebouncedBadgeIfNeeded() }
            }
        }
    }
    var desktopVisible = false {
        didSet {
            if desktopVisible && !oldValue { flushDebouncedBadgeIfNeeded() }
        }
    }
    private(set) var visibleMessageIDs: Set<String> = []
    private(set) var visibleControlKeys: Set<String> = []
    private(set) var visibleFailedRuns: Set<String> = []
    @ObservationIgnored weak var agent: PhoneRemoteAgent?
    @ObservationIgnored private var token: String?
    @ObservationIgnored private var registrationID = UUID()
    @ObservationIgnored private var lastRegistrationAttempt: Date?
    @ObservationIgnored private var registeredID: UUID?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var revokePending = UserDefaults.standard.bool(forKey: "notifications.revokePending")
    private var enabled = UserDefaults.standard.object(forKey: "notifications.enabled") as? Bool ?? true
    @ObservationIgnored private var polling: Task<Void,Never>?
    @ObservationIgnored private var failureReceiptIdentity: UUID?
    @ObservationIgnored private var reportedFailures: Set<String> = []
    @ObservationIgnored private var reportingFailures: Set<String> = []
    @ObservationIgnored private var badgeAuthTask: Task<Void, Never>?
    @ObservationIgnored private var badgeDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var badgeDrainTask: Task<Void, Never>?
    @ObservationIgnored private var pendingBadgeTarget: (count: Int, force: Bool)?
    @ObservationIgnored private var lastAppliedBadge: Int?
    @ObservationIgnored private var lastObservedUnreadCount = 0
    @ObservationIgnored private var reconciledBadgeInCurrentForeground = false
    @ObservationIgnored var setSystemBadgeCount: @MainActor (Int) async throws -> Void = {
        try await UNUserNotificationCenter.current().setBadgeCount($0)
    }
    @ObservationIgnored var fetchDeliveredNotifications: @MainActor () async -> [UNNotification] = {
        await UNUserNotificationCenter.current().deliveredNotifications()
    }
    @ObservationIgnored var currentApplicationState: @MainActor () -> UIApplication.State = {
        UIApplication.shared.applicationState
    }
    private static let badgeOptionRequestedKey = "notifications.badgeOptionRequested.v1"
    private static func clampedBadge(_ count: Int) -> Int { min(999, max(0, count)) }
    private var center: UNUserNotificationCenter { .current() }
    var title: String {
        if !enabled || authorization == .denied { return String(localized: "已关闭") }
        if status?.configured != true { return String(localized: "暂未启用") }
        return isOn && status?.registered == true ? String(localized: "已开启") : String(localized: "未开启")
    }
    private var allowed: Bool { authorization == .authorized || authorization == .provisional || authorization == .ephemeral }
    // The switch represents this iPhone's consent, not the Mac's registration receipt.
    var isOn: Bool { enabled && allowed }
    var needsSystemSettings: Bool { authorization == .denied }

    func start() {
        Task {
            await ensureBadgeAuthorizationIfNeeded()
            registerIfNeeded()
            syncAppBadge()
        }
    }
    private func ensureBadgeAuthorizationIfNeeded() async {
        if let existing = badgeAuthTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let settings = await self.center.notificationSettings()
            self.authorization = settings.authorizationStatus
            guard self.allowed, self.enabled else { return }
            if settings.badgeSetting == .enabled {
                UserDefaults.standard.set(true, forKey: Self.badgeOptionRequestedKey)
                return
            }
            // Only perform the one-time silent badge option upgrade while foreground active,
            // and persist the flag strictly after requestAuthorization succeeds.
            guard self.currentApplicationState() == .active,
                  !UserDefaults.standard.bool(forKey: Self.badgeOptionRequestedKey) else { return }
            do {
                _ = try await self.center.requestAuthorization(options: [.alert, .sound, .badge])
                UserDefaults.standard.set(true, forKey: Self.badgeOptionRequestedKey)
                self.authorization = await self.center.notificationSettings().authorizationStatus
            } catch { /* Notification consent does not gate pairing, chat or recordings. */ }
        }
        badgeAuthTask = task
        await task.value
        if badgeAuthTask == task { badgeAuthTask = nil }
    }
    private var foregroundPollInterval: Duration {
        guard !revokePending, route.pending == nil, let status else { return .seconds(15) }
        if !status.configured { return .seconds(300) }
        if !enabled || authorization == .denied {
            return registeredID == nil ? .seconds(300) : .seconds(15)
        }
        if allowed, token != nil, registeredID == registrationID, status.enabled, status.registered {
            return .seconds(300)
        }
        return .seconds(15)
    }

    func foreground() {
        // APNs may have updated the system icon badge while the app was suspended.
        lastAppliedBadge = nil
        reconciledBadgeInCurrentForeground = false
        syncAppBadge()
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let interval = self?.foregroundPollInterval ?? .seconds(300)
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }
    func background() {
        polling?.cancel(); polling = nil
        let hadChat = chatVisible
        chatVisible = false
        if !hadChat { flushDebouncedBadgeIfNeeded() }
    }
    func registered(_ data: Data) {
        token = data.map { String(format: "%02x", $0) }.joined()
        registrationID = UUID(); registeredID = nil
        Task { await refresh() }
    }
    func registrationFailed() { registeredID = nil; token = nil }
    private func registerIfNeeded() {
        guard allowed, enabled, token == nil,
              lastRegistrationAttempt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true else { return }
        lastRegistrationAttempt = Date()
        UIApplication.shared.registerForRemoteNotifications()
    }
    func refresh() async {
        await ensureBadgeAuthorizationIfNeeded()
        registerIfNeeded()
        guard !Task.isCancelled, !refreshing, let agent, agent.store?.canContactServer != false, let client = agent.desktopClient else { return }
        refreshing = true
        let identity = agent.desktopClientID
        defer { refreshing = false }
        var obtainedStatus = false
        do {
            if revokePending || !enabled || authorization == .denied {
                try await client.revokePush()
                guard identity == agent.desktopClientID else { return }
                revokePending = false; UserDefaults.standard.set(false, forKey: "notifications.revokePending")
                registeredID = nil
            }
            let found = try await client.pushStatus()
            guard !Task.isCancelled, identity == agent.desktopClientID else { return }
            obtainedStatus = true
            lastStatus = (identity, found)
            if allowed && enabled, let token, registeredID != registrationID || found.enabled == false {
                guard let topic = Bundle.main.bundleIdentifier,
                      ["com.xiyee.momoagent.ios", "com.momoagent.ios", "com.momoagent.ios.beta"].contains(topic),
                      let environment = Bundle.main.object(forInfoDictionaryKey: "MoMoPushEnvironment") as? String,
                      ["development","production"].contains(environment) else { return }
                let registration = registrationID
                let result = try await client.registerPush(token: token, registrationID: registration,
                    topic: topic, environment: environment)
                guard !Task.isCancelled, identity == agent.desktopClientID else { return }
                registeredID = registration; lastStatus = (identity, result)
            }
            await restoreTarget()
        } catch {
            // Push availability never replaces chat errors; only a proven revoked pairing stops its requests.
            guard !Task.isCancelled, identity == agent.desktopClientID else { return }
            if !obtainedStatus { lastStatus = nil }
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
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            UserDefaults.standard.set(true, forKey: Self.badgeOptionRequestedKey)
            authorization = await center.notificationSettings().authorizationStatus
            if granted {
                enabled = true; UserDefaults.standard.set(true, forKey: "notifications.enabled")
                UIApplication.shared.registerForRemoteNotifications()
                syncAppBadge(force: true)
            }
        } catch { /* Notification consent does not gate pairing, chat or recordings. */ }
    }
    func disable() async {
        enabled = false; revokePending = true
        UserDefaults.standard.set(false, forKey: "notifications.enabled")
        UserDefaults.standard.set(true, forKey: "notifications.revokePending")
        UIApplication.shared.unregisterForRemoteNotifications()
        clearAppBadge()
        await refresh()
    }
    func open(_ target: AgentNotificationTarget) {
        guard agent?.store?.canContactServer != false, route.open(target, connection: agent?.connection) else { return }
        focusedTarget = target
        navigationRevision += 1
        guard let agent, let store = agent.store, target.matches(store.connection) else { return }
        agent.connectionManager.wakeIfBackedOff()
        agent.prepareForNotificationOpen()
        if target.kind == "final", let messageID = target.messageID {
            let startCatchUp: @MainActor () -> Void = { [weak self, weak agent, weak store] in
                guard let self, let agent, let store, self.agent === agent, agent.store === store else { return }
                store.requestNotificationCatchUp(throughMessageID: messageID) { [weak self] outcome in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if outcome == .exhausted, self.route.pending?.messageID == messageID {
                            self.route.clear()
                        }
                        await self.restoreTarget()
                    }
                }
                if store.hasActiveNotificationCatchUp {
                    agent.armNotificationSilentSocketWatchdog()
                }
            }
            if agent.needsStaleRelayResetForNotificationOpen {
                Task { @MainActor in
                    await agent.resetStaleRelayForNotificationOpenIfNeeded()
                    startCatchUp()
                }
            } else {
                startCatchUp()
            }
        } else {
            let startSnapshotCatchUp: @MainActor () -> Void = { [weak self, weak agent, weak store] in
                guard let self, let agent, let store, self.agent === agent, agent.store === store else { return }
                store.requestNotificationSnapshotCatchUp { [weak self] _ in
                    Task { @MainActor [weak self] in
                        await self?.restoreTarget()
                    }
                }
                if store.hasActiveNotificationCatchUp {
                    agent.armNotificationSilentSocketWatchdog()
                }
            }
            if agent.needsStaleRelayResetForNotificationOpen {
                Task { @MainActor in
                    await agent.resetStaleRelayForNotificationOpenIfNeeded()
                    startSnapshotCatchUp()
                }
            } else {
                startSnapshotCatchUp()
            }
        }
    }
    func shouldSuppress(_ target: AgentNotificationTarget) -> Bool {
        guard let connection = agent?.connection, target.matches(connection), chatVisible, !desktopVisible,
              currentApplicationState() == .active else { return false }
        return target.isVisible(messageIDs: visibleMessageIDs, controlKeys: visibleControlKeys, failedRunIDs: visibleFailedRuns)
    }
    func handleUnreadStateChanged(unread: Int, initialSynced: Bool) {
        let clamped = Self.clampedBadge(unread)
        let droppedToZero = lastObservedUnreadCount > 0 && clamped == 0
        lastObservedUnreadCount = clamped
        let needsInitialReconcile = initialSynced && !reconciledBadgeInCurrentForeground
        if needsInitialReconcile {
            reconciledBadgeInCurrentForeground = true
        }
        // Force once after initial sync (reconciles any APNs badge applied while suspended),
        // or when an offline read clears locally cached unread messages to zero.
        syncAppBadge(force: needsInitialReconcile || (droppedToZero && !initialSynced))
    }
    private func resolvedBadgeTarget(force: Bool) -> (count: Int, force: Bool)? {
        guard let agent, agent.connection != nil, let store = agent.store, enabled else {
            return (0, force || lastAppliedBadge == nil)
        }
        let unread = Self.clampedBadge(store.unreadMessageCount)
        // Preserve any APNs-applied badge on cold launch / resume until the store has synced
        // fresh server state or observed a real local read transition.
        if unread == 0 && !store.initialMessagesSynced && !force {
            return nil
        }
        return (unread, force)
    }
    func syncAppBadge(force: Bool = false, immediate: Bool = false) {
        guard let target = resolvedBadgeTarget(force: force) else { return }
        let shouldDebounce = !immediate && target.count > 0 && chatVisible && !desktopVisible && currentApplicationState() == .active
        if shouldDebounce {
            scheduleDebouncedBadge(force: target.force)
        } else {
            badgeDebounceTask?.cancel()
            badgeDebounceTask = nil
            enqueueBadge(target.count, force: target.force)
        }
    }
    func syncAppBadgeNow(force: Bool = false) async {
        badgeDebounceTask?.cancel()
        badgeDebounceTask = nil
        guard let target = resolvedBadgeTarget(force: force) else { return }
        await applyBadgeSerialized(target.count, force: target.force)
    }
    func clearAppBadge() {
        badgeDebounceTask?.cancel()
        badgeDebounceTask = nil
        lastObservedUnreadCount = 0
        enqueueBadge(0, force: lastAppliedBadge == nil)
    }
    private func flushDebouncedBadgeIfNeeded() {
        guard badgeDebounceTask != nil else { return }
        syncAppBadge(immediate: true)
    }
    func handleBackgroundPush(target: AgentNotificationTarget, fetchResult: UIBackgroundFetchResult, apnsBadge: Int?) async {
        guard enabled, let connection = agent?.connection, target.matches(connection) else { return }
        if currentApplicationState() == .active {
            if !shouldSuppress(target) {
                syncAppBadge()
            }
            return
        }
        let store = agent?.store
        let storeUnread = Self.clampedBadge(store?.unreadMessageCount ?? 0)
        if fetchResult != .failed {
            if storeUnread > 0 {
                await applyBadgeSerialized(storeUnread, force: true)
                return
            }
            if target.kind == "final", let id = target.messageID,
               store?.messages.contains(where: { $0.id == id }) == true {
                await applyBadgeSerialized(0, force: true)
                return
            }
        }
        if let apnsBadge {
            let normalized = Self.clampedBadge(apnsBadge)
            if storeUnread > normalized {
                await applyBadgeSerialized(storeUnread, force: true)
            } else {
                lastAppliedBadge = normalized
            }
        } else {
            let deliveredCount = await matchingDeliveredNotificationCount(for: connection)
            await applyBadgeSerialized(max(storeUnread, deliveredCount, 1), force: true)
        }
    }
    private func scheduleDebouncedBadge(force: Bool) {
        badgeDebounceTask?.cancel()
        badgeDebounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.badgeDebounceTask = nil
            self.syncAppBadge(force: force, immediate: true)
        }
    }
    private func enqueueBadge(_ count: Int, force: Bool) {
        mergePendingBadge(count: count, force: force)
        startBadgeDrainIfNeeded()
    }
    private func applyBadgeSerialized(_ count: Int, force: Bool) async {
        mergePendingBadge(count: count, force: force)
        let task = startBadgeDrainIfNeeded()
        await task.value
    }
    private func mergePendingBadge(count: Int, force: Bool) {
        let clamped = Self.clampedBadge(count)
        let mergedForce = (pendingBadgeTarget?.force ?? false) || force
        pendingBadgeTarget = (clamped, mergedForce)
    }
    @discardableResult
    private func startBadgeDrainIfNeeded() -> Task<Void, Never> {
        if let existing = badgeDrainTask { return existing }
        let task = Task { @MainActor [weak self] in
            defer { self?.badgeDrainTask = nil }
            while let self, let next = self.pendingBadgeTarget {
                self.pendingBadgeTarget = nil
                guard next.force || self.lastAppliedBadge != next.count else { continue }
                do {
                    try await self.setSystemBadgeCount(next.count)
                    self.lastAppliedBadge = next.count
                } catch {
                    // Leave lastAppliedBadge unchanged so a subsequent sync retries cleanly.
                }
            }
        }
        badgeDrainTask = task
        return task
    }
    private func matchingDeliveredNotificationCount(for connection: AgentConnection) async -> Int {
        let delivered = await fetchDeliveredNotifications()
        return delivered.reduce(into: 0) { count, notification in
            guard let value = notification.request.content.userInfo["momo"] as? [AnyHashable: Any],
                  let target = AgentNotificationTarget.parse(value),
                  target.matches(connection) else { return }
            count += 1
        }
    }
    func rendered(messageIDs: Set<String>, failedRunIDs: Set<String>) {
        visibleMessageIDs = messageIDs; visibleFailedRuns = failedRunIDs
        guard chatVisible, !desktopVisible, currentApplicationState() == .active, let store = agent?.store else { return }
        if let target = focusedTarget, target.messageID.map({ messageIDs.contains($0) }) == true { focusedTarget = nil }
        if let client = agent?.desktopClient, let identity = agent?.desktopClientID {
            if failureReceiptIdentity != identity {
                failureReceiptIdentity = identity; reportedFailures = []; reportingFailures = []
            }
            let fresh = failedRunIDs.subtracting(reportedFailures).subtracting(reportingFailures)
            if !fresh.isEmpty {
                reportingFailures.formUnion(fresh)
                Task {
                    defer { if failureReceiptIdentity == identity { reportingFailures.subtract(fresh) } }
                    do {
                        try await client.markFailedRunsVisible(fresh)
                        guard failureReceiptIdentity == identity else { return }
                        reportedFailures.formUnion(fresh)
                        await removeVisibleNotifications()
                    } catch { /* A later render retries the unacknowledged receipt. */ }
                }
            }
        }
        let rendered = store.messages.filter { $0.sourceSession == nil && messageIDs.contains($0.id) }
        guard let seq = rendered.map(\.seq).max() else { return }
        let previousLastSeen = store.lastSeenMessageSequence ?? 0
        Task {
            let acknowledged = await store.markVisibleMessagesRead(through: seq)
            let currentLastSeen = store.lastSeenMessageSequence ?? 0
            if acknowledged || currentLastSeen > previousLastSeen {
                await removeReadNotifications(through: max(store.acknowledgedReadSequence, currentLastSeen))
            }
            await restoreTarget()
        }
    }
    func controlVisible(_ run: AgentRun, _ control: AgentControl, visible: Bool) {
        guard let generation = run.executionGeneration else { return }
        let key = "\(run.runID):\(generation):\(control.promptID)"
        if visible { visibleControlKeys.insert(key) } else { visibleControlKeys.remove(key) }
        guard visible, chatVisible, !desktopVisible, currentApplicationState() == .active else { return }
        Task { try? await agent?.desktopClient?.markControlsVisible([(run,control)]); await removeVisibleNotifications(); await restoreTarget() }
    }
    private func restoreTarget() async {
        guard let target = route.pending, let store = agent?.store else { return }
        if !target.matches(store.connection) || !store.canContactServer { route.clear(); return }
        // Keep an offline target until the real content/control has reached this client's cache.
        let received: Bool
        switch target.kind {
        case "final": received = target.messageID.map { id in store.messages.contains { $0.id == id } } ?? false
        case "failed": received = store.sharedRuns.contains { $0.runID == target.runID && $0.status == "failed" }
        case "needs_input":
            received = store.sharedRuns.contains { run in
                guard run.runID == target.runID else { return false }
                return run.isTerminal || (run.executionGeneration ?? 0) > (target.executionGeneration ?? 0) ||
                    (run.executionGeneration == target.executionGeneration && run.pendingControls?.contains { $0.promptID == target.controlID } == true)
            }
        default: received = false
        }
        if received { route.clear() }
    }
    private func removeVisibleNotifications() async {
        guard chatVisible, !desktopVisible, let connection = agent?.connection else { return }
        let delivered = await fetchDeliveredNotifications()
        let ids = delivered.compactMap { notification -> String? in
            guard let value = notification.request.content.userInfo["momo"] as? [AnyHashable:Any],
                  let target = AgentNotificationTarget.parse(value), target.matches(connection),
                  target.isVisible(messageIDs: visibleMessageIDs, controlKeys: visibleControlKeys, failedRunIDs: visibleFailedRuns) else { return nil }
            return notification.request.identifier
        }
        guard !ids.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
    private func removeReadNotifications(through sequence: Int) async {
        guard let store = agent?.store else { return }
        let delivered = await fetchDeliveredNotifications()
        let ids = delivered.compactMap { notification -> String? in
            guard let value = notification.request.content.userInfo["momo"] as? [AnyHashable:Any],
                  let target = AgentNotificationTarget.parse(value), target.matches(store.connection),
                  let id = target.messageID, let message = store.messages.first(where: { $0.id == id }), message.seq <= sequence else { return nil }
            return notification.request.identifier
        }
        guard !ids.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
}
