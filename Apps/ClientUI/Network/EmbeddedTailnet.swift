import Foundation
import Observation
import Network
import TailscaleKit
import MoMoAgentClient

/// Single embedded Tailscale node serving direct Go FFI h2c/h1 lane pools (`openDirectByteStream`)
/// with non-blocking foreground resume and unified 1.5s optimistic wake/idle hedging.
@MainActor @Observable
final class EmbeddedTailnet {
    private(set) var state = "stopped"
    private(set) var message: String?
    private(set) var authURL: URL?
    private(set) var address: String?
    private(set) var generation = UUID()
    private(set) var node: TailscaleNode?
    private(set) var proxySettings = TailnetProxySettings()
    private(set) var proxySettingsError: String?
    private(set) var controlPlaneHealthy = true
    private(set) var controlPlaneWarning: String?

    @ObservationIgnored let diagnostics: TailnetDiagnostics
    @ObservationIgnored let priorityGate = TransportPriorityGate()
    @ObservationIgnored var onTransportReset: (() -> Void)?
    @ObservationIgnored var usesExternalPathMonitor = false
    @ObservationIgnored var startupTimeout: Duration = .seconds(15)
    @ObservationIgnored var peerMapTimeout: Duration = .seconds(12)
    @ObservationIgnored var recoveryRestartInterval: Duration = .seconds(60)
    @ObservationIgnored var wakeHedgeThreshold: Duration = .milliseconds(1_500)
    @ObservationIgnored var idleHedgeThreshold: Duration = .seconds(20)

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let hostname: String
    @ObservationIgnored private let controlURL: String
    @ObservationIgnored private let inboundClock = InboundActivityClock()
    @ObservationIgnored private var startup: Task<TailscaleNode, Error>?
    @ObservationIgnored private var mappedAddresses = Set<String>()
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var up: Task<Void, Never>?
    @ObservationIgnored private var closing: Task<Void, Never>?
    @ObservationIgnored private var statusRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var observedTargetPeer: String?
    @ObservationIgnored private var pendingLaneResets = Set<TailnetLane>()
    @ObservationIgnored private var consecutiveProbeTimeouts = 0
    @ObservationIgnored private var needsRestart = false
    @ObservationIgnored private var lastRecoveryRestart: ContinuousClock.Instant?
    @ObservationIgnored private var activeWake: Task<Void, Never>?
    @ObservationIgnored private var activeWakeWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var transportResetEpoch: UInt64 = 0
    @ObservationIgnored private var wakeHedgeArmed = false
    @ObservationIgnored private var lastBreakDERPAt: ContinuousClock.Instant?
    @ObservationIgnored private var pendingPathResetOnResume = false
    @ObservationIgnored private var lastResumeAt: ContinuousClock.Instant?
    @ObservationIgnored private var consecutiveControlPlaneIssues = 0
    @ObservationIgnored private var lastControlPlaneWakeAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastHealthPacError = false
    @ObservationIgnored private var signingOut = false
    @ObservationIgnored private var signedOut = false
    @ObservationIgnored private var isSuspended = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathSignature: String?
    @ObservationIgnored private var lastPrimaryInterface: String?
    @ObservationIgnored private var lastVPNInterfaces: [String]?

    var hasPacHealthError: Bool { lastHealthPacError }
    private static let startupStates: Set<String> = ["starting", "Starting", "NoState", "Stopped", "stopped"]

    private final class InboundActivityClock: @unchecked Sendable {
        private let lock = NSLock(); private var lastAt: ContinuousClock.Instant?
        func touch() { lock.withLock { lastAt = .now } }
        func clear() { lock.withLock { lastAt = nil } }
        func isStale(threshold: Duration) -> Bool { lock.withLock { lastAt.map { $0.duration(to: .now) >= threshold } ?? false } }
    }

    init(directory: URL, device: String, controlURL: String = kDefaultControlURL) {
        self.directory = directory; self.controlURL = controlURL
        do { proxySettings = try TailnetProxySettings.read(from: directory) }
        catch { proxySettingsError = String(localized: "无法读取网络代理设置，请在设置中重新保存。") }
        diagnostics = TailnetDiagnostics(directory: directory)
        hostname = "momo-" + device + "-" + String(directory.lastPathComponent.lowercased().filter { $0.isLetter || $0.isNumber }.suffix(8))
    }

    private var canRebuildNow: Bool { lastRecoveryRestart.map { $0.duration(to: .now) >= recoveryRestartInterval } ?? true }

    // MARK: - Lifecycle

    func start(allowWhileSigningOut: Bool = false) async throws {
        guard proxySettingsError == nil else { throw TailnetError.unavailable }
        isSuspended = false
        if let closing { await closing.value }
        try Task.checkCancellation()
        guard (!signingOut || allowWhileSigningOut), !signedOut else { throw TailnetError.loginRequired }
        if needsRestart, node == nil || canRebuildNow { try await rebuildForRecovery(); return try await start() }
        if let existing = node {
            let attempt = generation
            if state != "Running" || needsRestart {
                await refreshStatus(ignoreFailedRestartGate: needsRestart)
                try Task.checkCancellation(); guard attempt == generation else { throw CancellationError() }
                if state == "Running" { if consecutiveProbeTimeouts < 4 { needsRestart = false } }
                else if needsRestart {
                    if canRebuildNow { try await rebuildForRecovery(); return try await start() }
                    if state == "failed" { throw TailnetError.unavailable }
                }
            }
            if Self.startupStates.contains(state) { ensureNodeUp(existing, attempt: attempt) }
            return
        }
        let attempt = generation
        let task = startup ?? makeStartupTask()
        startup = task
        do {
            let created = try await task.value
            guard attempt == generation else { throw CancellationError() }
            if node != nil { return }
            node = created; startup = nil; diagnostics.recordLink("node", "created")
            ensureNodeUp(created, attempt: attempt); ensureWatchRunning(attempt: attempt); startPathMonitor(attempt: attempt)
            await refreshStatus()
        } catch {
            if attempt == generation {
                diagnostics.recordLink("node", "creation-failed", error: error)
                startup = nil; state = "failed"; message = String(localized: "无法启动 Tailscale，请重试。")
            }
            throw Self.mapError(error)
        }
    }

    private func makeStartupTask() -> Task<TailscaleNode, Error> {
        state = "starting"; message = nil
        diagnostics.recordLink("node", "starting", details: ["proxyMode": proxySettings.mode.rawValue])
        let dir = directory, host = hostname, ctrl = controlURL, proxy = proxySettings, diag = diagnostics
        return Task.detached {
            try TailscaleNode.configureProxy(mode: proxy.mode.rawValue, address: proxy.address)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var p = dir; var v = URLResourceValues(); v.isExcludedFromBackup = true; try p.setResourceValues(v)
            let crashURL = dir.appendingPathComponent("tailscale-go-crash.log")
            Self.harvestPreviousGoCrashLog(at: crashURL, diagnostics: diag)
            _ = TailscaleNode.configureCrashLog(path: crashURL.path)
            let nameFile = dir.appendingPathComponent("node-name")
            let name: String
            if FileManager.default.fileExists(atPath: nameFile.path) { name = try String(contentsOf: nameFile, encoding: .utf8) }
            else {
                name = host + "-" + UUID().uuidString.prefix(6).lowercased()
                try Data(name.utf8).write(to: nameFile, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: nameFile.path)
            }
            return try await TailscaleNode.create(config: Configuration(hostName: name, path: dir.path, authKey: nil, controlURL: ctrl, ephemeral: false), logger: nil)
        }
    }

    private nonisolated static func harvestPreviousGoCrashLog(at url: URL, diagnostics: TailnetDiagnostics) {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? fh.close() }
        let total = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        if let raw = try? fh.read(upToCount: 64 * 1024), !raw.isEmpty,
           let text = String(data: raw, encoding: .utf8) ?? String(data: raw, encoding: .isoLatin1),
           let summary = TailnetDiagnostics.summarizeGoCrashLog(text, byteCount: max(total, raw.count)) {
            diagnostics.recordLink("goRuntime", "previous-crash", details: summary); diagnostics.flushAsync()
        }
        try? FileManager.default.removeItem(at: url)
    }

    private nonisolated static func mapError(_ error: Error) -> Error {
        guard let e = error as? TailscaleError else { return error }
        switch e { case .invalidProxyAddress, .invalidControlURL, .invalidTimeout: return error; default: return TailnetError.unavailable }
    }

    private func ensureNodeUp(_ target: TailscaleNode, attempt: UUID) {
        guard up == nil, !signingOut, !signedOut, generation == attempt else { return }
        up = Task { [weak self] in
            defer { if let self, self.generation == attempt { self.up = nil } }
            do { try await target.up() }
            catch {
                guard !Task.isCancelled, let self, self.generation == attempt else { return }
                self.diagnostics.recordLink("node", "up-failed", error: error)
                self.needsRestart = true; self.state = "failed"; self.message = String(localized: "Tailscale 暂未连接，请重试。")
            }
        }
    }

    func updateProxy(_ settings: TailnetProxySettings) async throws {
        let validated = try settings.validated(); try validated.save(to: directory)
        proxySettings = validated; proxySettingsError = nil; await close()
    }

    func reloadAfterMigration() {
        signedOut = false
        signingOut = false
        message = nil
        proxySettingsError = nil
        do { proxySettings = try TailnetProxySettings.read(from: directory) }
        catch { proxySettingsError = String(localized: "无法读取网络代理设置，请在设置中重新保存。") }
    }

    func close() async {
        if let closing { await closing.value; return }
        diagnostics.recordLink("node", "closing")
        generation = UUID()
        watch?.cancel(); watch = nil; up?.cancel(); up = nil; statusRefreshTask?.cancel(); statusRefreshTask = nil
        activeWake?.cancel(); activeWake = nil; finishActiveWakeWaiters()
        pathMonitor?.cancel(); pathMonitor = nil; lastPathSignature = nil; lastPrimaryInterface = nil; lastVPNInterfaces = nil
        let pending = startup; startup = nil; let existing = node; node = nil
        mappedAddresses = []; state = "stopped"; address = nil; authURL = nil
        needsRestart = false; isSuspended = false; pendingLaneResets = []; consecutiveProbeTimeouts = 0
        wakeHedgeArmed = false; lastBreakDERPAt = nil; pendingPathResetOnResume = false; lastResumeAt = nil
        inboundClock.clear(); consecutiveControlPlaneIssues = 0; lastControlPlaneWakeAt = nil
        controlPlaneHealthy = true; controlPlaneWarning = nil; lastHealthPacError = false
        let task = Task {
            if let existing { try? await existing.close() }
            if let pending, let late = try? await pending.value { try? await late.close() }
        }
        closing = task; await task.value
        if closing == task { closing = nil }
        diagnostics.flushAsync()
    }

    func logout() async throws {
        guard !signingOut else { return }
        signingOut = true; defer { signingOut = false }
        if node == nil { signedOut = false; try await start(allowWhileSigningOut: true) }
        if let node { try await node.logout() }
        signedOut = true; await close(); message = nil
    }

    // MARK: - Status, Readiness & Login

    private struct ParsedStatus: Sendable {
        let backend: String, address: String?, authURL: URL?, mapped: Set<String>
        let pacError: Bool, cpIssue: Bool, reachIssue: Bool, health: [String], routes: [[String: String]], hasTarget: Bool
    }

    nonisolated private static func parseStatus(_ data: Data, target: String?) throws -> ParsedStatus {
        let s = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let peers = s["Peer"] as? [String: [String: Any]] ?? [:]
        let mapped = Set(peers.values.filter { $0["InNetworkMap"] as? Bool == true }.flatMap { $0["TailscaleIPs"] as? [String] ?? [] })
        let health = s["Health"] as? [String] ?? []
        let reach = health.contains { let l = $0.lowercased(); return l.contains("coordination server") || l.contains("cannot connect to any derp") || l.contains("no derp") }
        let cp = reach || health.contains { let l = $0.lowercased(); return l.contains("not logged in") || l.contains("logged out") }
        let auth = (s["AuthURL"] as? String).flatMap(URL.init(string:)).flatMap { ($0.scheme == "https" && $0.host == "login.tailscale.com") ? $0 : nil }
        return ParsedStatus(backend: s["BackendState"] as? String ?? "starting",
                            address: (s["TailscaleIPs"] as? [String] ?? []).first(where: TailnetEndpoint.isAddress),
                            authURL: auth, mapped: mapped, pacError: health.contains { $0.localizedCaseInsensitiveContains("PAC") },
                            cpIssue: cp, reachIssue: reach, health: health,
                            routes: TailnetDiagnostics.routeSummary(s, target: target), hasTarget: target != nil)
    }

    func refreshStatus(ignoreFailedRestartGate: Bool = false) async {
        guard let node, ignoreFailedRestartGate || !(needsRestart && state == "failed") else { return }
        if let inFlight = statusRefreshTask { await inFlight.value; return }
        let attempt = generation, target = observedTargetPeer
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let data = try await node.statusJSON()
                let p = try await Task.detached(priority: .utility) { try Self.parseStatus(data, target: target) }.value
                guard attempt == self.generation else { return }
                self.mappedAddresses = p.mapped; self.lastHealthPacError = p.pacError
                self.diagnostics.recordParsedStatus(backendState: p.backend, healthLines: p.health, summary: p.routes, hasTarget: p.hasTarget)
                if self.state != p.backend { self.state = p.backend }
                if self.address != p.address { self.address = p.address }
                if self.authURL != p.authURL { self.authURL = p.authURL }
                self.applyControlPlaneHealth(p)
                if self.state == "Running", !self.needsRestart, self.message != nil { self.message = nil }
                if self.state == "NeedsMachineAuth" { let m = String(localized: "请在 Tailscale 管理页面允许这台设备加入。"); if self.message != m { self.message = m } }
            } catch {
                guard !Task.isCancelled, attempt == self.generation else { return }
                self.diagnostics.recordLink("node", "status-failed", error: error)
                if self.state != "failed" { self.state = "failed" }
                let m = String(localized: "无法读取连接状态，请重试。"); if self.message != m { self.message = m }
                self.needsRestart = true
            }
        }
        statusRefreshTask = task; await task.value
        if statusRefreshTask == task { statusRefreshTask = nil }
    }

    private func applyControlPlaneHealth(_ p: ParsedStatus) {
        let running = p.backend == "Running" && p.cpIssue, startup = Self.startupStates.contains(p.backend) && p.reachIssue
        guard running || startup else {
            consecutiveControlPlaneIssues = 0; if !controlPlaneHealthy { controlPlaneHealthy = true }; if controlPlaneWarning != nil { controlPlaneWarning = nil }; return
        }
        consecutiveControlPlaneIssues += 1
        guard consecutiveControlPlaneIssues >= (running ? 2 : 3) else { return }
        if controlPlaneHealthy { controlPlaneHealthy = false }
        let w = String(localized: "Tailscale 控制面暂时离线，正在自动恢复（若开启了代理请检查代理状态）。")
        if controlPlaneWarning != w { controlPlaneWarning = w }
        guard lastControlPlaneWakeAt.map({ $0.duration(to: .now) >= .seconds(30) }) ?? true else { return }
        lastControlPlaneWakeAt = .now
        diagnostics.recordLink("controlPlane", startup ? "startup-auto-wake-break-derp" : "auto-wake-break-derp")
        let attempt = generation
        Task { @MainActor [weak self] in guard let self, self.generation == attempt else { return }; await self.recoverTransport() }
    }

    private func pollStatusUntil(timeout: Duration, interval: Duration = .milliseconds(300), attempt: UUID, onTick: (() -> Void)? = nil, done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !done(), ContinuousClock.now < deadline {
            try Task.checkCancellation(); guard attempt == generation else { throw CancellationError() }
            onTick?()
            let rem = ContinuousClock.now.duration(to: deadline); guard rem > .zero else { break }
            try await Task.sleep(for: min(interval, rem))
            guard attempt == generation else { throw CancellationError() }
            await refreshStatus()
        }
        guard attempt == generation else { throw CancellationError() }
    }

    func loginURL(timeout: Duration = .seconds(30)) async throws -> URL? {
        guard !signingOut else { throw TailnetError.unavailable }
        signedOut = false; try await start()
        let attempt = generation; guard let node else { throw TailnetError.unavailable }
        await refreshStatus()
        try await pollStatusUntil(timeout: .seconds(3), interval: .milliseconds(250), attempt: attempt,
                                  onTick: { self.ensureNodeUp(node, attempt: attempt) }) { !Self.startupStates.contains(self.state) || self.authURL != nil }
        if state == "Running" { return nil }; if state == "NeedsMachineAuth" { throw TailnetError.approvalRequired }; if let authURL { return authURL }
        let trigger = Task { try? await node.startLoginInteractiveInMemory() }; defer { trigger.cancel() }
        try await pollStatusUntil(timeout: timeout, attempt: attempt, onTick: {
            if self.lastHealthPacError { self.message = String(localized: "系统 PAC 代理脚本无法加载或连接失败，请检查代理配置，或点右上角 ··· 使用「加密中继」。") }
        }) { self.state == "Running" || self.state == "NeedsMachineAuth" || self.state == "failed" || self.authURL != nil }
        if state == "Running" { return nil }; if state == "NeedsMachineAuth" { throw TailnetError.approvalRequired }
        if state == "failed" { throw TailnetError.unavailable }; if let authURL { return authURL }
        throw TailnetError.loginTimedOut
    }

    private func ensureReadyNode(peer: String?) async throws -> TailscaleNode {
        let isSelf = peer != nil && peer == address
        if let peer, !isSelf { observedTargetPeer = peer; diagnostics.observePeer(peer) }
        if let existing = node, state == "Running", !needsRestart, !signingOut, !signedOut, proxySettingsError == nil {
            isSuspended = false; ensureWatchRunning(attempt: generation)
            if peer == nil || isSelf || mappedAddresses.contains(peer!) { return existing }
        }
        try await start(); ensureWatchRunning(attempt: generation)
        let attempt = generation
        if Self.startupStates.contains(state), let node {
            try await pollStatusUntil(timeout: startupTimeout, attempt: attempt, onTick: { self.ensureNodeUp(node, attempt: attempt) }) { !Self.startupStates.contains(self.state) }
        }
        guard state == "Running", let node else {
            if state == "NeedsLogin" { throw TailnetError.loginRequired }; if state == "NeedsMachineAuth" { throw TailnetError.approvalRequired }
            needsRestart = true; diagnostics.recordLink("startupWait", "node-unavailable"); throw URLError(.notConnectedToInternet)
        }
        if let peer, peer != address {
            observedTargetPeer = peer; diagnostics.observePeer(peer)
            if !mappedAddresses.contains(peer) {
                await refreshStatus(); guard attempt == generation else { throw CancellationError() }
                if !mappedAddresses.contains(peer) {
                    diagnostics.recordLink("peerMap", "waiting")
                    try await pollStatusUntil(timeout: peerMapTimeout, attempt: attempt) { self.state != "Running" || self.mappedAddresses.contains(peer) }
                    guard state == "Running", mappedAddresses.contains(peer) else {
                        diagnostics.recordLink("peerMap", state == "Running" ? "timed-out" : "node-not-running"); throw URLError(.notConnectedToInternet)
                    }
                }
            }
            diagnostics.recordLink("peerMap", "mapped")
        }
        return node
    }

    // MARK: - Direct Go FFI Streaming + Unified 1.5s Optimistic Hedge

    func openDirectByteStream(_ request: URLRequest, lane: TailnetLane, allowHedge: Bool = true, timeoutMs: Int32? = nil) async throws -> AgentByteStream {
        guard let url = request.url, TailnetEndpoint.accepts(url), let peerHost = url.host, let peerPort = url.port,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw TailnetError.invalidEndpoint }
        let resolvedTimeout = timeoutMs.map { max(500, $0) } ?? Int32(max(1_000, min(300_000, (request.timeoutInterval > 0 ? request.timeoutInterval : 95) * 1_000)))
        let node: TailscaleNode
        if allowHedge {
            if pendingPathResetOnResume { pendingPathResetOnResume = false; await recoverTransport(peer: peerHost); try Task.checkCancellation() }
            try await awaitActiveWakeIfNeeded()
            node = try await ensureReadyNode(peer: peerHost)
        } else {
            guard let existing = self.node, state == "Running", !needsRestart, !signingOut, !signedOut,
                  proxySettingsError == nil, peerHost == address || mappedAddresses.contains(peerHost) else { throw TailnetError.unavailable }
            node = existing
        }
        let rawPath = comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath
        let fullPath = comps.percentEncodedQuery.map { "\(rawPath)?\($0)" } ?? rawPath
        let peerAddr = "\(peerHost):\(peerPort)", idleMs: Int32 = lane == .events ? 0 : 95_000
        let method = (request.httpMethod ?? "GET").uppercased(), headers = request.allHTTPHeaderFields ?? [:], body = request.httpBody
        let idempotentRead = (method == "GET" || method == "HEAD") && (body?.isEmpty ?? true) && request.httpBodyStream == nil
        let idleEligible = inboundClock.isStale(threshold: idleHedgeThreshold) && (lastBreakDERPAt.map { $0.duration(to: .now) >= idleHedgeThreshold } ?? true)
        let shouldHedge = allowHedge && (lane == .interactive || lane == .events) && idempotentRead && (wakeHedgeArmed || idleEligible)

        let openOnce: (TailscaleNode) async throws -> TailscaleNode.DirectHTTPStream = { [self] n in
            let reset = allowHedge && (pendingLaneResets.remove(lane) != nil)
            do { return try await n.openDirectStream(peer: peerAddr, method: method, path: fullPath, headers: headers, body: body, lane: lane.rawValue, resetLane: reset, timeoutMs: resolvedTimeout, bodyIdleTimeoutMs: idleMs) }
            catch {
                let mapped = Self.normalizeDirectError(error)
                if allowHedge, !AgentTransportFailure.isCancelled(mapped) { diagnostics.recordFailure(mapped, request: request); pendingLaneResets.insert(lane) }
                throw mapped
            }
        }
        let stream = shouldHedge
            ? try await openWithHedge(node: node, peerHost: peerHost, peerAddr: peerAddr, method: method, fullPath: fullPath, headers: headers, lane: lane, timeoutMs: resolvedTimeout, idleMs: idleMs, request: request, retry: openOnce)
            : try await openOnce(node)
        recordDirectSuccess(lane: lane, request: request)
        diagnostics.recordAttempt(request, event: "response-headers", http: stream.metadata.status)
        let chunks = Self.makeDirectChunkStream(directStream: stream, request: request, diagnostics: diagnostics, inboundClock: inboundClock) { [weak self] err in
            if !AgentTransportFailure.isCancelled(err) { Task { @MainActor [weak self] in self?.pendingLaneResets.insert(lane) } }
        }
        return AgentByteStream(status: stream.metadata.status, contentType: stream.metadata.contentType, retryAfter: stream.metadata.retryAfter, chunks: chunks, cancel: { stream.close() })
    }

    private func openWithHedge(node: TailscaleNode, peerHost: String, peerAddr: String, method: String, fullPath: String, headers: [String: String],
                               lane: TailnetLane, timeoutMs: Int32, idleMs: Int32, request: URLRequest,
                               retry: (TailscaleNode) async throws -> TailscaleNode.DirectHTTPStream) async throws -> TailscaleNode.DirectHTTPStream {
        let reset = pendingLaneResets.remove(lane) != nil, epoch = transportResetEpoch, budget = wakeHedgeThreshold
        enum Outcome { case opened(TailscaleNode.DirectHTTPStream), failed(Error), stalled }
        let outcome: Outcome = await withTaskGroup(of: Outcome.self) { g in
            g.addTask {
                do { return .opened(try await node.openDirectStream(peer: peerAddr, method: method, path: fullPath, headers: headers, body: nil, lane: lane.rawValue, resetLane: reset, timeoutMs: timeoutMs, bodyIdleTimeoutMs: idleMs)) }
                catch { return .failed(error) }
            }
            g.addTask { do { try await Task.sleep(for: budget); return .stalled } catch { return .failed(CancellationError()) } }
            let first = await g.next() ?? .stalled; g.cancelAll()
            while let extra = await g.next() { if case .opened(let orphan) = extra { orphan.close() } }
            return first
        }
        let reason: (String, Error?)
        switch outcome {
        case .opened(let s): wakeHedgeArmed = false; return s
        case .stalled: try Task.checkCancellation(); reason = ("stalled-break-derp", nil)
        case .failed(let raw):
            let mapped = Self.normalizeDirectError(raw)
            if Task.isCancelled { throw CancellationError() }
            guard AgentTransportFailure.isSocketOrLinkFailure(mapped) else {
                diagnostics.recordFailure(mapped, request: request); pendingLaneResets.insert(lane); throw mapped
            }
            reason = ("error-break-derp", mapped)
        }
        if transportResetEpoch == epoch {
            diagnostics.recordLink("wakeHedge", reason.0, details: ["lane": lane.rawValue], error: reason.1)
            await recoverTransport(peer: peerHost); try Task.checkCancellation()
        }
        return try await retry(try await ensureReadyNode(peer: peerHost))
    }

    private nonisolated static func normalizeDirectError(_ error: Error) -> Error {
        let mapped = mapError(error)
        return (!Task.isCancelled && AgentTransportFailure.isCancelled(mapped)) ? URLError(.networkConnectionLost) : mapped
    }

    private nonisolated static func makeDirectChunkStream(directStream: TailscaleNode.DirectHTTPStream, request: URLRequest, diagnostics: TailnetDiagnostics,
                                                          inboundClock: InboundActivityClock, onFailure: @escaping @Sendable (Error) async -> Void) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream {
            do {
                let chunk = try await directStream.readChunk(maxBytes: 65_536)
                if let chunk, !chunk.isEmpty { inboundClock.touch() } else if chunk == nil { directStream.close() }
                return chunk
            } catch {
                directStream.close()
                let mapped = Self.mapError(error)
                if !AgentTransportFailure.isCancelled(mapped) { diagnostics.recordFailure(mapped, request: request, stage: "body-read"); await onFailure(mapped) }
                throw mapped
            }
        }
    }

    private func recordDirectSuccess(lane: TailnetLane, request: URLRequest) {
        consecutiveProbeTimeouts = 0; inboundClock.touch()
        guard lane == .interactive || lane == .events else { return }
        wakeHedgeArmed = false
        guard let resumed = lastResumeAt else { return }
        lastResumeAt = nil
        let d = resumed.duration(to: .now)
        let ms = max(0, Int(d.components.seconds * 1_000 + d.components.attoseconds / 1_000_000_000_000_000))
        diagnostics.recordLink("wakeToFirstHeader", "ok", details: ["category": TailnetDiagnostics.category(request.url) ?? lane.rawValue, "ms": String(ms)])
    }

    // MARK: - Wake, Single-Flight Recovery & Path Monitor

    private func awaitActiveWakeIfNeeded() async throws {
        guard activeWake != nil else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if activeWake == nil || Task.isCancelled { c.resume() } else { activeWakeWaiters[id] = c }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.activeWakeWaiters.removeValue(forKey: id)?.resume() } }
        try Task.checkCancellation()
    }

    /// A raw TCP connection to a peer. The caller owns the descriptor. A dial that stalls, usually because the
    /// app was suspended or changed networks, gets company after `wakeHedgeThreshold` on renewed links.
    func dial(host: String, port: UInt16) async throws -> Int32 {
        guard TailnetEndpoint.isAddress(host) else { throw TailnetError.invalidEndpoint }
        if pendingPathResetOnResume { pendingPathResetOnResume = false; await recoverTransport(peer: host) }
        try await awaitActiveWakeIfNeeded()
        let race = TailnetDialRace(address: "\(host):\(port)")
        defer { race.close() }
        race.enter(try await ensureReadyNode(peer: host))
        if let winner = await race.result(within: wakeHedgeThreshold) { return try winner.mapError(Self.mapError).get() }
        try Task.checkCancellation()
        diagnostics.recordLink("wakeHedge", "stalled-dial")
        if lastBreakDERPAt.map({ $0.duration(to: .now) >= idleHedgeThreshold }) ?? true { await recoverTransport(peer: host) }
        if !race.connected { race.enter(try await ensureReadyNode(peer: host)) }
        guard let winner = await race.result(within: nil) else { throw CancellationError() }
        return try winner.mapError(Self.mapError).get()
    }

    private func finishActiveWakeWaiters() { let w = activeWakeWaiters; activeWakeWaiters.removeAll(); for (_, c) in w { c.resume() } }

    func resumeForForeground(peer: String? = nil) {
        guard !signingOut, !signedOut, proxySettingsError == nil else { return }
        let wasSuspended = isSuspended
        isSuspended = false; lastResumeAt = .now; wakeHedgeArmed = true; lastBreakDERPAt = nil
        diagnostics.recordLink("activity", wasSuspended ? "resume-from-suspend" : "resume-warm")
        guard let existing = node else { Task { [weak self] in _ = try? await self?.ensureReadyNode(peer: peer) }; return }
        if Self.startupStates.contains(state) { ensureNodeUp(existing, attempt: generation) }
        ensureWatchRunning(attempt: generation)
        Task { await existing.wake(breakDERP: false) }
    }

    func recoverTransport(peer: String? = nil) async {
        guard !signingOut, !signedOut, proxySettingsError == nil else { return }
        isSuspended = false
        if activeWake != nil { try? await awaitActiveWakeIfNeeded(); return }
        guard let existing = node else { try? await start(); return }
        if Self.startupStates.contains(state) { ensureNodeUp(existing, attempt: generation) }
        ensureWatchRunning(attempt: generation)
        let attempt = generation
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await existing.wake(breakDERP: true)
            guard !Task.isCancelled, self.generation == attempt else { return }
            self.diagnostics.recordLink("nodeWake", "break-derp-rebind")
            self.lastBreakDERPAt = .now; self.transportResetEpoch &+= 1; self.pendingLaneResets.removeAll(); self.wakeHedgeArmed = false
            self.onTransportReset?(); await self.refreshStatus()
        }
        activeWake = task; await task.value
        if activeWake == task { activeWake = nil; finishActiveWakeWaiters() }
        if let peer, TailnetEndpoint.isAddress(peer) { observedTargetPeer = peer; diagnostics.observePeer(peer) }
    }

    func suspendSessions() {
        isSuspended = true; wakeHedgeArmed = true; lastResumeAt = nil
        diagnostics.recordLink("activity", "suspended")
        watch?.cancel(); watch = nil; statusRefreshTask?.cancel(); statusRefreshTask = nil
        activeWake?.cancel(); activeWake = nil; finishActiveWakeWaiters()
        pendingLaneResets = Set(TailnetLane.allCases)
    }

    func prepareForSystemWake() {
        isSuspended = false; diagnostics.recordLink("activity", "system-wake")
        guard node != nil else { return }
        let attempt = generation
        Task { @MainActor [weak self] in guard let self, self.generation == attempt else { return }; await self.recoverTransport() }
    }

    func restartForRecovery() async { guard !signingOut, !signedOut else { return }; try? await rebuildForRecovery() }
    private func rebuildForRecovery() async throws { guard canRebuildNow else { throw TailnetError.unavailable }; lastRecoveryRestart = .now; await close() }

    func recordProbeFailure(_ error: Error, lane: TailnetLane = .interactive) {
        consecutiveProbeTimeouts += 1
        let outcome: String
        if consecutiveProbeTimeouts >= 2 {
            pendingLaneResets = Set(TailnetLane.allCases)
            if consecutiveProbeTimeouts >= 4, canRebuildNow { needsRestart = true; outcome = "escalated-node-rebuild" }
            else {
                outcome = "escalated-break-derp"; let attempt = generation, target = observedTargetPeer
                Task { @MainActor [weak self] in guard let self, self.generation == attempt else { return }; await self.recoverTransport(peer: target) }
            }
        } else { pendingLaneResets.insert(lane); wakeHedgeArmed = true; outcome = "lane-reset" }
        diagnostics.recordLink("probeFailure", outcome, details: ["lane": lane.rawValue, "count": String(consecutiveProbeTimeouts)], error: error)
    }

    private func ensureWatchRunning(attempt: UUID) {
        guard watch == nil, node != nil else { return }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == attempt else { return }
                if self.activeWake == nil { await self.refreshStatus() }
                do { try await Task.sleep(for: self.state == "Running" ? .seconds(6) : .seconds(2)) } catch { return }
            }
        }
    }

    private func startPathMonitor(attempt: UUID) {
        guard !usesExternalPathMonitor, pathMonitor == nil else { return }
        let m = NWPathMonitor(); pathMonitor = m
        m.pathUpdateHandler = { [weak self] path in Task { @MainActor [weak self] in guard let self, self.generation == attempt else { return }; await self.handleNetworkPathUpdate(path) } }
        m.start(queue: DispatchQueue(label: "com.momoagent.tailnet.path"))
    }

    @discardableResult
    func handleNetworkPathUpdate(_ path: NWPath) async -> Bool {
        let ifaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
        let primary = path.status != .satisfied ? "none" : path.usesInterfaceType(.wiredEthernet) ? "wired" : path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cellular" : "other"
        let vpns = path.status == .satisfied ? path.availableInterfaces.filter { $0.type == .other && path.usesInterfaceType(.other) }.map(\.name).sorted() : []
        let d = NetworkPathChangeEvaluator.evaluate(previousSignature: lastPathSignature, previousPrimary: lastPrimaryInterface, previousVPNInterfaces: lastVPNInterfaces,
                                                    signature: "\(path.status):\(ifaces)", primaryInterface: primary, vpnInterfaces: vpns, satisfied: path.status == .satisfied)
        lastPathSignature = "\(path.status):\(ifaces)"; lastPrimaryInterface = primary; lastVPNInterfaces = vpns
        guard d.signatureChanged else { return false }
        diagnostics.recordLink("networkPath", String(describing: path.status), details: ["primary": primary, "routeChanged": d.shouldBreakDERPAndReset ? "1" : "0"])
        guard d.shouldBreakDERPAndReset else { return false }
        guard node != nil else { return true }
        if isSuspended || path.status != .satisfied {
            if isSuspended { pendingPathResetOnResume = true }
            pendingLaneResets = Set(TailnetLane.allCases); return true
        }
        await recoverTransport(peer: observedTargetPeer)
        return true
    }
}

/// The first dial to connect wins. A dial cannot be cancelled, so one that connects later is closed.
@MainActor private final class TailnetDialRace {
    private let address: String
    private var running = 0
    private var outcome: Result<Int32, any Error>?
    private var closed = false
    private var waiter: CheckedContinuation<Void, Never>?
    var connected: Bool { (try? outcome?.get()) != nil }

    init(address: String) { self.address = address }

    func enter(_ node: TailscaleNode) {
        running += 1; outcome = nil
        Task {
            let result = await Task { try await node.dial(address) }.result
            running -= 1
            if closed || connected {
                if case .success(let late) = result { Darwin.close(late) }
            } else if (try? result.get()) != nil || running == 0 {
                outcome = result; wake()
            }
        }
    }

    /// Nil when no dial has decided it within the limit or the caller was cancelled.
    func result(within limit: Duration?) async -> Result<Int32, any Error>? {
        let timer = limit.map { limit in Task { if (try? await Task.sleep(for: limit)) != nil { wake() } } }
        defer { timer?.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { if outcome != nil || Task.isCancelled { $0.resume() } else { waiter = $0 } }
        } onCancel: { Task { @MainActor in self.wake() } }
        defer { outcome = nil }
        return outcome
    }

    /// Nobody asks any more: whatever is connected or still connects is closed.
    func close() {
        if case .success(let unused) = outcome { Darwin.close(unused) }
        outcome = nil; closed = true
    }

    private func wake() { waiter?.resume(); waiter = nil }
}

struct NetworkPathChangeEvaluator: Sendable {
    struct Decision: Equatable, Sendable { let signatureChanged, primaryChanged, vpnChanged, shouldBreakDERPAndReset: Bool }
    static func evaluate(previousSignature: String?, previousPrimary: String?, previousVPNInterfaces: [String]? = nil,
                         signature: String, primaryInterface: String, vpnInterfaces: [String] = [], satisfied: Bool) -> Decision {
        guard let previousSignature, previousSignature != signature else {
            return Decision(signatureChanged: false, primaryChanged: false, vpnChanged: false, shouldBreakDERPAndReset: false)
        }
        let primary = previousPrimary != nil && previousPrimary != primaryInterface
        let vpn = previousVPNInterfaces != nil && previousVPNInterfaces != vpnInterfaces
        return Decision(signatureChanged: true, primaryChanged: primary, vpnChanged: vpn, shouldBreakDERPAndReset: primary || vpn || !satisfied)
    }
}

enum TailnetError: LocalizedError, TransientTransportError {
    case invalidEndpoint, loginRequired, approvalRequired, loginUnavailable, loginTimedOut, unavailable
    var isTransientTransportFailure: Bool { self == .unavailable || self == .loginTimedOut }
    var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "连接暂不可用，请重试。")
        case .loginRequired: String(localized: "请先在 MoMo Agent 中登录 Tailscale。")
        case .loginUnavailable: String(localized: "无法打开登录窗口，请重试。")
        case .loginTimedOut: String(localized: "连接 Tailscale 超时，请稍后重试。")
        case .approvalRequired: String(localized: "请在 Tailscale 管理页面允许这台设备加入。")
        case .invalidEndpoint: String(localized: "连接地址已失效，请在 Mac 重新扫码配对。")
        }
    }
}
