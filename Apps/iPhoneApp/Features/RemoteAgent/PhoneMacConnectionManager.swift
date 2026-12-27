import Foundation
import Network
import Observation
import MoMoAgentClient

/// Single transport retry & route-lifecycle owner for the iPhone <-> Mac link.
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

    enum Trigger: String { case foreground, networkPath, manual, retry, requestFailure, betterRoute }

    static let defaultBackoffResetAfter: Duration = .seconds(30)
    static let defaultMaxRetryBackoff: TimeInterval = 20.0
    static let defaultBetterRouteInterval: Duration = .seconds(60)

    private struct Runtime {
        var attemptID = UUID(), active = false, generation = UUID()
        var lastProof: ContinuousClock.Instant?, serverRetryAt: ContinuousClock.Instant?
        var pendingImmediateBetterRouteCheck = false, pendingPathProbe = false, needsRestoreNotification = true
        var attempt: Task<Void, Never>?, timer: Task<Void, Never>?, stabilityTimer: Task<Void, Never>?, betterRouteTask: Task<Void, Never>?
        var pathRevision: UInt64 = 0, failures = 0, pathUpdateSequence: UInt64 = 0
        var pathSignature: String?, pathSatisfied: Bool?, pathSessionID = UUID(), pathUpdateTask: Task<Void, Never>?
        var monitor: NWPathMonitor?, lastError: Error?
    }

    private(set) var state = State.idle
    private(set) var isProbingLiveSession = false
    private(set) var diagnosis: ConnectionDiagnosis?
    private(set) var lastHostStall: HostEventLoopStall?
    private(set) var lastRuntimeEpoch: String?
    var activeRouteKind: ConnectionRouteKind = .tailnet
    private(set) var lastConfirmedAt: Date?
    private(set) var restorationCount: UInt64 = 0
    private(set) var retryAttempts = 0
    private(set) var lastAttemptWasManual = false
    private(set) var lastTrigger: Trigger?

    var permitsForegroundTransfers: Bool { rt.active && state == .ready }
    var permitsBackgroundDelivery: Bool { state != .authenticationRequired }
    var permitsTransfers: Bool { permitsForegroundTransfers }
    var isOffline: Bool { rt.pathSatisfied == false || state == .waitingForNetwork }
    var isSilentRecovering: Bool {
        !lastAttemptWasManual && retryAttempts <= 1
            && (state == .retrying || (state == .checking && lastTrigger == .retry))
    }
    var traceIDs: [String: String] { ["attempt": rt.attemptID.uuidString, "generation": rt.generation.uuidString] }

    @ObservationIgnored var backoffResetAfter: Duration = defaultBackoffResetAfter
    @ObservationIgnored var maxRetryBackoff: TimeInterval = defaultMaxRetryBackoff
    @ObservationIgnored var betterRouteInterval: Duration = defaultBetterRouteInterval
    @ObservationIgnored private(set) var confirmations: UInt64 = 0
    @ObservationIgnored private var rt = Runtime()

    private let canProbe: (Bool) -> Bool
    private let probe: (Trigger) async throws -> Void
    private let onFailure: (Error) -> Void
    private let onRestored: () -> Void
    private let onProbeConfirmed: (() -> Void)?
    private let onPathUpdate: ((NWPath) async -> Void)?
    private let checkBetterRoute: (() async -> Bool)?
    private let diagnosticContext: (() -> (tailnetState: String?, pacError: Bool, controlPlaneWarning: String?))?

    init(canProbe: @escaping (Bool) -> Bool, probe: @escaping (Trigger) async throws -> Void,
         onFailure: @escaping (Error) -> Void, onRestored: @escaping () -> Void,
         onProbeConfirmed: (() -> Void)? = nil, onPathUpdate: ((NWPath) async -> Void)? = nil,
         checkBetterRoute: (() async -> Bool)? = nil,
         diagnosticContext: (() -> (tailnetState: String?, pacError: Bool, controlPlaneWarning: String?))? = nil) {
        self.canProbe = canProbe; self.probe = probe; self.onFailure = onFailure; self.onRestored = onRestored
        self.onProbeConfirmed = onProbeConfirmed; self.onPathUpdate = onPathUpdate
        self.checkBetterRoute = checkBetterRoute; self.diagnosticContext = diagnosticContext
    }

    func probeTimeout(for trigger: Trigger, tailnetCold: Bool = false) -> Duration {
        if activeRouteKind.isNearby { return .seconds(3) }
        switch trigger {
        case .betterRoute: return tailnetCold ? .seconds(12) : .seconds(5)
        case .manual: return .seconds(10)
        default: return tailnetCold ? .seconds(25) : .seconds(12)
        }
    }

    func foreground(monitor: NWPathMonitor? = NWPathMonitor()) {
        guard !rt.active else { return }
        rt.active = true; rt.pathSessionID = UUID()
        request(.foreground); startBetterRouteLoopIfNeeded()
        guard let monitor else { return }
        rt.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let satisfied = path.status == .satisfied, sig = Self.primaryPathSignature(for: path)
            DispatchQueue.main.async { [weak self, weak monitor] in
                MainActor.assumeIsolated {
                    guard let self, let monitor, self.rt.monitor === monitor else { return }
                    self.enqueuePathUpdate(signature: sig, satisfied: satisfied, monitor: monitor) { [weak self] in await self?.onPathUpdate?(path) }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.momoagent.remote.path"))
    }

    @discardableResult
    func enqueuePathUpdate(signature: String, satisfied: Bool, monitor: NWPathMonitor? = nil,
                           prePathUpdate: (() async -> Void)? = nil) -> Task<Void, Never> {
        let prev = rt.pathUpdateTask, sid = rt.pathSessionID
        rt.pathUpdateSequence &+= 1; let seq = rt.pathUpdateSequence
        let task = Task { @MainActor [weak self] in
            await prev?.value
            guard let self, !Task.isCancelled, self.rt.active, self.rt.pathSessionID == sid else { return }
            defer { if self.rt.pathUpdateSequence == seq { self.rt.pathUpdateTask = nil } }
            if let monitor, self.rt.monitor !== monitor { return }
            await prePathUpdate?()
            guard !Task.isCancelled, self.rt.active, self.rt.pathSessionID == sid else { return }
            if let monitor, self.rt.monitor !== monitor { return }
            self.pathChanged(signature: signature, satisfied: satisfied, startProbe: self.rt.pathUpdateSequence == seq)
        }
        rt.pathUpdateTask = task
        return task
    }

    private nonisolated static func primaryPathSignature(for path: NWPath) -> String {
        guard path.status == .satisfied else { return "false:none" }
        let vpns = path.availableInterfaces.filter { $0.type == .other && path.usesInterfaceType(.other) }.map(\.name).sorted()
        for (type, label) in [(NWInterface.InterfaceType.wiredEthernet, "wired"), (.wifi, "wifi"), (.cellular, "cellular"), (.other, "other")] where path.usesInterfaceType(type) {
            let names = path.availableInterfaces.filter { $0.type == type }.map(\.name).sorted()
            return formatPrimaryPathSignature(satisfied: true, primaryType: label, primaryNames: names, vpnNames: type == .other ? [] : vpns)
        }
        return formatPrimaryPathSignature(satisfied: true, primaryType: nil, primaryNames: [], vpnNames: vpns)
    }

    nonisolated static func formatPrimaryPathSignature(satisfied: Bool, primaryType: String?, primaryNames: [String], vpnNames: [String]) -> String {
        guard satisfied else { return "false:none" }
        let vpn = vpnNames.sorted(), vpnSuffix = vpn.isEmpty ? "" : "|vpn:\(vpn.joined(separator: ","))"
        guard let primaryType else { return "true:other\(vpnSuffix)" }
        let names = primaryNames.sorted().joined(separator: ",")
        return primaryType == "other" ? "true:other:\(names)" : "true:\(primaryType):\(names)\(vpnSuffix)"
    }

    func background() {
        rt.active = false; rt.pathSessionID = UUID(); rt.pathUpdateSequence &+= 1
        rt.pathUpdateTask?.cancel(); rt.pathUpdateTask = nil; rt.pendingPathProbe = false
        rt.monitor?.cancel(); rt.monitor = nil; rt.pathSignature = nil; rt.pathSatisfied = nil
        reset(authenticationRequired: state == .authenticationRequired, preserveServerRetry: true)
    }

    func reset(authenticationRequired: Bool = false, clearHistory: Bool = false, preserveServerRetry: Bool = false) {
        rt.generation = UUID()
        if !preserveServerRetry { rt.serverRetryAt = nil }
        [rt.attempt, rt.timer, rt.stabilityTimer, rt.betterRouteTask].forEach { $0?.cancel() }
        rt.attempt = nil; rt.timer = nil; rt.stabilityTimer = nil; rt.betterRouteTask = nil
        isProbingLiveSession = false; rt.failures = 0; retryAttempts = 0; lastAttemptWasManual = false; lastTrigger = nil
        rt.pendingImmediateBetterRouteCheck = false; rt.pendingPathProbe = false; rt.needsRestoreNotification = true
        rt.lastProof = nil; rt.lastError = nil
        if clearHistory { lastConfirmedAt = nil; lastHostStall = nil; lastRuntimeEpoch = nil }
        state = authenticationRequired ? .authenticationRequired : .idle
        updateDiagnosis()
    }

    func recordHostStall(_ stall: HostEventLoopStall?) {
        guard let stall, lastHostStall?.recordedAt != stall.recordedAt || lastHostStall?.durationMs != stall.durationMs else { return }
        lastHostStall = stall
    }

    func dismissHostStall() { lastHostStall = nil }

    @discardableResult
    func recordRuntimeEpoch(_ epoch: String?) -> Bool {
        guard let epoch, !epoch.isEmpty else { return false }
        let changed = lastRuntimeEpoch != nil && lastRuntimeEpoch != epoch
        lastRuntimeEpoch = epoch
        if changed { rt.needsRestoreNotification = true }
        return changed
    }

    func markRoutePromoted() { rt.needsRestoreNotification = true }

    func pathChanged(signature: String, satisfied: Bool, startProbe: Bool = true) {
        let prev = rt.pathSignature; rt.pathSignature = signature; rt.pathSatisfied = satisfied
        if prev == signature {
            if satisfied && startProbe && rt.pendingPathProbe { rt.pendingPathProbe = false; request(.networkPath) }
            return
        }
        if prev != nil || !satisfied { rt.pathRevision &+= 1; rt.lastProof = nil }
        if !satisfied {
            rt.pendingPathProbe = false; rt.timer?.cancel(); rt.timer = nil; rt.stabilityTimer?.cancel(); rt.stabilityTimer = nil
            cancelInFlightAttempt()
            if canProbe(false), state != .authenticationRequired { state = .waitingForNetwork; rt.needsRestoreNotification = true }
            updateDiagnosis()
        } else if prev != nil {
            cancelInFlightAttempt(); rt.needsRestoreNotification = true
            if activeRouteKind > .lan { rt.pendingImmediateBetterRouteCheck = true }
            if startProbe { rt.pendingPathProbe = false; request(.networkPath) } else { rt.pendingPathProbe = true }
        }
    }

    private func cancelInFlightAttempt() { rt.attempt?.cancel(); rt.attempt = nil; isProbingLiveSession = false; rt.attemptID = UUID() }

    func requestFailed(_ error: Error) {
        guard AgentTransportFailure.isSocketOrLinkFailure(error) else { return }
        if rt.pathSatisfied == false {
            if canProbe(false), state != .authenticationRequired { state = .waitingForNetwork; updateDiagnosis() }
            return
        }
        if state == .ready, let proof = rt.lastProof, proof.duration(to: .now) < .seconds(2) { return }
        request(.requestFailure)
    }

    @discardableResult
    func wakeIfBackedOff() -> Task<Void, Never>? {
        guard rt.active, rt.attempt == nil, rt.pathSatisfied != false,
              state == .retrying || state == .unavailable,
              rt.serverRetryAt.map({ $0 <= .now }) ?? true else { return nil }
        return request(.manual)
    }

    func retryBackoffCeiling(forFailures count: Int) -> TimeInterval {
        min(maxRetryBackoff, 1.5 * pow(2.0, Double(min(max(count, 0), 7))))
    }

    @discardableResult
    func request(_ trigger: Trigger) -> Task<Void, Never>? {
        guard rt.active || trigger == .manual, canProbe(trigger == .manual) else { return nil }
        if let attempt = rt.attempt { return attempt }
        guard state != .authenticationRequired || trigger == .manual else { return nil }
        if trigger == .requestFailure, state == .retrying { return nil }
        guard rt.pathSatisfied != false || trigger == .manual else { return nil }
        if let retryAt = rt.serverRetryAt, retryAt > .now, trigger != .manual {
            state = rt.pathSatisfied == false ? .waitingForNetwork : .retrying; updateDiagnosis()
            if rt.pathSatisfied != false { schedule(at: retryAt, generation: rt.generation) }
            return nil
        }
        rt.timer?.cancel(); rt.timer = nil
        let wasAuth = (state == .authenticationRequired)
        lastTrigger = trigger; lastAttemptWasManual = (trigger == .manual)
        if trigger == .manual { rt.failures = 0; retryAttempts = 0; rt.serverRetryAt = nil }
        let gen = rt.generation, seen = confirmations, rev = rt.pathRevision, id = UUID(); rt.attemptID = id

        if state == .ready && (trigger == .requestFailure || trigger == .betterRoute) { isProbingLiveSession = true }
        else { rt.needsRestoreNotification = true; isProbingLiveSession = false; state = .checking }

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.probe(trigger); try Task.checkCancellation()
                guard self.rt.generation == gen, self.rt.attemptID == id, self.acceptsReply(from: rev) else { return }
                self.isProbingLiveSession = false; self.confirmed(); self.rt.attempt = nil
            } catch {
                guard self.rt.generation == gen, self.rt.attemptID == id, !Task.isCancelled, self.acceptsReply(from: rev) else { return }
                self.rt.attempt = nil; self.isProbingLiveSession = false
                if AgentTransportFailure.isTransient(error), self.confirmations != seen { return }
                let err: Error = AgentTransportFailure.isCancelled(error) ? (self.confirmations != seen ? error : URLError(.networkConnectionLost)) : error
                if AgentTransportFailure.isCancelled(err) { return }
                if case AgentClientError.http(401, _, _, _) = err {
                    self.reset(authenticationRequired: true)
                    self.onFailure(err)
                    return
                }
                let transient = AgentTransportFailure.isTransient(err)
                self.rt.lastError = err; self.rt.stabilityTimer?.cancel(); self.rt.stabilityTimer = nil; self.rt.needsRestoreNotification = true
                let canRetry = self.rt.generation == gen && transient && self.rt.active && self.canProbe(false)
                if wasAuth && !canRetry { self.state = .authenticationRequired; self.updateDiagnosis(); self.onFailure(err); return }
                self.state = transient ? .retrying : .unavailable; self.updateDiagnosis(); self.onFailure(err)
                if canRetry { self.scheduleRetry(err, generation: gen) }
            }
        }
        rt.attempt = task
        return task
    }

    private func acceptsReply(from rev: UInt64) -> Bool {
        guard rt.pathSatisfied != false else {
            rt.attempt = nil; isProbingLiveSession = false
            if state != .authenticationRequired { state = .waitingForNetwork; updateDiagnosis() }
            return false
        }
        guard rev == rt.pathRevision else {
            rt.attempt = nil; isProbingLiveSession = false
            if rt.lastProof == nil { request(.networkPath) }
            return false
        }
        return true
    }

    func confirmed() {
        guard rt.active || rt.attempt != nil, rt.pathSatisfied != false, canProbe(false), state != .authenticationRequired else { return }
        rt.serverRetryAt = nil; confirmations &+= 1; rt.timer?.cancel(); rt.timer = nil
        isProbingLiveSession = false; lastTrigger = nil; rt.lastError = nil
        state = .ready; diagnosis = nil; lastConfirmedAt = Date(); rt.lastProof = .now
        if rt.failures > 0, rt.stabilityTimer == nil {
            let gen = rt.generation, delay = backoffResetAfter
            rt.stabilityTimer = Task { [weak self] in
                guard (try? await Task.sleep(for: delay)) != nil, let self, self.rt.generation == gen, self.state == .ready else { return }
                self.rt.failures = 0; self.retryAttempts = 0; self.rt.stabilityTimer = nil
            }
        }
        startBetterRouteLoopIfNeeded()
        if rt.pendingImmediateBetterRouteCheck {
            rt.pendingImmediateBetterRouteCheck = false
            let gen = rt.generation; Task { [weak self] in await self?.evaluateBetterRoute(generation: gen) }
        }
        if rt.active, rt.needsRestoreNotification { rt.needsRestoreNotification = false; restorationCount &+= 1; onRestored() }
        else if rt.active { onProbeConfirmed?() }
    }

    private func startBetterRouteLoopIfNeeded() {
        guard rt.active, checkBetterRoute != nil, rt.betterRouteTask == nil else { return }
        let gen = rt.generation, interval = betterRouteInterval
        rt.betterRouteTask = Task { [weak self] in
            while !Task.isCancelled, (try? await Task.sleep(for: interval)) != nil {
                guard let self, self.rt.generation == gen, self.rt.active else { return }
                await self.evaluateBetterRoute(generation: gen)
            }
        }
    }

    private func evaluateBetterRoute(generation gen: UUID) async {
        guard rt.generation == gen, rt.active, state == .ready, activeRouteKind > .lan, let checkBetterRoute else { return }
        guard await checkBetterRoute(), rt.generation == gen, rt.active else { return }
        if let inFlight = rt.attempt {
            await inFlight.value
            guard !Task.isCancelled, rt.generation == gen, rt.active, state == .ready else { return }
        }
        request(.betterRoute)
    }

    private func scheduleRetry(_ error: Error, generation: UUID) {
        guard rt.timer == nil, rt.pathSatisfied != false else { return }
        let ceiling = retryBackoffCeiling(forFailures: rt.failures)
        rt.failures += 1; retryAttempts += 1
        var delay = Double.random(in: ceiling * 0.75...ceiling)
        if case AgentClientError.http(_, _, _, let retryAfter) = error, let retryAfter {
            rt.serverRetryAt = .now.advanced(by: .seconds(retryAfter)); delay = max(delay, retryAfter)
        }
        updateDiagnosis(); schedule(at: .now.advanced(by: .seconds(delay)), generation: generation)
    }

    private func schedule(at deadline: ContinuousClock.Instant, generation: UUID) {
        guard rt.timer == nil else { return }
        rt.timer = Task { [weak self] in
            guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil, let self, self.rt.generation == generation else { return }
            self.rt.timer = nil; self.request(.retry)
        }
    }

    private func updateDiagnosis() {
        let ctx = diagnosticContext?()
        diagnosis = ConnectionDiagnosisEngine.diagnose(
            isOffline: isOffline, isAuthRequired: state == .authenticationRequired, routeKind: activeRouteKind,
            error: rt.lastError, attempts: retryAttempts, tailnetState: ctx?.tailnetState,
            pacError: ctx?.pacError ?? false, controlPlaneWarning: ctx?.controlPlaneWarning
        )
    }
}
