import Foundation

/// Replicated single-owner capture lease carried inside `StatusSnapshot` (State-based LWW-Lamport CRDT).
/// Strict total order: higher `lamport` > active claim (`holder != nil`) > `.watch` tie-break (`writer`, then `holder`).
public struct CaptureLease: Codable, Equatable, Sendable {
    public let holder: DeviceRole?
    public let lamport: UInt64
    public let writer: DeviceRole

    public static let initial = CaptureLease(holder: nil, lamport: 0, writer: .watch)
    /// Cosmetic recency window for offline Watch UI warnings only; never participates in lease arbitration.
    public static let recentWatchActiveMaxAge: TimeInterval = 30 * 60

    public init(holder: DeviceRole?, lamport: UInt64, writer: DeviceRole) {
        self.holder = holder
        self.lamport = lamport
        self.writer = writer
    }

    public func supersedes(_ other: CaptureLease) -> Bool {
        if lamport != other.lamport { return lamport > other.lamport }
        if (holder != nil) != (other.holder != nil) { return holder != nil }
        if writer != other.writer { return writer == .watch }
        if holder != other.holder { return holder == .watch }
        return false
    }

    public static func merge(_ lhs: CaptureLease, _ rhs: CaptureLease) -> CaptureLease {
        rhs.supersedes(lhs) ? rhs : lhs
    }

    /// Advances the lease on an explicit local user action (never called by auto-resume or remote-triggered yield).
    public func next(holder: DeviceRole?, by writer: DeviceRole) -> CaptureLease {
        CaptureLease(holder: holder, lamport: lamport == .max ? .max : lamport + 1, writer: writer)
    }
}

/// Deterministic, clock-free reconciliation outcome shared by iPhone and Apple Watch.
public struct CaptureLeaseReconciliation: Equatable, Sendable {
    public let merged: CaptureLease
    public let didChange: Bool
    /// Peer owns the merged lease (`merged.holder == peerRole`).
    public let shouldYieldToPeer: Bool
    /// Local previously claimed `localRole`, peer causally superseded and released it, and local is not capturing.
    public let shouldSuppressAutoResume: Bool
    /// Peer claimed `peerRole` while merged lease still awards `localRole`, so local should re-push its winning lease.
    public let shouldReassertLocalWin: Bool
}

extension CaptureLease {
    public static func reconcile(
        local: CaptureLease,
        remote: CaptureLease?,
        localRole: DeviceRole,
        isLocalCapturing: Bool
    ) -> CaptureLeaseReconciliation {
        guard let remote else {
            return CaptureLeaseReconciliation(
                merged: local, didChange: false, shouldYieldToPeer: false,
                shouldSuppressAutoResume: false, shouldReassertLocalWin: false
            )
        }
        let peerRole: DeviceRole = localRole == .phone ? .watch : .phone
        let merged = merge(local, remote)
        return CaptureLeaseReconciliation(
            merged: merged,
            didChange: merged != local,
            shouldYieldToPeer: merged.holder == peerRole,
            shouldSuppressAutoResume: !isLocalCapturing
                && local.holder == localRole
                && merged.holder == nil
                && merged.writer == peerRole
                && merged.lamport > local.lamport,
            shouldReassertLocalWin: merged.holder == localRole && remote.holder == peerRole
        )
    }

    /// Cosmetic recency check for offline Watch UI warnings only; never participates in lease arbitration.
    public static func isWatchRecentlyActive(
        snapshot: StatusSnapshot?,
        restored: Bool,
        observedAt: Date?,
        now: Date
    ) -> Bool {
        guard let snapshot, case .watch(let report) = snapshot.payload, report.activity.isCaptureActive else {
            return false
        }
        let age = now.timeIntervalSince(restored ? snapshot.sampledAt : (observedAt ?? snapshot.sampledAt))
        return age >= -300 && age <= recentWatchActiveMaxAge
    }
}
