import Foundation
import Network
import Observation
import MoMoAgentClient

/// Single transport retry owner modeled after T3 Code's `EnvironmentSupervisor` and Orca's
/// generation-fenced control continuity:
/// - Distinguishes short foreground returns from long suspensions (`1.5s` fast probe timeout).
/// - Probes live `.ready` sessions non-disruptively without cutting foreground transfers unless probe fails.
/// - Detects iOS-killed silent/half-open sockets via dual-path fresh-host comparison.
/// - Requires a 30s continuous stability window before resetting exponential backoff (prevents flapping storms).
/// - Produces structured hop-by-hop `ConnectionDiagnosis` and surfaces recent Mac host stalls.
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
        case foreground
        case longForeground
        case networkPath
        case manual
        case retry
        case requestFailure
        case silentSocket
        case betterRoute
    }

    static let defaultLongSuspensionThreshold: Duration = .seconds(45)
    static let defaultBackoffResetAfter: Duration = .seconds(30)
    static let defaultBetterRouteInterval: Duration = .seconds(60)

    private(set) var state = State.idle
    /// True while verifying an already-`.ready` session in the background without halting transfers.
    private(set) var isProbingLiveSession = false
    /// Structured hop-by-hop failure diagnosis for UI presentation & bug reports.
    private(set) var diagnosis: ConnectionDiagnosis?
    /// Recent Mac event-loop freeze reported by the server over `/v1/capabilities`.
    private(set) var lastHostStall: HostEventLoopStall?
    /// Current active route kind (updated by `PhoneRemoteAgent` as routes are selected or promoted).
    var activeRouteKind: ConnectionRouteKind = .tailnet
    /// Explicit foreground transfer gate: requires an active foreground session confirmed `.ready`.
    var permitsForegroundTransfers: Bool { active && state == .ready }
    /// Explicit background delivery gate: allowed for OS-scheduled background passes unless pairing expired.
    var permitsBackgroundDelivery: Bool { state != .authenticationRequired }
    /// Backward-compatible alias for foreground transfer checks (`permitsForegroundTransfers`).
    var permitsTransfers: Bool { permitsForegroundTransfers }
    var isOffline: Bool { pathSatisfied == false || state == .waitingForNetwork }
    private(set) var lastConfirmedAt: Date?
    private(set) var restorationCount: UInt64 = 0
    private(set) var retryAttempts = 0
    var traceIDs: [String: String] { ["attempt": attemptID.uuidString, "generation": generation.uuidString] }

    @ObservationIgnored var longSuspensionThreshold: Duration = defaultLongSuspensionThreshold
    @ObservationIgnored var backoffResetAfter: Duration = defaultBackoffResetAfter
    @ObservationIgnored var betterRouteInterval: Duration = defaultBetterRouteInterval

    @ObservationIgnored private var attemptID = UUID()
    @ObservationIgnored private var active = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var lastProof: ContinuousClock.Instant?
    @ObservationIgnored private var backgroundedAt: ContinuousClock.Instant?
    @ObservationIgnored private var confirmations: UInt64 = 0
    @ObservationIgnored private var attempt: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var stabilityTimer: Task<Void, Never>?
    @ObservationIgnored private var silentCheckTask: Task<Void, Never>?
    @ObservationIgnored private var betterRouteTask: Task<Void, Never>?
    @ObservationIgnored private var serverRetryAt: ContinuousClock.Instant?
    @ObservationIgnored private var pathRevision: UInt64 = 0
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var needsRestoreNotification = true
    @ObservationIgnored private var pathSignature: String?
    @ObservationIgnored private var pathSatisfied: Bool?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var lastError: Error?

    private let canProbe: (Bool) -> Bool
    private let probe: (Trigger) async throws -> Void
    private let onFailure: (Error) -> Void
    private let onRestored: () -> Void
    private let onPathUpdate: ((NWPath) -> Void)?
    private let checkHostFresh: (() async -> Bool)?
    private let onSilentSocketDetected: (() -> Void)?
    private let checkBetterRoute: (() async -> Bool)?
    private let diagnosticContext: (() -> (tailnetState: String?, pacError: Bool))?

    init(
        canProbe: @escaping (Bool) -> Bool,
        probe: @escaping (Trigger) async throws -> Void,
        onFailure: @escaping (Error) -> Void,
        onRestored: @escaping () -> Void,
        onPathUpdate: ((NWPath) -> Void)? = nil,
        checkHostFresh: (() async -> Bool)? = nil,
        onSilentSocketDetected: (() -> Void)? = nil,
        checkBetterRoute: (() async -> Bool)? = nil,
        diagnosticContext: (() -> (tailnetState: String?, pacError: Bool))? = nil
    ) {
        self.canProbe = canProbe
        self.probe = probe
        self.onFailure = onFailure
        self.onRestored = onRestored
        self.onPathUpdate = onPathUpdate
        self.checkHostFresh = checkHostFresh
        self.onSilentSocketDetected = onSilentSocketDetected
        self.checkBetterRoute = checkBetterRoute
        self.diagnosticContext = diagnosticContext
    }

    /// Suggested probe timeout tailored to trigger + route kind (T3 Code `probeTimeoutFor`).
    func probeTimeout(for trigger: Trigger, tailnetCold: Bool = false) -> Duration {
        switch trigger {
        case .longForeground, .silentSocket:
            return tailnetCold ? .seconds(8) : .milliseconds(1_500)
        case .manual:
            return activeRouteKind.isNearby ? .seconds(3) : .seconds(10)
        case .betterRoute:
            return .seconds(3)
        case .foreground, .networkPath, .retry, .requestFailure:
            if activeRouteKind.isNearby { return .seconds(3) }
            return tailnetCold ? .seconds(25) : .seconds(12)
        }
    }

    func foreground(monitor: NWPathMonitor? = NWPathMonitor()) {
        guard !active else { return }
        active = true
        let wasLongSuspension: Bool
        if let backgroundedAt {
            wasLongSuspension = backgroundedAt.duration(to: .now) >= longSuspensionThreshold
        } else {
            wasLongSuspension = false
        }
        backgroundedAt = nil
        request(wasLongSuspension ? .longForeground : .foreground)
        startBetterRouteLoopIfNeeded()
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
        backgroundedAt = .now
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
        isProbingLiveSession = false
        cancelTimer()
        cancelStabilityTimer()
        silentCheckTask?.cancel(); silentCheckTask = nil
        betterRouteTask?.cancel(); betterRouteTask = nil
        failures = 0
        retryAttempts = 0
        needsRestoreNotification = true
        lastProof = nil
        lastError = nil
        if clearHistory {
            lastConfirmedAt = nil
            lastHostStall = nil
        }
        state = authenticationRequired ? .authenticationRequired : .idle
        updateDiagnosis()
    }

    func recordHostStall(_ stall: HostEventLoopStall?) {
        guard let stall else { return }
        if lastHostStall?.recordedAt != stall.recordedAt || lastHostStall?.durationMs != stall.durationMs {
            lastHostStall = stall
        }
    }

    func dismissHostStall() {
        lastHostStall = nil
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
            cancelStabilityTimer()
            cancelInFlightAttempt()
            if canProbe(false), state != .authenticationRequired {
                state = .waitingForNetwork
                needsRestoreNotification = true
            }
            updateDiagnosis()
        } else if previous != nil {
            // Cancel any probe still hanging on the previous/dead interface so recovery probes
            // immediately on the new primary interface instead of waiting for a 12-25s timeout.
            cancelInFlightAttempt()
            needsRestoreNotification = true
            request(.networkPath)
            triggerBetterRouteCheckNow()
        }
    }

    private func cancelInFlightAttempt() {
        attempt?.cancel()
        attempt = nil
        isProbingLiveSession = false
        attemptID = UUID()
    }

    func requestFailed(_ error: Error) {
        guard AgentTransportFailure.isSocketOrLinkFailure(error) else { return }
        if pathSatisfied == false {
            if canProbe(false), state != .authenticationRequired {
                state = .waitingForNetwork
                updateDiagnosis()
            }
            return
        }
        if state == .ready, let lastProof, lastProof.duration(to: .now) < .seconds(2) { return }
        // If we appear `.ready` and a request hit a timeout/socket error, also run T3's dual-path
        // silent-socket check so a dead pooled socket is replaced immediately rather than waiting out retries.
        if state == .ready, (error as? URLError)?.code == .timedOut {
            scheduleSilentSocketCheck()
        }
        request(.requestFailure)
    }

    /// Call when a live request has been waiting with zero inbound frames past the silent threshold.
    /// Probes the host over a fresh connection; if the host answers while the live session is silent,
    /// rotates stale pools immediately instead of waiting for 30-45s idle/PING timeouts.
    func reportUnansweredRequest() {
        guard active, state == .ready else { return }
        scheduleSilentSocketCheck()
    }

    private func scheduleSilentSocketCheck() {
        guard silentCheckTask == nil, let checkHostFresh, active, state == .ready else { return }
        let gen = self.generation
        let seenConfirmations = self.confirmations
        silentCheckTask = Task { [weak self] in
            defer { self?.silentCheckTask = nil }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self, self.generation == gen, self.active, self.state == .ready,
                  self.confirmations == seenConfirmations else { return }
            let hostAnswered = await checkHostFresh()
            guard !Task.isCancelled, self.generation == gen, self.active,
                  self.confirmations == seenConfirmations else { return }
            if hostAnswered {
                // Fresh connection reached Mac while the pooled session stayed silent -> zombie socket!
                self.onSilentSocketDetected?()
                self.cancelInFlightAttempt()
                self.request(.silentSocket)
            }
        }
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
        cancelTimer()
        if trigger == .manual {
            failures = 0
            retryAttempts = 0
            serverRetryAt = nil
        }
        let generation = self.generation
        let seen = confirmations
        let revision = pathRevision
        let thisAttemptID = UUID()
        attemptID = thisAttemptID

        // T3 Code non-disruptive probing:
        // When the session is ALREADY `.ready` and we receive a transient `.requestFailure` or
        // `.betterRoute` signal, probe the live session WITHOUT dropping `permitsForegroundTransfers`
        // to false mid-flight; only transition to `.retrying`/`.unavailable` if the probe fails.
        let preserveLiveReady = (state == .ready) && (trigger == .requestFailure || trigger == .betterRoute)
        if preserveLiveReady {
            isProbingLiveSession = true
        } else {
            // Entering `.checking` sets `permitsTransfers = false`; ensure `confirmed()` notifies listeners
            // (e.g. `AudioUploadCoordinator`) once the probe succeeds so paused transfers always resume.
            needsRestoreNotification = true
            isProbingLiveSession = false
            state = .checking
        }

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.probe(trigger)
                try Task.checkCancellation()
                guard self.generation == generation, self.attemptID == thisAttemptID else { return }
                guard self.acceptsReply(from: revision) else { return }
                self.isProbingLiveSession = false
                self.confirmed()
                self.attempt = nil
            } catch {
                guard self.generation == generation, self.attemptID == thisAttemptID, !Task.isCancelled else { return }
                guard self.acceptsReply(from: revision) else { return }
                self.attempt = nil
                self.isProbingLiveSession = false
                if AgentTransportFailure.isTransient(error), self.confirmations != seen { return }
                if AgentTransportFailure.isCancelled(error) {
                    self.state = self.confirmations != seen || preserveLiveReady ? .ready : .idle
                    return
                }
                if case AgentClientError.http(401, _, _, _) = error {
                    self.lastError = error
                    self.reset(authenticationRequired: true)
                    self.onFailure(error)
                    return
                }
                let transient = AgentTransportFailure.isTransient(error)
                self.lastError = error
                self.cancelStabilityTimer()
                self.needsRestoreNotification = true
                self.state = transient ? .retrying : .unavailable
                self.updateDiagnosis()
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
            isProbingLiveSession = false
            if state != .authenticationRequired {
                state = .waitingForNetwork
                updateDiagnosis()
            }
            return false
        }
        guard revision == pathRevision else {
            attempt = nil
            isProbingLiveSession = false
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
        silentCheckTask?.cancel(); silentCheckTask = nil
        isProbingLiveSession = false
        lastError = nil
        state = .ready
        diagnosis = nil
        lastConfirmedAt = Date()
        lastProof = .now
        armStabilityBackoffReset()
        startBetterRouteLoopIfNeeded()
        if active, needsRestoreNotification {
            needsRestoreNotification = false
            restorationCount &+= 1
            onRestored()
        }
    }

    /// T3 Code `BACKOFF_RESET_AFTER_MS`: only clear `failures` after the connection has remained
    /// continuously `.ready` for `backoffResetAfter` (default 30s) so flapping links back off cleanly.
    private func armStabilityBackoffReset() {
        guard failures > 0, stabilityTimer == nil else { return }
        let gen = self.generation
        let delay = self.backoffResetAfter
        stabilityTimer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.generation == gen, self.state == .ready else { return }
            self.failures = 0
            self.retryAttempts = 0
            self.stabilityTimer = nil
        }
    }

    private func cancelStabilityTimer() {
        stabilityTimer?.cancel()
        stabilityTimer = nil
    }

    private func startBetterRouteLoopIfNeeded() {
        guard active, checkBetterRoute != nil, betterRouteTask == nil else { return }
        let gen = self.generation
        let interval = self.betterRouteInterval
        betterRouteTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.generation == gen, self.active else { return }
                guard self.state == .ready, self.activeRouteKind > .lan else { continue }
                if let promoted = await self.checkBetterRoute?(), promoted {
                    self.request(.betterRoute)
                }
            }
        }
    }

    private func triggerBetterRouteCheckNow() {
        guard active, state == .ready, activeRouteKind > .lan, let checkBetterRoute else { return }
        let gen = self.generation
        Task { [weak self] in
            guard let self, self.generation == gen, self.active else { return }
            if await checkBetterRoute() {
                guard self.generation == gen, self.active else { return }
                self.request(.betterRoute)
            }
        }
    }

    private func scheduleRetry(_ error: Error, generation: UUID) {
        guard timer == nil, pathSatisfied != false else { return }
        // Jittered exponential backoff capped at 120s (1.5s -> 3s -> 6s -> 12s -> 24s -> 48s -> 96s -> 120s).
        let ceiling = min(120.0, 1.5 * pow(2.0, Double(min(failures, 7))))
        failures += 1
        retryAttempts += 1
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

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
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
            pacError: ctx?.pacError ?? false
        )
    }
}
