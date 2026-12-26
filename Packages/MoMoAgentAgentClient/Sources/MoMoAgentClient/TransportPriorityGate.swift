import Foundation

/// Transport-layer admission gate that shields foreground chat catch-up and interactive
/// chat RPCs from deferrable background traffic (audio uploads, context/memory/source sync,
/// life illustrations, prefetch covers) across narrow high-RTT DERP and Relay links.
///
/// Design invariants:
/// - Pure event-driven continuations (zero polling timers).
/// - Token-fenced bounded ceiling (`maxHold`) so cancelled timers never clobber new windows
///   and background lanes never starve even if foreground chat retries indefinitely offline.
/// - Generation-fenced foreground-sync updates so unordered `@MainActor` actor hops never
///   revert a newer state transition.
public actor TransportPriorityGate {
    public static let defaultMaxHold: Duration = .milliseconds(2_500)

    private let maxHold: Duration
    private var foregroundChatSyncActive = false
    private var foregroundHoldExpired = false
    private var latestForegroundGeneration: UInt64 = 0
    private var activeCriticalRequests = 0
    private var criticalHoldExpired = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var foregroundTimer: (token: UUID, task: Task<Void, Never>)?
    private var criticalTimer: (token: UUID, task: Task<Void, Never>)?

    public init(maxHold: Duration = defaultMaxHold) {
        self.maxHold = maxHold
    }

    private var shouldGateNow: Bool {
        (foregroundChatSyncActive && !foregroundHoldExpired)
            || (activeCriticalRequests > 0 && !criticalHoldExpired)
    }

    /// Mirrors foreground chat catch-up activity. Pass a monotonic `@MainActor` `generation`
    /// when called from detached `Task`s so stale out-of-order updates are dropped.
    public func setForegroundChatSyncActive(_ active: Bool, generation: UInt64? = nil) {
        if let generation {
            guard generation >= latestForegroundGeneration else { return }
            latestForegroundGeneration = generation
        }
        guard foregroundChatSyncActive != active else { return }
        foregroundChatSyncActive = active
        foregroundHoldExpired = false
        if active {
            foregroundTimer = armTimer { [weak self] token in await self?.expireForegroundHold(token: token) }
        } else {
            foregroundTimer?.task.cancel(); foregroundTimer = nil
            releaseIfOpen()
        }
    }

    public func beginCriticalRequest() {
        let wasIdle = activeCriticalRequests == 0
        activeCriticalRequests += 1
        guard wasIdle else { return }
        // Never re-arm a fresh hold when foreground chat sync already exhausted its ceiling.
        if foregroundChatSyncActive && foregroundHoldExpired {
            criticalHoldExpired = true
            return
        }
        criticalHoldExpired = false
        criticalTimer = armTimer { [weak self] token in await self?.expireCriticalHold(token: token) }
    }

    public func endCriticalRequest() {
        activeCriticalRequests = max(0, activeCriticalRequests - 1)
        if activeCriticalRequests == 0 {
            criticalTimer?.task.cancel(); criticalTimer = nil
            releaseIfOpen()
        }
    }

    /// Suspends a deferrable background request until critical chat finishes, `maxHold`
    /// expires, or the calling task is cancelled.
    public func waitForBackgroundSlot() async throws {
        try Task.checkCancellation()
        guard shouldGateNow else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || !self.shouldGateNow {
                    continuation.resume()
                } else {
                    self.waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        try Task.checkCancellation()
    }

    private func armTimer(_ onExpire: @escaping @Sendable (UUID) async -> Void) -> (token: UUID, task: Task<Void, Never>) {
        let token = UUID(), budget = maxHold
        let task = Task {
            do { try await Task.sleep(for: budget) } catch { return }
            await onExpire(token)
        }
        return (token, task)
    }

    private func expireForegroundHold(token: UUID) {
        guard foregroundTimer?.token == token else { return }
        foregroundTimer = nil
        foregroundHoldExpired = true
        criticalHoldExpired = true
        criticalTimer?.task.cancel(); criticalTimer = nil
        releaseIfOpen()
    }

    private func expireCriticalHold(token: UUID) {
        guard criticalTimer?.token == token else { return }
        criticalTimer = nil
        criticalHoldExpired = true
        releaseIfOpen()
    }

    private func releaseIfOpen() {
        guard !shouldGateNow else { return }
        resumeAllWaiters()
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    private func resumeAllWaiters() {
        guard !waiters.isEmpty else { return }
        let pending = Array(waiters.values)
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    /// Returns true for foreground chat handshake/delivery requests whose header open
    /// should preempt background transfers.
    public nonisolated static func isCriticalChatRequest(_ request: URLRequest) -> Bool {
        guard let path = request.url?.path else { return false }
        return path == "/momo/v1/conversation/snapshot"
            || path == "/momo/v1/conversation/messages"
            || path == "/momo/v1/conversation/subscribe"
            || path == "/momo/v1/conversation/read"
            || path == "/momo/v1/conversation/choices/respond"
            || path == "/v1/capabilities"
    }

    /// Single source of truth across Tailnet and Relay for deferrable background requests
    /// (audio uploads, context/memory/source sync, life illustrations, prefetch covers).
    public nonisolated static func isDeferrableBackgroundRequest(_ request: URLRequest) -> Bool {
        guard let path = request.url?.path else { return false }
        if request.value(forHTTPHeaderField: "X-MoMo-Prefetch") == "1" { return true }
        if path.hasPrefix("/context/v1/life-illustrations/")
            || path.hasPrefix("/momo/v1/briefing/reading/image/") {
            return true
        }
        // Keep user-initiated dictation, audio playback, and interactive speaker controls responsive.
        if path == "/context/v1/audio/clip" || path == "/context/v1/audio/stream"
            || path == "/context/v1/speech/dictate"
            || path == "/context/v1/speech/settings"
            || path == "/context/v1/transcription/status"
            || path == "/context/v1/transcription/retranscribe"
            || path.hasPrefix("/context/v1/voiceprints/") {
            return false
        }
        return path.hasPrefix("/context/")
    }
}
