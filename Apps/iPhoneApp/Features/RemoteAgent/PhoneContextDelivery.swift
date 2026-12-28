import BackgroundTasks
import OSLog
import UIKit

/// One bounded background upload pass owns the transport until receipt, failure, or OS expiration.
@MainActor final class PhoneContextDelivery {
    typealias Begin = PhoneReplyContinuation.Begin
    private let begin: Begin, end: @MainActor (UIBackgroundTaskIdentifier) -> Void
    private let needsDelivery: @MainActor () -> Bool, deliver: @MainActor () async throws -> Void
    private let prepare: @MainActor () -> Void, suspend: @MainActor () -> Void
    private let cancel: @MainActor () -> Void, schedule: @MainActor (Bool) -> Void
    private let budget: Duration
    private var identifier: UIBackgroundTaskIdentifier = .invalid, generation = UUID()
    private var task: Task<Void, Never>?, timeout: Task<Void, Never>?, requested = false
    private var systemCompletions: [UUID: (Bool) -> Void] = [:]
    private(set) var isActive = false
    private(set) var currentPassDeadline: ContinuousClock.Instant?

    convenience init(needsDelivery: @escaping @MainActor () -> Bool, deliver: @escaping @MainActor () async throws -> Void,
                     prepare: @escaping @MainActor () -> Void, suspend: @escaping @MainActor () -> Void,
                     cancel: @escaping @MainActor () -> Void, schedule: @escaping @MainActor (Bool) -> Void,
                     budget: Duration = .seconds(25)) {
        self.init(needsDelivery: needsDelivery, deliver: deliver, prepare: prepare, suspend: suspend, cancel: cancel, schedule: schedule,
                  begin: { UIApplication.shared.beginBackgroundTask(withName: "Deliver recordings to Mac", expirationHandler: $0) },
                  end: { UIApplication.shared.endBackgroundTask($0) }, budget: budget)
    }

    init(needsDelivery: @escaping @MainActor () -> Bool, deliver: @escaping @MainActor () async throws -> Void,
         prepare: @escaping @MainActor () -> Void, suspend: @escaping @MainActor () -> Void,
         cancel: @escaping @MainActor () -> Void, schedule: @escaping @MainActor (Bool) -> Void,
         begin: @escaping Begin, end: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void, budget: Duration = .seconds(25)) {
        self.needsDelivery = needsDelivery; self.deliver = deliver; self.prepare = prepare; self.suspend = suspend
        self.cancel = cancel; self.begin = begin; self.end = end; self.schedule = schedule; self.budget = budget
    }

    func request() { request(systemID: nil, completion: nil) }
    func requestWithSystemGrant(id: UUID, completion: @escaping (Bool) -> Void) { request(systemID: id, completion: completion) }
    func expireSystemGrant(id: UUID) { if systemCompletions[id] != nil { expire() } }

    func runSystemTask(_ systemTask: BGTask) {
        let id = UUID()
        systemTask.expirationHandler = { @Sendable [weak self] in Task { @MainActor in self?.expireSystemGrant(id: id) } }
        requestWithSystemGrant(id: id) { systemTask.setTaskCompleted(success: $0) }
    }

    private func request(systemID: UUID?, completion: ((Bool) -> Void)?) {
        guard needsDelivery() else { completion?(true); schedule(false); return }
        if let systemID, let completion { systemCompletions[systemID] = completion }
        requested = true
        guard !isActive else { return }
        let owner = UUID(); generation = owner; isActive = true
        currentPassDeadline = ContinuousClock.now.advanced(by: budget)
        if systemID == nil {
            let id = begin { [weak self] in if self?.generation == owner { self?.expire() } }
            guard isActive else { if id != .invalid { end(id) }; return }
            identifier = id
            guard id != .invalid else { completePass(owner: owner, success: false, shouldSuspend: true); return }
        }
        schedule(true); prepare()
        task = Task { [weak self] in
            guard let self else { return }
            do {
                repeat { try Task.checkCancellation(); self.requested = false; try await self.deliver(); try Task.checkCancellation() } while self.requested
                self.completePass(owner: owner, success: true, shouldSuspend: true)
            } catch { self.completePass(owner: owner, success: false, shouldSuspend: true) }
        }
        timeout = Task { [weak self, budget] in
            guard (try? await Task.sleep(for: budget)) != nil, self?.generation == owner else { return }
            self?.expire()
        }
    }

    func expire() {
        guard isActive else { return }
        task?.cancel(); cancel()
        completePass(owner: generation, success: false, shouldSuspend: true)
    }

    func handOffToForeground() {
        guard isActive else { return }
        let owner = generation
        generation = UUID()
        requested = false
        completePass(owner: owner, success: true, shouldSuspend: false, ignoreOwnerCheck: true)
    }

    private func completePass(owner: UUID, success: Bool, shouldSuspend: Bool, ignoreOwnerCheck: Bool = false) {
        guard isActive, ignoreOwnerCheck || generation == owner else { return }
        isActive = false; currentPassDeadline = nil; task = nil; timeout?.cancel(); timeout = nil
        let id = identifier; identifier = .invalid
        if id != .invalid { end(id) }
        let completions = Array(systemCompletions.values); systemCompletions = [:]
        schedule(needsDelivery())
        if shouldSuspend { suspend() }
        completions.forEach { $0(success) }
    }
}

@MainActor enum PhoneContextDeliveryScheduler {
    static let identifier = (Bundle.main.bundleIdentifier ?? "com.momoagent.ios") + ".context.delivery"
    private static let logger = Logger(subsystem: "com.momoagent.ios", category: "ContextDelivery")
    private static var scheduleRevision = 0

    static func register(bootstrap: PhoneBootstrap) {
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            Task { @MainActor in
                bootstrap.initialize()
                guard let agent = bootstrap.runtime?.remoteAgent else { schedule(pending: true); task.setTaskCompleted(success: false); return }
                agent.contextDelivery.runSystemTask(task)
            }
        }
        if !ok { logger.error("Background context delivery registration failed") }
    }

    static func schedule(pending: Bool, minimumDelay: TimeInterval = 5 * 60) {
        scheduleRevision += 1; let rev = scheduleRevision
        guard pending else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier); return }
        let id = identifier, earliest = Date().addingTimeInterval(minimumDelay)
        BGTaskScheduler.shared.getPendingTaskRequests { @Sendable requests in
            let existing = requests.first { $0.identifier == id }, existingDate = existing?.earliestBeginDate, hasExisting = existing != nil
            Task { @MainActor in
                guard rev == scheduleRevision else { return }
                if hasExisting { guard let existingDate, existingDate > earliest else { return }; BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id) }
                let req = BGProcessingTaskRequest(identifier: id)
                req.requiresNetworkConnectivity = true; req.earliestBeginDate = earliest
                do { try BGTaskScheduler.shared.submit(req) }
                catch { logger.error("Background context delivery scheduling failed: \(String(describing: type(of: error)), privacy: .public)") }
            }
        }
    }
}
