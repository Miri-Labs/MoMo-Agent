import Foundation

/// Event-driven transport admission gate shielding interactive chat RPCs from deferrable background traffic.
public actor TransportPriorityGate {
    public static let defaultMaxHold: Duration = .milliseconds(2_500)

    private let maxHold: Duration
    private var foregroundActive = false, foregroundExpired = false, latestGen: UInt64 = 0
    private var activeCritical = 0, criticalExpired = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var fgTimer: (UUID, Task<Void, Never>)?, critTimer: (UUID, Task<Void, Never>)?

    public init(maxHold: Duration = defaultMaxHold) { self.maxHold = maxHold }

    private var shouldGateNow: Bool { (foregroundActive && !foregroundExpired) || (activeCritical > 0 && !criticalExpired) }

    public func setForegroundChatSyncActive(_ active: Bool, generation: UInt64? = nil) {
        if let g = generation { guard g >= latestGen else { return }; latestGen = g }
        if active {
            guard !foregroundActive || foregroundExpired else { return }
            foregroundActive = true
            foregroundExpired = false
            fgTimer?.1.cancel()
            fgTimer = armTimer { [weak self] t in await self?.expire(foreground: true, token: t) }
        } else {
            guard foregroundActive else { return }
            foregroundActive = false
            foregroundExpired = false
            fgTimer?.1.cancel()
            fgTimer = nil
            releaseIfOpen()
        }
    }

    public func beginCriticalRequest() {
        let wasIdle = activeCritical == 0; activeCritical += 1
        guard wasIdle else { return }
        if foregroundActive && foregroundExpired { criticalExpired = true; return }
        criticalExpired = false; critTimer = armTimer { [weak self] t in await self?.expire(foreground: false, token: t) }
    }

    public func endCriticalRequest() {
        activeCritical = max(0, activeCritical - 1)
        if activeCritical == 0 { critTimer?.1.cancel(); critTimer = nil; releaseIfOpen() }
    }

    public func waitForBackgroundSlot() async throws {
        try Task.checkCancellation(); guard shouldGateNow else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || !self.shouldGateNow { c.resume() } else { self.waiters[id] = c }
            }
        } onCancel: { Task { await self.cancelWaiter(id) } }
        try Task.checkCancellation()
    }

    private func armTimer(_ onExpire: @escaping @Sendable (UUID) async -> Void) -> (UUID, Task<Void, Never>) {
        let token = UUID(), budget = maxHold
        return (token, Task { if (try? await Task.sleep(for: budget)) != nil { await onExpire(token) } })
    }

    private func expire(foreground: Bool, token: UUID) {
        if foreground {
            guard fgTimer?.0 == token else { return }
            fgTimer = nil; foregroundExpired = true; criticalExpired = true
            critTimer?.1.cancel(); critTimer = nil
        } else {
            guard critTimer?.0 == token else { return }
            critTimer = nil; criticalExpired = true
        }
        releaseIfOpen()
    }

    private func cancelWaiter(_ id: UUID) { waiters.removeValue(forKey: id)?.resume() }

    private func releaseIfOpen() {
        guard !shouldGateNow, !waiters.isEmpty else { return }
        let pending = Array(waiters.values); waiters.removeAll(); pending.forEach { $0.resume() }
    }

    private static let criticalPaths: Set<String> = [
        "/momo/v1/conversation/snapshot", "/momo/v1/conversation/messages",
        "/momo/v1/conversation/subscribe", "/momo/v1/conversation/read",
        "/momo/v1/conversation/choices/respond", "/v1/capabilities",
    ]
    private static let criticalPathPrefixes = ["/momo/v1/conversation/work/"]
    private static let interactiveContextPaths: Set<String> = [
        "/context/v1/audio/clip", "/context/v1/audio/stream", "/context/v1/speech/dictate",
        "/context/v1/speech/settings", "/context/v1/transcription/status", "/context/v1/transcription/retranscribe",
    ]

    public nonisolated static func isCriticalChatRequest(_ request: URLRequest) -> Bool {
        guard let path = request.url?.path else { return false }
        if criticalPaths.contains(path) { return true }
        guard criticalPathPrefixes.contains(where: { path.hasPrefix($0) }) else { return false }
        return (request.httpMethod ?? "GET").uppercased() != "GET" || request.networkServiceType == .responsiveData
    }

    public nonisolated static func isDeferrableBackgroundRequest(_ request: URLRequest) -> Bool {
        guard let p = request.url?.path else { return false }
        if request.value(forHTTPHeaderField: "X-MoMo-Prefetch") == "1" { return true }
        if p.hasPrefix("/context/v1/life-illustrations/") || p.hasPrefix("/momo/v1/briefing/reading/image/") { return true }
        if interactiveContextPaths.contains(p) || p.hasPrefix("/context/v1/voiceprints/") { return false }
        return p.hasPrefix("/context/")
    }
}
