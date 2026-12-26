import Foundation
import Network
import Observation
import MoMoAgentClient

/// Single transport retry & route-lifecycle owner for the iPhone <-> Mac link:
/// - Serializes `NWPathMonitor` updates so transport resets complete before re-probing.
/// - Probes live `.ready` sessions non-disruptively without halting foreground transfers.
/// - Requires a 30s stability window before resetting exponential backoff (prevents flapping).
/// - Tracks server `runtime_epoch`, host stalls, better-route promotion, and structured diagnosis.
/// (Half-open sockets after wake or idle NAT drops self-heal in 1.5s inside the transport layer.)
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

    enum Trigger: String {
        case foreground, networkPath, manual, retry, requestFailure, betterRoute
    }

    static let defaultBackoffResetAfter: Duration = .seconds(30)
    static let defaultMaxRetryBackoff: TimeInterval = 20.0
    static let defaultBetterRouteInterval: Duration = .seconds(60)

    private(set) var state = State.idle
    private(set) var isProbingLiveSession = false
    private(set) var diagnosis: ConnectionDiagnosis?
    private(set) var lastHostStall: HostEventLoopStall?
    private(set) var lastRuntimeEpoch: String?
    var activeRouteKind: ConnectionRouteKind = .tailnet
    var permitsForegroundTransfers: Bool { active && state == .ready }
    var permitsBackgroundDelivery: Bool { state != .authenticationRequired }
    var permitsTransfers: Bool { permitsForegroundTransfers }
    var isOffline: Bool { pathSatisfied == false || state == .waitingForNetwork }
    private(set) var lastConfirmedAt: Date?
    private(set) var restorationCount: UInt64 = 0
    private(set) var retryAttempts = 0
    private(set) var lastAttemptWasManual = false
    private(set) var lastTrigger: Trigger?
    var isSilentRecovering: Bool {
        guard !lastAttemptWasManual else { return false }
        return (state == .retrying && retryAttempts <= 1)
            || (state == .checking && lastTrigger == .retry && retryAttempts <= 1)
    }
    var traceIDs: [String: String] { ["attempt": attemptID.uuidString, "generation": generation.uuidString] }

    @ObservationIgnored var backoffResetAfter: Duration = defaultBackoffResetAfter
    @ObservationIgnored var maxRetryBackoff: TimeInterval = defaultMaxRetryBackoff
    @ObservationIgnored var betterRouteInterval: Duration = defaultBetterRouteInterval

    @ObservationIgnored private var attemptID = UUID()
    @ObservationIgnored private var active = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var lastProof: ContinuousClock.Instant?
    @ObservationIgnored private(set) var confirmations: UInt64 = 0
    @ObservationIgnored private var pendingImmediateBetterRouteCheck = false
    @ObservationIgnored private var attempt: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var stabilityTimer: Task<Void, Never>?
    @ObservationIgnored private var betterRouteTask: Task<Void, Never>?
    @ObservationIgnored private var serverRetryAt: ContinuousClock.Instant?
    @ObservationIgnored private var pathRevision: UInt64 = 0
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var needsRestoreNotification = true
    @ObservationIgnored private var pathSignature: String?
    @ObservationIgnored private var pathSatisfied: Bool?
    @ObservationIgnored private var pathSessionID = UUID()
    @ObservationIgnored private var pathUpdateSequence: UInt64 = 0
    @ObservationIgnored private var pathUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var pendingPathProbe = false
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var lastError: Error?

    private let canProbe: (Bool) -> Bool
    private let probe: (Trigger) async throws -> Void
    private let onFailure: (Error) -> Void
    private let onRestored: () -> Void
    private let onProbeConfirmed: (() -> Void)?
    private let onPathUpdate: ((NWPath) async -> Void)?
    private let checkBetterRoute: (() async -> Bool)?
    private let diagnosticContext: (() -> (tailnetState: String?, pacError: Bool, controlPlaneWarning: String?))?

    init(
        canProbe: @escaping (Bool) -> Bool,
        probe: @escaping (Trigger) async throws -> Void,
        onFailure: @escaping (Error) -> Void,
        onRestored: @escaping () -> Void,
        onProbeConfirmed: (() -> Void)? = nil,
        onPathUpdate: ((NWPath) async -> Void)? = nil,
        checkBetterRoute: (() async -> Bool)? = nil,
        diagnosticContext: (() -> (tailnetState: String?, pacError: Bool, controlPlaneWarning: String?))? = nil
    ) {
        self.canProbe = canProbe
        self.probe = probe
        self.onFailure = onFailure
        self.onRestored = onRestored
        self.onProbeConfirmed = onProbeConfirmed
        self.onPathUpdate = onPathUpdate
        self.checkBetterRoute = checkBetterRoute
        self.diagnosticContext = diagnosticContext
    }

    func probeTimeout(for trigger: Trigger, tailnetCold: Bool = false) -> Duration {
        if activeRouteKind.isNearby { return .seconds(3) }
        switch trigger {
        case .betterRoute: return tailnetCold ? .seconds(12) : .seconds(5)
        case .manual: return .seconds(10)
        case .foreground, .networkPath, .retry, .requestFailure: return tailnetCold ? .seconds(25) : .seconds(12)
        }
    }

    func foreground(monitor: NWPathMonitor? = NWPathMonitor()) {
        guard !active else { return }
        active = true
        pathSessionID = UUID()
        request(.foreground)
        startBetterRouteLoopIfNeeded()
        guard let monitor else { return }
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let satisfied = path.status == .satisfied
            let signature = Self.primaryPathSignature(for: path)
            DispatchQueue.main.async { [weak self, weak monitor] in
                MainActor.assumeIsolated {
                    guard let self, let monitor, self.monitor === monitor else { return }
                    self.enqueuePathUpdate(signature: signature, satisfied: satisfied, monitor: monitor) { [weak self] in
                        await self?.onPathUpdate?(path)
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.momoagent.remote.path"))
    }

    @discardableResult
    func enqueuePathUpdate(
        signature: String, satisfied: Bool, monitor: NWPathMonitor? = nil,
        prePathUpdate: (() async -> Void)? = nil
    ) -> Task<Void, Never> {
        let prev = pathUpdateTask, sid = pathSessionID
        pathUpdateSequence &+= 1
        let seq = pathUpdateSequence
        let task = Task { @MainActor [weak self] in
            await prev?.value
            guard let self, !Task.isCancelled, self.active, self.pathSessionID == sid else { return }
            defer { if self.pathUpdateSequence == seq { self.pathUpdateTask = nil } }
            if let monitor, self.monitor !== monitor { return }
            await prePathUpdate?()
            guard !Task.isCancelled, self.active, self.pathSessionID == sid else { return }
            if let monitor, self.monitor !== monitor { return }
            self.pathChanged(signature: signature, satisfied: satisfied, startProbe: self.pathUpdateSequence == seq)
        }
        pathUpdateTask = task
        return task
    }

    private nonisolated static func primaryPathSignature(for path: NWPath) -> String {
        guard path.status == .satisfied else { return "false:none" }
        let ordered: [(NWInterface.InterfaceType, String)] = [(.wiredEthernet, "wired"), (.wifi, "wifi"), (.cellular, "cellular"), (.other, "other")]
        let vpns = path.availableInterfaces.filter { $0.type == .other && path.usesInterfaceType(.other) }.map(\.name).sorted()
        for (type, label) in ordered where path.usesInterfaceType(type) {
            let names = path.availableInterfaces.filter { $0.type == type }.map(\.name).sorted()
            return formatPrimaryPathSignature(satisfied: true, primaryType: label, primaryNames: names, vpnNames: type == .other ? [] : vpns)
        }
        return formatPrimaryPathSignature(satisfied: true, primaryType: nil, primaryNames: [], vpnNames: vpns)
    }

    nonisolated static func formatPrimaryPathSignature(
        satisfied: Bool, primaryType: String?, primaryNames: [String], vpnNames: [String]
    ) -> String {
        guard satisfied else { return "false:none" }
        let vpn = vpnNames.sorted()
        let vpnSuffix = vpn.isEmpty ? "" : "|vpn:\(vpn.joined(separator: ","))"
        guard let primaryType else { return "true:other\(vpnSuffix)" }
        let names = primaryNames.sorted().joined(separator: ",")
        return primaryType == "other" ? "true:other:\(names)" : "true:\(primaryType):\(names)\(vpnSuffix)"
    }

    func background() {
        active = false
        pathSessionID = UUID(); pathUpdateSequence &+= 1
        pathUpdateTask?.cancel(); pathUpdateTask = nil; pendingPathProbe = false
        monitor?.cancel(); monitor = nil
        pathSignature = nil; pathSatisfied = nil
        reset(authenticationRequired: state == .authenticationRequired, preserveServerRetry: true)
    }

    func reset(authenticationRequired: Bool = false, clearHistory: Bool = false, preserveServerRetry: Bool = false) {
        generation = UUID()
        if !preserveServerRetry { serverRetryAt = nil }
        attempt?.cancel(); attempt = nil; isProbingLiveSession = false
        timer?.cancel(); timer = nil
        stabilityTimer?.cancel(); stabilityTimer = nil
        betterRouteTask?.cancel(); betterRouteTask = nil
        failures = 0; retryAttempts = 0; lastAttemptWasManual = false; lastTrigger = nil
        pendingImmediateBetterRouteCheck = false; pendingPathProbe = false
        needsRestoreNotification = true; lastProof = nil; lastError = nil
        if clearHistory { lastConfirmedAt = nil; lastHostStall = nil; lastRuntimeEpoch = nil }
        state = authenticationRequired ? .authenticationRequired : .idle
        updateDiagnosis()
    }

    func recordHostStall(_ stall: HostEventLoopStall?) {
        guard let stall else { return }
        if lastHostStall?.recordedAt != stall.recordedAt || lastHostStall?.durationMs != stall.durationMs {
            lastHostStall = stall
        }
    }

    func dismissHostStall() { lastHostStall = nil }

    @discardableResult
    func recordRuntimeEpoch(_ epoch: String?) -> Bool {
        guard let epoch, !epoch.isEmpty else { return false }
        let changed = lastRuntimeEpoch != nil && lastRuntimeEpoch != epoch
        lastRuntimeEpoch = epoch
        if changed { needsRestoreNotification = true }
        return changed
    }

    func markRoutePromoted() { needsRestoreNotification = true }

    func pathChanged(signature: String, satisfied: Bool, startProbe: Bool = true) {
        let previous = pathSignature
        pathSignature = signature; pathSatisfied = satisfied
        if previous == signature {
            if satisfied && startProbe && pendingPathProbe { pendingPathProbe = false; request(.networkPath) }
            return
        }
        if previous != nil || !satisfied { pathRevision &+= 1; lastProof = nil }
        if !satisfied {
            pendingPathProbe = false
            timer?.cancel(); timer = nil
            stabilityTimer?.cancel(); stabilityTimer = nil
            cancelInFlightAttempt()
            if canProbe(false), state != .authenticationRequired {
                state = .waitingForNetwork; needsRestoreNotification = true
            }
            updateDiagnosis()
        } else if previous != nil {
            cancelInFlightAttempt()
            needsRestoreNotification = true
            if activeRouteKind > .lan { pendingImmediateBetterRouteCheck = true }
            if startProbe { pendingPathProbe = false; request(.networkPath) } else { pendingPathProbe = true }
        }
    }

    private func cancelInFlightAttempt() {
        attempt?.cancel(); attempt = nil; isProbingLiveSession = false; attemptID = UUID()
    }

    func requestFailed(_ error: Error) {
        guard AgentTransportFailure.isSocketOrLinkFailure(error) else { return }
        if pathSatisfied == false {
            if canProbe(false), state != .authenticationRequired { state = .waitingForNetwork; updateDiagnosis() }
            return
        }
        if state == .ready, let lastProof, lastProof.duration(to: .now) < .seconds(2) { return }
        request(.requestFailure)
    }

    @discardableResult
    func wakeIfBackedOff() -> Task<Void, Never>? {
        guard active, attempt == nil, pathSatisfied != false,
              state == .retrying || state == .unavailable,
              serverRetryAt.map({ $0 <= .now }) ?? true else { return nil }
        return request(.manual)
    }

    func retryBackoffCeiling(forFailures count: Int) -> TimeInterval {
        min(maxRetryBackoff, 1.5 * pow(2.0, Double(min(max(count, 0), 7))))
    }

    @discardableResult
    func request(_ trigger: Trigger) -> Task<Void, Never>? {
        guard active || trigger == .manual, canProbe(trigger == .manual) else { return nil }
        if let attempt { return attempt }
        guard state != .authenticationRequired || trigger == .manual else { return nil }
        if trigger == .requestFailure, state == .retrying { return nil }
        guard pathSatisfied != false || trigger == .manual else { return nil }
        if let serverRetryAt, serverRetryAt > .now, trigger != .manual {
            state = pathSatisfied == false ? .waitingForNetwork : .retrying
            updateDiagnosis()
            if pathSatisfied != false { schedule(at: serverRetryAt, generation: generation) }
            return nil
        }
        timer?.cancel(); timer = nil
        let wasAuthRequired = (state == .authenticationRequired)
        lastTrigger = trigger; lastAttemptWasManual = (trigger == .manual)
        if trigger == .manual { failures = 0; retryAttempts = 0; serverRetryAt = nil }
        let gen = generation, seen = confirmations, rev = pathRevision, thisAttemptID = UUID()
        attemptID = thisAttemptID

        if state == .ready && (trigger == .requestFailure || trigger == .betterRoute) {
            isProbingLiveSession = true
        } else {
            needsRestoreNotification = true; isProbingLiveSession = false; state = .checking
        }

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.probe(trigger)
                try Task.checkCancellation()
                guard self.generation == gen, self.attemptID == thisAttemptID, self.acceptsReply(from: rev) else { return }
                self.isProbingLiveSession = false; self.confirmed(); self.attempt = nil
            } catch {
                guard self.generation == gen, self.attemptID == thisAttemptID, !Task.isCancelled, self.acceptsReply(from: rev) else { return }
                self.attempt = nil; self.isProbingLiveSession = false
                if AgentTransportFailure.isTransient(error), self.confirmations != seen { return }
                let effectiveError: Error = AgentTransportFailure.isCancelled(error)
                    ? { if self.confirmations != seen { return error }; return URLError(.networkConnectionLost) }()
                    : error
                if AgentTransportFailure.isCancelled(effectiveError) { return }
                if case AgentClientError.http(401, _, _, _) = effectiveError {
                    self.lastError = effectiveError; self.reset(authenticationRequired: true); self.onFailure(effectiveError); return
                }
                let transient = AgentTransportFailure.isTransient(effectiveError)
                self.lastError = effectiveError; self.stabilityTimer?.cancel(); self.stabilityTimer = nil
                self.needsRestoreNotification = true
                let canAutoRetry = self.generation == gen && transient && self.active && self.canProbe(false)
                if wasAuthRequired && !canAutoRetry {
                    self.state = .authenticationRequired; self.updateDiagnosis(); self.onFailure(effectiveError); return
                }
                self.state = transient ? .retrying : .unavailable
                self.updateDiagnosis(); self.onFailure(effectiveError)
                if canAutoRetry { self.scheduleRetry(effectiveError, generation: gen) }
            }
        }
        attempt = task
        return task
    }

    private func acceptsReply(from revision: UInt64) -> Bool {
        guard pathSatisfied != false else {
            attempt = nil; isProbingLiveSession = false
            if state != .authenticationRequired { state = .waitingForNetwork; updateDiagnosis() }
            return false
        }
        guard revision == pathRevision else {
            attempt = nil; isProbingLiveSession = false
            if lastProof == nil { request(.networkPath) }
            return false
        }
        return true
    }

    func confirmed() {
        guard active || attempt != nil, pathSatisfied != false, canProbe(false), state != .authenticationRequired else { return }
        serverRetryAt = nil; confirmations &+= 1
        timer?.cancel(); timer = nil
        isProbingLiveSession = false; lastTrigger = nil; lastError = nil
        state = .ready; diagnosis = nil; lastConfirmedAt = Date(); lastProof = .now
        if failures > 0, stabilityTimer == nil {
            let gen = generation, delay = backoffResetAfter
            stabilityTimer = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.generation == gen, self.state == .ready else { return }
                self.failures = 0; self.retryAttempts = 0; self.stabilityTimer = nil
            }
        }
        startBetterRouteLoopIfNeeded()
        if pendingImmediateBetterRouteCheck {
            pendingImmediateBetterRouteCheck = false
            runBetterRouteCheck(generation: generation)
        }
        if active, needsRestoreNotification {
            needsRestoreNotification = false; restorationCount &+= 1; onRestored()
        } else if active {
            onProbeConfirmed?()
        }
    }

    private func startBetterRouteLoopIfNeeded() {
        guard active, checkBetterRoute != nil, betterRouteTask == nil else { return }
        let gen = generation, interval = betterRouteInterval
        betterRouteTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.generation == gen, self.active else { return }
                await self.evaluateBetterRoute(generation: gen)
            }
        }
    }

    private func runBetterRouteCheck(generation gen: UUID) {
        Task { [weak self] in await self?.evaluateBetterRoute(generation: gen) }
    }

    private func evaluateBetterRoute(generation gen: UUID) async {
        guard generation == gen, active, state == .ready, activeRouteKind > .lan, let checkBetterRoute else { return }
        guard await checkBetterRoute(), generation == gen, active else { return }
        if let inFlight = attempt {
            await inFlight.value
            guard !Task.isCancelled, generation == gen, active, state == .ready else { return }
        }
        request(.betterRoute)
    }

    private func scheduleRetry(_ error: Error, generation: UUID) {
        guard timer == nil, pathSatisfied != false else { return }
        let ceiling = retryBackoffCeiling(forFailures: failures)
        failures += 1; retryAttempts += 1
        var delay = Double.random(in: ceiling * 0.75...ceiling)
        if case AgentClientError.http(_, _, _, let retryAfter) = error, let retryAfter {
            serverRetryAt = .now.advanced(by: .seconds(retryAfter))
            delay = max(delay, retryAfter)
        }
        updateDiagnosis()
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

    private func updateDiagnosis() {
        let ctx = diagnosticContext?()
        diagnosis = ConnectionDiagnosisEngine.diagnose(
            isOffline: isOffline,
            isAuthRequired: state == .authenticationRequired,
            routeKind: activeRouteKind,
            error: lastError,
            attempts: retryAttempts,
            tailnetState: ctx?.tailnetState,
            pacError: ctx?.pacError ?? false,
            controlPlaneWarning: ctx?.controlPlaneWarning
        )
    }
}
