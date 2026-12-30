"""Exercise the streamlined direct-FFI EmbeddedTailnet lifecycle with an offline SDK double."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SDK = r'''
import Foundation
import Network
public let kDefaultControlURL = "https://fixture.invalid"
public enum TailscaleError: Error {
    case badInterfaceHandle, listenerClosed, invalidTimeout, connectionClosed
    case readFailed, shortWrite, invalidProxyAddress, invalidControlURL
    case cannotFetchIps(String? = nil)
    case posixError(POSIXError, String? = nil)
    case unknownPosixError(Int32, String? = nil)
    case internalError(String? = nil)
}
public struct Configuration: Sendable {
    public init(hostName: String, path: String, authKey: String?, controlURL: String, ephemeral: Bool) {}
}
public enum Probe {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var wakeHistory: [Bool] = []
    nonisolated(unsafe) private static var wakeDelay: Duration?
    nonisolated(unsafe) private static var loginState = "Running"
    nonisolated(unsafe) private static var loginDelay: Duration?
    nonisolated(unsafe) private static var loginStarted: ContinuousClock.Instant?
    nonisolated(unsafe) private static var loginRequests = 0
    nonisolated(unsafe) private static var statusCallCount = 0
    nonisolated(unsafe) private static var mappedPeers: [String] = []
    nonisolated(unsafe) private static var directStreamOpens: [(peer: String, path: String, lane: String, resetLane: Bool)] = []
    nonisolated(unsafe) private static var directFailNext = 0
    nonisolated(unsafe) private static var directFailError: Error = URLError(.timedOut)
    nonisolated(unsafe) private static var directStallNext = 0
    nonisolated(unsafe) private static var directStallDuration: Duration = .seconds(5)
    nonisolated(unsafe) private static var dialAnswers: [(delay: Duration, connects: Bool)] = []
    nonisolated(unsafe) private static var dialed: [Int32] = []
    nonisolated(unsafe) private static var configuredCrashLogPaths: [String] = []
    nonisolated(unsafe) private static var healthLines: [String] = []

    public static var crashLogPaths: [String] { lock.withLock { configuredCrashLogPaths } }
    public static func resetCrashLogPaths() { lock.withLock { configuredCrashLogPaths.removeAll() } }
    static func recordCrashLogPath(_ path: String) { lock.withLock { configuredCrashLogPaths.append(path) } }
    public static func resetDirectStats(failNext: Int = 0, error: Error = URLError(.timedOut), stallNext: Int = 0, stallDuration: Duration = .seconds(5)) {
        lock.withLock { directStreamOpens.removeAll(); directFailNext = failNext; directFailError = error; directStallNext = stallNext; directStallDuration = stallDuration }
    }
    public static var directOpens: [(peer: String, path: String, lane: String, resetLane: Bool)] { lock.withLock { directStreamOpens } }
    static func consumeDirectOpen(peer: String, path: String, lane: String, resetLane: Bool) -> (stall: Duration?, error: Error?) {
        lock.withLock {
            directStreamOpens.append((peer, path, lane, resetLane))
            if directStallNext > 0 { directStallNext -= 1; return (directStallDuration, nil) }
            if directFailNext > 0 { directFailNext -= 1; return (nil, directFailError) }
            return (nil, nil)
        }
    }
    public static func answerDials(_ answers: [(delay: Duration, connects: Bool)]) { lock.withLock { dialAnswers = answers; dialed = [] } }
    /// Descriptors handed out by dials, in the order they connected.
    public static var descriptors: [Int32] { lock.withLock { dialed } }
    public static var dialsLeft: Int { lock.withLock { dialAnswers.count } }
    static func nextDial() -> (delay: Duration, connects: Bool) { lock.withLock { dialAnswers.removeFirst() } }
    static func connected() -> Int32 { lock.withLock { dialed.append(open("/dev/null", O_RDONLY)); return dialed.last! } }
    public static var wakes: [Bool] { lock.withLock { wakeHistory } }
    public static func resetWakes() { lock.withLock { wakeHistory.removeAll() } }
    public static func setWakeDelay(_ delay: Duration?) { lock.withLock { wakeDelay = delay } }
    public static var currentWakeDelay: Duration? { lock.withLock { wakeDelay } }
    static func recordWake(_ breakDERP: Bool) { lock.withLock { wakeHistory.append(breakDERP) } }
    public static func configureLogin(state: String = "NeedsLogin", delay: Duration? = nil) {
        lock.withLock { loginState = state; loginDelay = delay; loginStarted = nil; loginRequests = 0 }
    }
    public static func configureState(_ state: String, peers: [String] = [], health: [String] = []) {
        lock.withLock { loginState = state; mappedPeers = peers; healthLines = health }
    }
    public static func setMappedPeers(_ peers: [String]) { lock.withLock { mappedPeers = peers } }
    public static var statusCalls: Int { lock.withLock { statusCallCount } }
    public static func resetStatusCalls() { lock.withLock { statusCallCount = 0 } }
    static func recordStatusCall() { lock.withLock { statusCallCount += 1 } }
    public static func requestLogin() { lock.withLock { loginRequests += 1; loginStarted = .now } }
    public static var requests: Int { lock.withLock { loginRequests } }
    public static var status: Data {
        lock.withLock {
            var peerMap: [String: Any] = [:]
            for (i, ip) in mappedPeers.enumerated() {
                peerMap["peer-\(i)"] = ["InNetworkMap": true, "TailscaleIPs": [ip], "Active": true, "Online": true, "Relay": "sfo"]
            }
            var obj: [String: Any] = ["BackendState": loginState, "TailscaleIPs": ["100.64.0.1"], "Peer": peerMap]
            if !healthLines.isEmpty { obj["Health"] = healthLines }
            if let delay = loginDelay, let start = loginStarted, start.duration(to: .now) >= delay {
                obj["AuthURL"] = "https://login.tailscale.com/a/fixture"
            }
            return try! JSONSerialization.data(withJSONObject: obj)
        }
    }
}

public actor TailscaleNode {
    public nonisolated static func configureProxy(mode: String, address: String = "") throws {}
    @discardableResult
    public nonisolated static func configureCrashLog(path: String) -> Bool { Probe.recordCrashLogPath(path); return true }
    public static func create(config: Configuration, logger: String?) async throws -> TailscaleNode { try TailscaleNode(config: config, logger: logger) }
    public init(config: Configuration, logger: String?) throws {}
    public func up() async throws {}
    public func close() async throws {}
    public func logout() async throws {}
    public func statusJSON() throws -> Data { Probe.recordStatusCall(); return Probe.status }
    public func wake(breakDERP: Bool = false) async {
        if let d = Probe.currentWakeDelay { try? await Task.sleep(for: d) }
        Probe.recordWake(breakDERP)
    }
    public func dial(_ address: String) async throws -> Int32 {
        let answer = Probe.nextDial()
        try? await Task.sleep(for: answer.delay)
        guard answer.connects else { throw TailscaleError.connectionClosed }
        return Probe.connected()
    }
    public func startLoginInteractiveInMemory() async throws { Probe.requestLogin() }
    public struct DirectHTTPMetadata: Decodable, Sendable {
        public let status: Int; public let contentType: String?; public let retryAfter: String?; public let proto: String?
        public init(status: Int, contentType: String?, retryAfter: String?, proto: String? = nil) {
            self.status = status; self.contentType = contentType; self.retryAfter = retryAfter; self.proto = proto
        }
    }
    public final class DirectHTTPStream: @unchecked Sendable {
        public let metadata: DirectHTTPMetadata
        private let lock = NSLock()
        private var chunks: [Data]
        public init(metadata: DirectHTTPMetadata, chunks: [Data]) { self.metadata = metadata; self.chunks = chunks }
        public func close() { lock.withLock { chunks.removeAll() } }
        public func readChunk(maxBytes: Int = 65536) async throws -> Data? { lock.withLock { chunks.isEmpty ? nil : chunks.removeFirst() } }
    }
    public func openDirectStream(peer: String, method: String, path: String, headers: [String: String],
                                 body: Data?, lane: String, resetLane: Bool, timeoutMs: Int32, bodyIdleTimeoutMs: Int32) async throws -> DirectHTTPStream {
        let decision = Probe.consumeDirectOpen(peer: peer, path: path, lane: lane, resetLane: resetLane)
        if let stall = decision.stall { try await Task.sleep(for: stall) }
        if let error = decision.error { throw error }
        return DirectHTTPStream(metadata: DirectHTTPMetadata(status: 200, contentType: "application/json", retryAfter: nil, proto: "HTTP/2.0"),
                                chunks: [Data("{\"ok\":true}".utf8)])
    }
}
'''

HARNESS = r'''
import Foundation
import TailscaleKit
import MoMoAgentClient

@main struct RecoveryTests {
    @MainActor static func main() async throws {
        try await verifyWarmResumeZeroBreakDERP()
        try await verifyWakeAndIdleHedgeCoalescing()
        try await verifyDialHedge()
        try await verifyControlPlaneHealthRecovery()
        try await verifyTransportPriorityGateIntegration()
        try await verifyLoginProxyAndCoalescedPolling()
        try await verifyOfflineCooldownSpeculativeProbeAndEscalation()
        try await verifyLargeUploadAndDiagnosticsSummary()
        try await verifyActiveSupportModules()
        print("PASS: all streamlined direct-FFI EmbeddedTailnet, wake/idle hedge, priority gate, and diagnostics checks verified")
    }

    private static func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor private static func verifyWarmResumeZeroBreakDERP() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        Probe.configureState("Running", peers: ["100.118.16.18"])
        let net = EmbeddedTailnet(directory: dir, device: "warm-resume")
        try await net.start(); net.suspendSessions(); Probe.resetWakes(); Probe.resetDirectStats()
        var resets = 0; net.onTransportReset = { resets += 1 }
        net.resumeForForeground(peer: "100.118.16.18")
        let req = URLRequest(url: URL(string: "http://100.118.16.18:8767/momo/v1/conversation/snapshot")!)
        let stream = try await net.openDirectByteStream(req, lane: .interactive)
        stream.cancel(); try await Task.sleep(for: .milliseconds(30))
        precondition(!Probe.wakes.contains(true), "Healthy warm resume must not breakDERP; wakes=\(Probe.wakes)")
        precondition(resets == 0 && Probe.directOpens.count == 1 && Probe.directOpens[0].resetLane)
        await net.close()
        print("PASS: Warm resume delivers immediately without breakDERP")
    }

    @MainActor private static func verifyWakeAndIdleHedgeCoalescing() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        Probe.configureState("Running", peers: ["100.118.16.18"])
        let net = EmbeddedTailnet(directory: dir, device: "wake-hedge")
        net.wakeHedgeThreshold = .milliseconds(100)
        net.idleHedgeThreshold = .milliseconds(80)
        try await net.start(); net.suspendSessions(); Probe.resetWakes(); Probe.setWakeDelay(.milliseconds(50))
        Probe.resetDirectStats(stallNext: 2, stallDuration: .seconds(5))
        var resets = 0; net.onTransportReset = { resets += 1 }
        net.resumeForForeground(peer: "100.118.16.18")
        let reqSnap = URLRequest(url: URL(string: "http://100.118.16.18:8767/momo/v1/conversation/snapshot")!)
        let reqCap = URLRequest(url: URL(string: "http://100.118.16.18:8767/v1/capabilities")!)
        async let s1 = net.openDirectByteStream(reqSnap, lane: .interactive)
        async let s2 = net.openDirectByteStream(reqCap, lane: .interactive)
        let (r1, r2) = try await (s1, s2); r1.cancel(); r2.cancel()
        precondition(Probe.wakes.filter { $0 }.count == 1 && resets == 1 && Probe.directOpens.count == 4)

        // Foreground idle NAT drop (> idleHedgeThreshold, no suspendSessions) also auto-hedges in 1.5s!
        try await Task.sleep(for: .milliseconds(110))
        Probe.resetWakes(); Probe.resetDirectStats(stallNext: 1, stallDuration: .seconds(5))
        let idleStream = try await net.openDirectByteStream(reqSnap, lane: .interactive)
        idleStream.cancel()
        precondition(Probe.wakes.filter { $0 }.count == 1, "Idle NAT stall must trigger 1 coalesced breakDERP; wakes=\(Probe.wakes)")
        Probe.setWakeDelay(nil); await net.close()
        print("PASS: Unified wake + idle NAT hedge coalesces concurrent stalls cleanly")
    }

    @MainActor private static func verifyDialHedge() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let desk = "100.118.16.18"
        Probe.configureState("Running", peers: [desk])
        let net = EmbeddedTailnet(directory: dir, device: "dial-hedge")
        net.wakeHedgeThreshold = .milliseconds(100); net.idleHedgeThreshold = .zero
        try await net.start(); Probe.resetWakes()
        func isOpen(_ descriptor: Int32) -> Bool { fcntl(descriptor, F_GETFD) != -1 }

        Probe.answerDials([(.zero, true)])
        let quick = try await net.dial(host: desk, port: 1)
        precondition(isOpen(quick) && Probe.wakes.isEmpty, "A dial that connects at once must leave the links alone")
        close(quick)

        // The first dial hangs, the second wins on renewed links, and the late first connection is closed.
        Probe.answerDials([(.milliseconds(400), true), (.zero, true)])
        let hedged = try await net.dial(host: desk, port: 1)
        precondition(Probe.wakes == [true] && Probe.descriptors == [hedged] && isOpen(hedged))
        try await Task.sleep(for: .milliseconds(500))
        precondition(Probe.descriptors.count == 2 && !isOpen(Probe.descriptors[1]) && isOpen(hedged))
        close(hedged)

        // Renewing the links kills the first dial; that must not fail the call.
        Probe.setWakeDelay(.milliseconds(100)); Probe.answerDials([(.milliseconds(150), false), (.zero, true)])
        let second = try await net.dial(host: desk, port: 1)
        precondition(isOpen(second)); close(second)

        // It connects after all while the links are being renewed, so no second dial is needed.
        Probe.answerDials([(.milliseconds(150), true), (.zero, true)])
        let first = try await net.dial(host: desk, port: 1)
        precondition(isOpen(first) && Probe.dialsLeft == 1); close(first)
        Probe.setWakeDelay(nil)

        Probe.answerDials([(.zero, false)])
        do { _ = try await net.dial(host: desk, port: 1); preconditionFailure("A refused dial must fail") } catch {}

        // Nobody waits for the connection any more.
        Probe.answerDials([(.milliseconds(200), true), (.milliseconds(200), true)])
        let abandoned = Task { try await net.dial(host: desk, port: 1) }
        try await Task.sleep(for: .milliseconds(50)); abandoned.cancel()
        do { _ = try await abandoned.value; preconditionFailure("A cancelled dial must fail") } catch {}
        try await Task.sleep(for: .milliseconds(400))
        precondition(!Probe.descriptors.isEmpty && Probe.descriptors.allSatisfy { !isOpen($0) })
        await net.close()
        print("PASS: A stalled dial gets company on renewed links and leaves no connection open")
    }

    @MainActor private static func verifyControlPlaneHealthRecovery() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        Probe.configureState("Running", peers: ["100.118.16.18"], health: ["cannot connect to any DERP"])
        Probe.resetWakes()
        let net = EmbeddedTailnet(directory: dir, device: "cp-health")
        try await net.start()
        await net.refreshStatus()
        try await Task.sleep(for: .milliseconds(40))
        precondition(!net.controlPlaneHealthy && Probe.wakes.contains(true), "tsnet Status.Health DERP outage must trigger breakDERP")
        Probe.configureState("Running", peers: ["100.118.16.18"], health: [])
        await net.refreshStatus()
        precondition(net.controlPlaneHealthy && net.controlPlaneWarning == nil)
        await net.close()
        print("PASS: Real tsnet Status.Health DERP outage recovery verified")
    }

    @MainActor private static func verifyTransportPriorityGateIntegration() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        Probe.configureState("Running", peers: ["100.118.16.18"]); Probe.resetDirectStats()
        let net = EmbeddedTailnet(directory: dir, device: "priority-gate")
        let transport = EmbeddedTailnetTransport(network: net, endpoint: URL(string: "http://100.118.16.18:8767")!)
        try await net.start()
        await net.priorityGate.setForegroundChatSyncActive(true)
        let bgTask = Task { try await transport.open(URLRequest(url: URL(string: "http://100.118.16.18:8767/context/v1/memories")!)) }
        try await Task.sleep(for: .milliseconds(70))
        precondition(Probe.directOpens.isEmpty)
        let chat = try await transport.open(URLRequest(url: URL(string: "http://100.118.16.18:8767/momo/v1/conversation/snapshot")!))
        chat?.cancel()
        precondition(Probe.directOpens.count == 1)
        await net.priorityGate.setForegroundChatSyncActive(false)
        (try await bgTask.value)?.cancel()
        await net.close()
        print("PASS: TransportPriorityGate shields foreground chat from background lanes")
    }

    @MainActor private static func verifyLoginProxyAndCoalescedPolling() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        Probe.configureLogin(state: "NeedsLogin", delay: .milliseconds(80))
        let net = EmbeddedTailnet(directory: dir, device: "login-fixture")
        let url = try await net.loginURL(timeout: .seconds(5))
        precondition(url?.absoluteString == "https://login.tailscale.com/a/fixture" && Probe.requests == 1)
        try await net.updateProxy(TailnetProxySettings(mode: .direct, address: ""))
        precondition(net.proxySettings.mode == .direct)

        Probe.configureState("Running", peers: []); try await net.start()
        Probe.resetStatusCalls(); Probe.resetDirectStats()
        let req = URLRequest(url: URL(string: "http://100.118.16.18:8767/v1/capabilities")!)
        let mapTask = Task { try? await Task.sleep(for: .milliseconds(250)); Probe.setMappedPeers(["100.118.16.18"]) }
        async let a = net.openDirectByteStream(req, lane: .interactive)
        async let b = net.openDirectByteStream(req, lane: .context)
        async let c = net.openDirectByteStream(req, lane: .bulk)
        let (sa, sb, sc) = try await (a, b, c); sa.cancel(); sb.cancel(); sc.cancel(); await mapTask.value
        precondition(Probe.statusCalls <= 6, "Concurrent peerMap waiters must coalesce statusJSON(); calls=\(Probe.statusCalls)")
        await net.close()
        print("PASS: Login URL, proxy settings, and coalesced status polling verified")
    }

    @MainActor private static func verifyOfflineCooldownSpeculativeProbeAndEscalation() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        Probe.configureState("Running", peers: ["100.118.16.18"])
        let net = EmbeddedTailnet(directory: dir, device: "offline-cooldown")
        net.wakeHedgeThreshold = .milliseconds(50)
        net.idleHedgeThreshold = .seconds(10)
        try await net.start()

        // 1. Offline Mac after wake must breakDERP at most once; subsequent retries must not thrash breakDERP.
        Probe.resetWakes(); Probe.resetDirectStats(failNext: 10, error: URLError(.cannotConnectToHost))
        net.resumeForForeground(peer: "100.118.16.18")
        let req = URLRequest(url: URL(string: "http://100.118.16.18:8767/v1/capabilities")!)
        for _ in 0..<3 {
            do { _ = try await net.openDirectByteStream(req, lane: .interactive) } catch {}
        }
        precondition(Probe.wakes.filter { $0 }.count == 1, "Offline retries must not thrash breakDERP; wakes=\(Probe.wakes)")

        // 2. Speculative probe (`allowHedge: false`) must fail fast on unmapped peers and never fire breakDERP/onTransportReset.
        var resets = 0; net.onTransportReset = { resets += 1 }
        Probe.resetWakes(); Probe.resetDirectStats(failNext: 2, error: URLError(.cannotConnectToHost))
        let unmapped = URLRequest(url: URL(string: "http://100.118.99.99:8767/pair/identity")!)
        do {
            _ = try await net.openDirectByteStream(unmapped, lane: .interactive, allowHedge: false, timeoutMs: 500)
            preconditionFailure("Expected unmapped speculative probe to fail fast")
        } catch TailnetError.unavailable {}
        do {
            _ = try await net.openDirectByteStream(req, lane: .interactive, allowHedge: false, timeoutMs: 500)
            preconditionFailure("Expected failing speculative probe to throw")
        } catch {}
        precondition(resets == 0 && !Probe.wakes.contains(true), "Speculative probe must never trigger breakDERP/onTransportReset")

        // 3. 4-strike probe failure escalation: 1st = lane-reset, 2nd = breakDERP, 4th = node rebuild.
        Probe.resetWakes()
        for _ in 0..<4 { net.recordProbeFailure(URLError(.timedOut)) }
        try await Task.sleep(for: .milliseconds(40))
        precondition(Probe.wakes.filter { $0 }.count >= 1, "Probe failure streak must escalate to breakDERP")

        // 4. Concurrent close() calls coalesce safely.
        async let c1: Void = net.close()
        async let c2: Void = net.close()
        _ = await (c1, c2)
        precondition(net.state == "stopped" && net.node == nil)
        print("PASS: Offline cooldown, speculative allowHedge:false probe, probe escalation, and concurrent close() verified")
    }

    @MainActor private static func verifyLargeUploadAndDiagnosticsSummary() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let crashLog = dir.appendingPathComponent("tailscale-go-crash.log")
        try "fatal error: oom 100.64.1.99\ngoroutine 1 [running]:\nmain.foo()\n\t/Users/alice/main.go:42\n".write(to: crashLog, atomically: true, encoding: .utf8)
        Probe.resetCrashLogPaths(); Probe.configureState("Running", peers: ["100.118.16.18"])
        Probe.resetDirectStats(failNext: 5, error: URLError(.cannotConnectToHost))
        let net = EmbeddedTailnet(directory: dir, device: "diag-fixture")
        let transport = EmbeddedTailnetTransport(network: net, endpoint: URL(string: "http://100.118.16.18:8767")!)
        var largePost = URLRequest(url: URL(string: "http://100.118.16.18:8767/context/v1/audio/chunks/batch")!)
        largePost.httpMethod = "POST"; largePost.httpBody = Data(repeating: 0xAB, count: 64 * 1024)
        largePost.setValue("batch-no-blind-retry", forHTTPHeaderField: "Idempotency-Key")
        do { _ = try await transport.open(largePost); preconditionFailure() } catch let e as URLError where e.code == .cannotConnectToHost {}
        precondition(Probe.directOpens.count == 1 && Probe.crashLogPaths.contains(crashLog.path))

        Probe.resetDirectStats(); net.resumeForForeground(peer: "100.118.16.18")
        (try await net.openDirectByteStream(URLRequest(url: URL(string: "http://100.118.16.18:8767/momo/v1/conversation/snapshot")!), lane: .interactive)).cancel()
        net.diagnostics.flush()
        let summary = await net.diagnostics.compactSummary()
        precondition(summary["tailnet_last_route"]?.contains("Running") == true
                     && summary["tailnet_last_wake_ms"]?.hasPrefix("conversation-snapshot:") == true
                     && summary["tailnet_recent_links"]?.contains("goRuntime:previous-crash") == true)
        await net.close()
        print("PASS: Large upload no-blind-retry, Go crash log harvest, and compactSummary() verified")
    }

    @MainActor private static func verifyActiveSupportModules() async throws {
        // 1. EmbeddedAccessHealth lease & probe cadence
        var health = EmbeddedAccessHealth()
        let ep1 = URL(string: "http://100.64.0.10:8767")!
        let ep2 = URL(string: "http://100.64.0.11:8767")!
        let t0 = ContinuousClock.now
        precondition(health.needsProbe(ep1, now: t0) && health.needsReport(now: t0) && !health.recentlyVerified(ep1, now: t0))
        health.confirm(ep1, now: t0); health.lastReport = t0
        precondition(!health.needsProbe(ep1, now: t0.advanced(by: .seconds(15))) && health.needsProbe(ep1, now: t0.advanced(by: .seconds(31))))
        precondition(health.needsProbe(ep2, now: t0.advanced(by: .seconds(5))) && !health.recentlyVerified(ep2, now: t0.advanced(by: .seconds(5))))
        precondition(!health.needsReport(now: t0.advanced(by: .seconds(3))) && health.needsReport(now: t0.advanced(by: .seconds(7))))
        precondition(health.recentlyVerified(ep1, now: t0.advanced(by: .seconds(45))) && !health.recentlyVerified(ep1, now: t0.advanced(by: .seconds(61))))

        // 2. TailnetDiagnostics.routeSummary & Go crash log PII redaction
        let statusObj: [String: Any] = ["Peer": [
            "p1": ["TailscaleIPs": ["100.64.0.2"], "Active": true, "Online": true, "CurAddr": "1.2.3.4:41641", "InNetworkMap": true],
            "p2": ["TailscaleIPs": ["100.64.0.3"], "Active": true, "Online": true, "Relay": "sfo", "InNetworkMap": true],
            "p3": ["TailscaleIPs": ["100.64.0.4"], "Active": false, "Online": false, "Relay": "tok", "InNetworkMap": false],
        ]]
        let activeRoutes = TailnetDiagnostics.routeSummary(statusObj, target: nil)
        precondition(activeRoutes.count == 2 && activeRoutes.map { $0["route"] } == ["derp", "direct"])
        let targetedIdle = TailnetDiagnostics.routeSummary(statusObj, target: "100.64.0.4")
        precondition(targetedIdle == [["route": "idle", "online": "no", "mapped": "no"]])

        let rawCrash = """
        panic: failed https://secret.example/x Bearer my-secret-tok tskey-auth-12345 user@example.com 100.64.9.9 /Users/alice/private.go
        goroutine 7 [running]:
        tailscale.com/tsnet.(*Server).Up(0x1400010)
        \t/Users/alice/go/pkg/mod/tailscale.com/tsnet/tsnet.go:123 +0x44
        created by main.start in goroutine 1
        \t/Users/alice/src/main.go:88 +0x12
        """
        let crashSummary = TailnetDiagnostics.summarizeGoCrashLog(rawCrash)!
        let hl = crashSummary["headline"] ?? ""
        precondition(!hl.contains("secret.example") && !hl.contains("my-secret-tok") && !hl.contains("tskey-")
                     && !hl.contains("user@example.com") && !hl.contains("100.64.9.9") && !hl.contains("/Users/alice"),
                     "Crash log headline leaked PII: \(hl)")
        precondition(crashSummary["topFrames"]?.contains("tsnet.go:123") == true
                     && crashSummary["createdBy"]?.contains("main.go:88") == true)

        // 3. NetworkPathChangeEvaluator: Wi-Fi Assist churn vs primary flip vs VPN utun toggle vs unsatisfied
        let initial = NetworkPathChangeEvaluator.evaluate(previousSignature: nil, previousPrimary: nil, previousVPNInterfaces: nil,
                                                          signature: "satisfied:wifi:en0", primaryInterface: "wifi", vpnInterfaces: [], satisfied: true)
        precondition(!initial.signatureChanged && !initial.shouldBreakDERPAndReset)
        let wifiAssistChurn = NetworkPathChangeEvaluator.evaluate(previousSignature: "satisfied:wifi:en0", previousPrimary: "wifi", previousVPNInterfaces: [],
                                                                  signature: "satisfied:cellular:pdp_ip0,wifi:en0", primaryInterface: "wifi", vpnInterfaces: [], satisfied: true)
        precondition(wifiAssistChurn.signatureChanged && !wifiAssistChurn.shouldBreakDERPAndReset)
        let primaryFlip = NetworkPathChangeEvaluator.evaluate(previousSignature: "satisfied:wifi:en0", previousPrimary: "wifi", previousVPNInterfaces: [],
                                                              signature: "satisfied:cellular:pdp_ip0", primaryInterface: "cellular", vpnInterfaces: [], satisfied: true)
        precondition(primaryFlip.primaryChanged && primaryFlip.shouldBreakDERPAndReset)
        let vpnToggle = NetworkPathChangeEvaluator.evaluate(previousSignature: "satisfied:wifi:en0", previousPrimary: "wifi", previousVPNInterfaces: [],
                                                            signature: "satisfied:other:utun4,wifi:en0", primaryInterface: "wifi", vpnInterfaces: ["utun4"], satisfied: true)
        precondition(vpnToggle.vpnChanged && vpnToggle.shouldBreakDERPAndReset)
        let offline = NetworkPathChangeEvaluator.evaluate(previousSignature: "satisfied:wifi:en0", previousPrimary: "wifi", previousVPNInterfaces: [],
                                                          signature: "unsatisfied:", primaryInterface: "none", vpnInterfaces: [], satisfied: false)
        precondition(offline.shouldBreakDERPAndReset)

        // 4. TailnetProxySettings validation & corrupt-file recovery
        precondition((try? TailnetProxySettings(mode: .manual, address: "http://127.0.0.1:7890/").validated().address) == "http://127.0.0.1:7890")
        precondition((try? TailnetProxySettings(mode: .manual, address: "http://user:pass@127.0.0.1:7890").validated()) == nil)
        precondition((try? TailnetProxySettings(mode: .manual, address: "socks5://127.0.0.1:7890").validated()) == nil)
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try "{corrupt".write(to: dir.appendingPathComponent("connection-proxy.json"), atomically: true, encoding: .utf8)
        let corruptNet = EmbeddedTailnet(directory: dir, device: "corrupt-proxy")
        precondition(corruptNet.proxySettingsError != nil)
        do { try await corruptNet.start(); preconditionFailure("Expected corrupt proxy config to block start") }
        catch TailnetError.unavailable {}
        try await corruptNet.updateProxy(TailnetProxySettings(mode: .auto, address: ""))
        precondition(corruptNet.proxySettingsError == nil && corruptNet.proxySettings.mode == .auto)
        await corruptNet.close()

        // 5. TailnetError transient classification
        precondition(TailnetError.unavailable.isTransientTransportFailure && TailnetError.loginTimedOut.isTransientTransportFailure)
        precondition(!TailnetError.loginRequired.isTransientTransportFailure && !TailnetError.approvalRequired.isTransientTransportFailure && !TailnetError.invalidEndpoint.isTransientTransportFailure)
        print("PASS: EmbeddedAccessHealth, TailnetDiagnostics PII redaction, NetworkPathChangeEvaluator, TailnetProxySettings, and TailnetError verified")
    }
}
'''

def run(*args):
    subprocess.run(args, check=True, cwd=ROOT)

with tempfile.TemporaryDirectory(prefix="momo-tailnet-recovery-") as temporary:
    root = Path(temporary)
    (root / "TailscaleKit.swift").write_text(SDK)
    (root / "RecoveryTests.swift").write_text(HARNESS)
    run("xcrun", "swiftc", "-swift-version", "6", "-emit-library", "-emit-module", "-module-name", "TailscaleKit",
        str(root / "TailscaleKit.swift"), "-emit-module-path", str(root / "TailscaleKit.swiftmodule"), "-o", str(root / "libTailscaleKit.dylib"))
    run("xcrun", "swiftc", "-swift-version", "6", "-emit-library", "-emit-module", "-module-name", "MoMoAgentClient",
        *sorted((ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient").glob("*.swift")),
        "-emit-module-path", str(root / "MoMoAgentClient.swiftmodule"), "-o", str(root / "libMoMoAgentClient.dylib"))
    run("xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", "-I", str(root), "-L", str(root),
        "-lTailscaleKit", "-lMoMoAgentClient", "-Xlinker", "-rpath", "-Xlinker", str(root),
        str(ROOT / "Apps/MacApp/Desktop/EmbeddedAccessHealth.swift"),
        str(ROOT / "Apps/ClientUI/Network/TailnetDiagnostics.swift"),
        str(ROOT / "Apps/ClientUI/Network/TailnetProxySettings.swift"),
        str(ROOT / "Apps/ClientUI/Network/EmbeddedTailnet.swift"),
        str(ROOT / "Apps/ClientUI/Network/EmbeddedTailnetTransport.swift"),
        str(root / "RecoveryTests.swift"), "-o", str(root / "test"))
    subprocess.run([str(root / "test")], check=True, cwd=ROOT)
