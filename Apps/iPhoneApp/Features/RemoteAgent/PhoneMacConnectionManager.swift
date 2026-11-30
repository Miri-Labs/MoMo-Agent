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
    var permitsTransfers: Bool { state == .idle || state == .ready }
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
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var needsRestoreNotification = true
    @ObservationIgnored private var pathSignature: String?
    @ObservationIgnored private var pathSatisfied: Bool?
    @ObservationIgnored private var monitor: NWPathMonitor?

    private let canProbe: (Bool) -> Bool
    private let probe: (Trigger) async throws -> Void
    private let onFailure: (Error) -> Void
    private let onRestored: () -> Void

    init(canProbe: @escaping (Bool) -> Bool,
         probe: @escaping (Trigger) async throws -> Void,
         onFailure: @escaping (Error) -> Void,
         onRestored: @escaping () -> Void) {
        self.canProbe = canProbe
        self.probe = probe
        self.onFailure = onFailure
        self.onRestored = onRestored
    }

    func foreground(monitor: NWPathMonitor? = NWPathMonitor()) {
        guard !active else { return }
        active = true
        request(.foreground)
        guard let monitor else { return }
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
                .map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
            let satisfied = path.status == .satisfied
            Task { @MainActor in
                guard let self, let monitor, self.monitor === monitor else { return }
                self.pathChanged(signature: "\(satisfied):\(interfaces)", satisfied: satisfied)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.momoagent.remote.path"))
    }

    func background() {
        active = false
        monitor?.cancel()
        monitor = nil
        pathSignature = nil
        pathSatisfied = nil
        reset(authenticationRequired: state == .authenticationRequired)
    }

    func reset(authenticationRequired: Bool = false, clearHistory: Bool = false) {
        generation = UUID()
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
        if !satisfied {
            cancelTimer()
            if canProbe(false), state != .authenticationRequired {
                state = .waitingForNetwork
                needsRestoreNotification = true
            }
        } else if previous != nil {
            needsRestoreNotification = true
            request(.networkPath)
        }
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
        cancelTimer()
        if trigger == .manual { failures = 0 }
        let generation = self.generation
        let seen = confirmations
        let path = pathSignature
        attemptID = UUID()
        state = .checking
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.probe(trigger)
                try Task.checkCancellation()
                guard self.generation == generation else { return }
                self.confirmed()
                self.attempt = nil
            } catch {
                guard self.generation == generation, !Task.isCancelled else { return }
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
                self.state = transient ? (self.pathSatisfied == false ? .waitingForNetwork : .retrying) : .unavailable
                self.onFailure(error)
                guard self.generation == generation, transient, self.active, self.canProbe(false) else { return }
                if self.pathSatisfied == true, self.pathSignature != path {
                    self.request(.networkPath)
                } else {
                    self.scheduleRetry(error, generation: generation)
                }
            }
        }
        attempt = task
        return task
    }

    func confirmed() {
        guard active || attempt != nil, canProbe(false), state != .authenticationRequired else { return }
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
            delay = max(delay, retryAfter)
        }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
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
