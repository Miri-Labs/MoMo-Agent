import Foundation
import Network
import Observation
import MoMoAgentClient

@MainActor @Observable
final class PhoneMacConnectionManager {
    enum State {
        case idle, checking, ready, retrying, waitingForNetwork, authenticationRequired, unavailable

        var label: String {
            switch self {
            case .idle: String(localized: "已配对")
            case .checking: String(localized: "正在检查连接")
            case .ready: String(localized: "已连接")
            case .retrying: String(localized: "正在重连")
            case .waitingForNetwork: String(localized: "等待网络")
            case .authenticationRequired: String(localized: "需要重新配对")
            case .unavailable: String(localized: "暂不可用")
            }
        }
    }
    enum Trigger: String { case foreground, networkPath, manual, retry, requestFailure }
    private(set) var state = State.idle
    /// Explicit foreground transfer gate: requires an active foreground session confirmed `.ready`.
    var permitsForegroundTransfers: Bool { active && state == .ready }
    /// Explicit background delivery gate: allowed for OS-scheduled background passes unless pairing expired.
    var permitsBackgroundDelivery: Bool { state != .authenticationRequired }
    /// Backward-compatible alias for foreground transfer checks (`permitsForegroundTransfers`).
    var permitsTransfers: Bool { permitsForegroundTransfers }
    var isOffline: Bool { pathSatisfied == false || state == .waitingForNetwork }
    private(set) var lastConfirmedAt: Date?
    private(set) var restorationCount: UInt64 = 0
    var traceIDs: [String: String] { ["attempt": attemptID.uuidString, "generation": generation.uuidString] }
    @ObservationIgnored private var attemptID = UUID()
    @ObservationIgnored private var active = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var lastProof: ContinuousClock.Instant?
    @ObservationIgnored private var confirmations: UInt64 = 0
    @ObservationIgnored private var attempt: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var serverRetryAt: ContinuousClock.Instant?
    @ObservationIgnored private var pathRevision: UInt64 = 0
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var needsRestoreNotification = true
    @ObservationIgnored private var pathSignature: String?
    @ObservationIgnored private var pathSatisfied: Bool?
    @ObservationIgnored private var monitor: NWPathMonitor?

    private let canProbe: (Bool) -> Bool
    private let probe: (Trigger) async throws -> Void
    private let onFailure: (Error) -> Void
    private let onRestored: () -> Void
    private let onPathUpdate: ((NWPath) -> Void)?

    init(canProbe: @escaping (Bool) -> Bool,
         probe: @escaping (Trigger) async throws -> Void,
         onFailure: @escaping (Error) -> Void,
         onRestored: @escaping () -> Void,
         onPathUpdate: ((NWPath) -> Void)? = nil) {
        self.canProbe = canProbe
        self.probe = probe
        self.onFailure = onFailure
        self.onRestored = onRestored
        self.onPathUpdate = onPathUpdate
    }

    func foreground(monitor: NWPathMonitor? = NWPathMonitor()) {
        guard !active else { return }
        active = true
        request(.foreground)
        guard let monitor else { return }
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let satisfied = path.status == .satisfied
            let signature = Self.primaryPathSignature(for: path)
            Task { @MainActor in
                guard let self, let monitor, self.monitor === monitor else { return }
                // Update the underlying tailnet transport deterministically before probing on the new path.
                self.onPathUpdate?(path)
                self.pathChanged(signature: signature, satisfied: satisfied)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.momoagent.remote.path"))
    }

    /// Computes a path signature anchored to the primary active interface (wired > wifi > cellular > other)
    /// so iOS Wi-Fi Assist / multipath secondary cellular toggles do not cause spurious `.checking` pauses
    /// or forced tailnet wakes while real interface switches still re-probe immediately.
    private nonisolated static func primaryPathSignature(for path: NWPath) -> String {
        guard path.status == .satisfied else { return "false:none" }
        let orderedTypes: [(NWInterface.InterfaceType, String)] = [
            (.wiredEthernet, "wired"),
            (.wifi, "wifi"),
            (.cellular, "cellular"),
            (.other, "other"),
        ]
        for (type, label) in orderedTypes where path.usesInterfaceType(type) {
            let names = path.availableInterfaces
                .filter { $0.type == type }
                .map(\.name)
                .sorted()
                .joined(separator: ",")
            return "true:\(label):\(names)"
        }
        return "true:other"
    }

    func background() {
        active = false
        monitor?.cancel()
        monitor = nil
        pathSignature = nil
        pathSatisfied = nil
        reset(authenticationRequired: state == .authenticationRequired, preserveServerRetry: true)
    }

    func reset(authenticationRequired: Bool = false, clearHistory: Bool = false, preserveServerRetry: Bool = false) {
        generation = UUID()
        if !preserveServerRetry { serverRetryAt = nil }
        attempt?.cancel()
        attempt = nil
        cancelTimer()
        failures = 0
        needsRestoreNotification = true
        lastProof = nil
        if clearHistory { lastConfirmedAt = nil }
        state = authenticationRequired ? .authenticationRequired : .idle
    }

    func pathChanged(signature: String, satisfied: Bool) {
        let previous = pathSignature
        pathSignature = signature
        pathSatisfied = satisfied
        guard previous != signature else { return }
        if previous != nil || !satisfied {
            pathRevision &+= 1
            lastProof = nil
        }
        if !satisfied {
            cancelTimer()
            cancelInFlightAttempt()
            if canProbe(false), state != .authenticationRequired {
                state = .waitingForNetwork
                needsRestoreNotification = true
            }
        } else if previous != nil {
            // Cancel any probe still hanging on the previous/dead interface so recovery probes
            // immediately on the new primary interface instead of waiting for a 12-25s timeout.
            cancelInFlightAttempt()
            needsRestoreNotification = true
            request(.networkPath)
        }
    }

    private func cancelInFlightAttempt() {
        attempt?.cancel()
        attempt = nil
        attemptID = UUID()
    }

    func requestFailed(_ error: Error) {
        guard AgentTransportFailure.isSocketOrLinkFailure(error) else { return }
        if pathSatisfied == false {
            if canProbe(false), state != .authenticationRequired { state = .waitingForNetwork }
            return
        }
        if state == .ready, let lastProof, lastProof.duration(to: .now) < .seconds(2) { return }
        request(.requestFailure)
    }

    @discardableResult
    func request(_ trigger: Trigger) -> Task<Void, Never>? {
        guard active || trigger == .manual, canProbe(trigger == .manual) else { return nil }
        if let attempt { return attempt }
        guard state != .authenticationRequired || trigger == .manual else { return nil }
        if trigger == .requestFailure, state == .retrying { return nil }
        guard pathSatisfied != false || trigger == .manual else { return nil }
        if let serverRetryAt, serverRetryAt > .now {
            state = pathSatisfied == false ? .waitingForNetwork : .retrying
            if pathSatisfied != false { schedule(at: serverRetryAt, generation: generation) }
            return nil
        }
        cancelTimer()
        if trigger == .manual { failures = 0 }
        let generation = self.generation
        let seen = confirmations
        let revision = pathRevision
        let thisAttemptID = UUID()
        attemptID = thisAttemptID
        // Entering `.checking` sets `permitsTransfers = false`; ensure `confirmed()` notifies listeners
        // (e.g. `AudioUploadCoordinator`) once the probe succeeds so paused transfers always resume.
        needsRestoreNotification = true
        state = .checking
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.probe(trigger)
                try Task.checkCancellation()
                guard self.generation == generation, self.attemptID == thisAttemptID else { return }
                guard self.acceptsReply(from: revision) else { return }
                self.confirmed()
                self.attempt = nil
            } catch {
                guard self.generation == generation, self.attemptID == thisAttemptID, !Task.isCancelled else { return }
                guard self.acceptsReply(from: revision) else { return }
                self.attempt = nil
                if AgentTransportFailure.isTransient(error), self.confirmations != seen { return }
                if AgentTransportFailure.isCancelled(error) {
                    self.state = self.confirmations != seen ? .ready : .idle
                    return
                }
                if case AgentClientError.http(401, _, _, _) = error {
                    self.reset(authenticationRequired: true)
                    self.onFailure(error)
                    return
                }
                let transient = AgentTransportFailure.isTransient(error)
                self.needsRestoreNotification = true
                self.state = transient ? .retrying : .unavailable
                self.onFailure(error)
                guard self.generation == generation, transient, self.active, self.canProbe(false) else { return }
                self.scheduleRetry(error, generation: generation)
            }
        }
        attempt = task
        return task
    }

    private func acceptsReply(from revision: UInt64) -> Bool {
        guard pathSatisfied != false else {
            attempt = nil
            if state != .authenticationRequired { state = .waitingForNetwork }
            return false
        }
        guard revision == pathRevision else {
            attempt = nil
            if lastProof == nil { request(.networkPath) }
            return false
        }
        return true
    }

    func confirmed() {
        guard active || attempt != nil, pathSatisfied != false, canProbe(false), state != .authenticationRequired else { return }
        serverRetryAt = nil
        confirmations &+= 1
        cancelTimer()
        failures = 0
        state = .ready
        lastConfirmedAt = Date()
        lastProof = .now
        if active, needsRestoreNotification {
            needsRestoreNotification = false
            restorationCount &+= 1
            onRestored()
        }
    }

    private func scheduleRetry(_ error: Error, generation: UUID) {
        guard timer == nil, pathSatisfied != false else { return }
        let ceiling = min(15, 1.5 * pow(2, Double(min(failures, 4))))
        failures += 1
        var delay = Double.random(in: ceiling * 0.8...ceiling)
        if case AgentClientError.http(_, _, _, let retryAfter) = error, let retryAfter {
            serverRetryAt = .now.advanced(by: .seconds(retryAfter))
            delay = max(delay, retryAfter)
        }
        schedule(at: .now.advanced(by: .seconds(delay)), generation: generation)
    }

    private func schedule(at deadline: ContinuousClock.Instant, generation: UUID) {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, self.generation == generation else { return }
            self.timer = nil
            self.request(.retry)
        }
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
    }
}
