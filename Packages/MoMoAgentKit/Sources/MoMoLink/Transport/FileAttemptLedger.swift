import Foundation
import MoMoContracts

/// Transport attempts never own the recording or authorize its deletion.
public struct FileTransferAttempt: Codable, Sendable, Equatable {
    public let chunkID: UUID
    public let manifestSHA256: String
    public let attemptID: UUID?
    public let startedAt: Date
    public var lastProgressAt: Date
    public var completedUnits: Int64
    public var outstanding: Bool
    public var cancellationRequestedAt: Date?
    public var retryNotBefore: Date?
    public var completedAt: Date? = nil
    public var receiptWaitDelay: TimeInterval? = nil
}

public struct FileTransferObservation: Sendable {
    public let envelope: ManifestEnvelope
    public let attemptID: UUID?
    public let completedUnits: Int64
    public init(envelope: ManifestEnvelope, attemptID: UUID?, completedUnits: Int64) {
        self.envelope = envelope; self.attemptID = attemptID; self.completedUnits = completedUnits
    }
}

/// A small restart-safe journal. Only actual SDK byte progress renews the stall clock.
public struct FileAttemptLedger: Codable, Sendable, Equatable {
    public static let lease: TimeInterval = 15 * 60
    public static let stallThreshold: TimeInterval = 5 * 60
    public static let stallRotationIntervals: [TimeInterval] = [5 * 60, 10 * 60, 20 * 60]
    public static let cancelledRetryCooldown: TimeInterval = 5 * 60
    public static let cancellingGraceTimeout: TimeInterval = 3 * 60
    public private(set) var controlGeneration = UUID()
    public private(set) var acceptsLegacyControlCallbacks = true
    public private(set) var controlScopeID: UUID?
    public private(set) var attempts: [UUID: FileTransferAttempt] = [:]
    public private(set) var stallRotationCount: Int = 0
    public private(set) var lastStallRotationAt: Date?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case controlGeneration, acceptsLegacyControlCallbacks, controlScopeID, attempts
        case stallRotationCount, lastStallRotationAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        controlGeneration = try c.decode(UUID.self, forKey: .controlGeneration)
        acceptsLegacyControlCallbacks = try c.decode(Bool.self, forKey: .acceptsLegacyControlCallbacks)
        controlScopeID = try c.decodeIfPresent(UUID.self, forKey: .controlScopeID)
        attempts = try c.decode([UUID: FileTransferAttempt].self, forKey: .attempts)
        stallRotationCount = max(0, try c.decodeIfPresent(Int.self, forKey: .stallRotationCount) ?? 0)
        lastStallRotationAt = try c.decodeIfPresent(Date.self, forKey: .lastStallRotationAt)
    }

    public var nextStallRotationInterval: TimeInterval {
        Self.stallRotationIntervals[min(stallRotationCount, Self.stallRotationIntervals.count - 1)]
    }

    public var hasCancellingOutstanding: Bool {
        attempts.values.contains { $0.outstanding && $0.cancellationRequestedAt != nil }
    }

    private func activeCancellingGraceDeadline(now: Date) -> Date? {
        attempts.values.compactMap { attempt -> Date? in
            guard attempt.outstanding, let cancelledAt = attempt.cancellationRequestedAt else { return nil }
            let deadline = cancelledAt.addingTimeInterval(Self.cancellingGraceTimeout)
            return deadline > now ? deadline : nil
        }.max()
    }

    private mutating func resetStallRotationBackoff() {
        stallRotationCount = 0
        lastStallRotationAt = nil
    }

    public func acceptsControlCallback(generation: UUID?) -> Bool {
        generation.map { $0 == controlGeneration } ?? acceptsLegacyControlCallbacks
    }

    public mutating func resetPeer() {
        controlGeneration = UUID()
        acceptsLegacyControlCallbacks = false
        clearCompletedSubmissions()
        resetStallRotationBackoff()
    }

    public mutating func clearCompletedSubmissions(chunkIDs: [UUID]? = nil) {
        let targets = chunkIDs ?? Array(attempts.keys)
        for id in targets {
            guard var entry = attempts[id] else { continue }
            entry.completedAt = nil
            entry.receiptWaitDelay = nil
            if !entry.outstanding && entry.cancellationRequestedAt == nil && entry.retryNotBefore == nil {
                attempts.removeValue(forKey: id)
            } else {
                attempts[id] = entry
            }
        }
    }

    public mutating func bindControlScope(_ scopeID: UUID) {
        if let previous = controlScopeID, previous != scopeID { resetPeer() }
        controlScopeID = scopeID
    }

    public mutating func observe(envelope: ManifestEnvelope, attemptID: UUID?, completedUnits: Int64,
                                 now: Date) throws {
        let id = envelope.manifest.chunkID
        if let old = attempts[id] {
            guard old.manifestSHA256 == envelope.manifestSHA256 else { throw LinkError.conflictingTransfer(id) }
            // An old callback/snapshot cannot replace a newly admitted attempt.
            guard old.attemptID == attemptID else { return }
            var next = old
            if completedUnits > next.completedUnits {
                next.lastProgressAt = now
                next.completedUnits = completedUnits
                if next.cancellationRequestedAt == nil {
                    resetStallRotationBackoff()
                }
            }
            next.outstanding = true
            attempts[id] = next
        } else {
            attempts[id] = FileTransferAttempt(chunkID: id, manifestSHA256: envelope.manifestSHA256,
                attemptID: attemptID, startedAt: now, lastProgressAt: now,
                completedUnits: max(0, completedUnits), outstanding: true)
        }
    }

    /// Resolve one complete SDK snapshot before changing the selected attempt. Duplicate copies cannot flip it.
    public mutating func reconcileSnapshot(_ observations: [FileTransferObservation], now: Date,
                                           preservingAudioBlockChunkID: UUID? = nil) throws {
        let grouped = Dictionary(grouping: observations, by: { $0.envelope.manifest.chunkID })
        for (id, copies) in grouped {
            guard let first = copies.first,
                  copies.allSatisfy({ $0.envelope.manifestSHA256 == first.envelope.manifestSHA256 }) else {
                throw LinkError.conflictingTransfer(id)
            }
            if let old = attempts[id], old.manifestSHA256 != first.envelope.manifestSHA256 {
                throw LinkError.conflictingTransfer(id)
            }
            let retained = attempts[id].flatMap { current in
                copies.filter { $0.attemptID == current.attemptID }.max { $0.completedUnits < $1.completedUnits }
            }
            let selected = retained ?? copies.sorted {
                ($0.attemptID?.uuidString ?? "") < ($1.attemptID?.uuidString ?? "")
            }[0]
            if retained == nil { attempts.removeValue(forKey: id) }
            try observe(envelope: selected.envelope, attemptID: selected.attemptID,
                completedUnits: selected.completedUnits, now: now)
        }
        reconcileOutstanding(Set(grouped.keys), now: now, preservingAudioBlockChunkID: preservingAudioBlockChunkID)
    }

    public mutating func reconcileOutstanding(_ chunkIDs: Set<UUID>, now: Date,
                                              preservingAudioBlockChunkID: UUID? = nil) {
        for id in attempts.keys where !chunkIDs.contains(id) {
            attempts[id]?.outstanding = false
            let old = attempts[id]
            if old?.cancellationRequestedAt != nil, old?.retryNotBefore.map({ now >= $0 }) == true {
                if id != preservingAudioBlockChunkID {
                    attempts.removeValue(forKey: id)
                }
            } else if old?.cancellationRequestedAt == nil, let completedAt = old?.completedAt {
                let retentionBudget = max(Self.lease, old?.receiptWaitDelay ?? Self.lease)
                if now.timeIntervalSince(completedAt) >= retentionBudget {
                    attempts.removeValue(forKey: id)
                }
            } else if old?.cancellationRequestedAt == nil, let progressAt = old?.lastProgressAt,
                      now.timeIntervalSince(progressAt) >= Self.lease {
                attempts.removeValue(forKey: id)
            }
        }
    }

    public func allowsInteractiveAudioBlock(for envelope: ManifestEnvelope) throws -> Bool {
        if let attempt = attempts[envelope.manifest.chunkID] {
            guard attempt.manifestSHA256 == envelope.manifestSHA256 else {
                throw LinkError.conflictingTransfer(envelope.manifest.chunkID)
            }
        }
        return true
    }

    public func canAdmit(_ envelope: ManifestEnvelope, now: Date) throws -> Bool {
        guard let prior = attempts[envelope.manifest.chunkID] else { return true }
        guard prior.manifestSHA256 == envelope.manifestSHA256 else { throw LinkError.conflictingTransfer(prior.chunkID) }
        guard !prior.outstanding else { return false }
        return prior.retryNotBefore.map { now >= $0 } ?? true
    }

    public mutating func begin(_ envelope: ManifestEnvelope, now: Date) throws -> UUID {
        guard try canAdmit(envelope, now: now) else { throw LinkError.fileAttemptNotReady }
        let priorWaitDelay = attempts[envelope.manifest.chunkID]?.receiptWaitDelay
        let attemptID = UUID()
        attempts[envelope.manifest.chunkID] = FileTransferAttempt(chunkID: envelope.manifest.chunkID,
            manifestSHA256: envelope.manifestSHA256, attemptID: attemptID, startedAt: now,
            lastProgressAt: now, completedUnits: 0, outstanding: true,
            completedAt: nil, receiptWaitDelay: priorWaitDelay)
        return attemptID
    }

    public func hasRecentProgress(within window: TimeInterval, now: Date) -> Bool {
        guard window > 0 else { return false }
        return attempts.values.contains {
            $0.outstanding && $0.cancellationRequestedAt == nil
                && $0.completedUnits > 0 && now.timeIntervalSince($0.lastProgressAt) < window
        }
    }

    /// Read-only check: reports when outstanding non-cancelling background file attempts
    /// have had no byte progress across the entire queue for at least `threshold`.
    public func hasStalledOutstanding(olderThan threshold: TimeInterval, now: Date = Date()) -> Bool {
        guard threshold > 0 else { return false }
        let active = attempts.values.filter { $0.outstanding && $0.cancellationRequestedAt == nil }
        guard !active.isEmpty else { return false }
        if hasRecentProgress(within: threshold, now: now) {
            return false
        }
        return active.contains { now.timeIntervalSince($0.lastProgressAt) >= threshold }
    }

    /// Remaining seconds until the next bounded single-slot stall rotation (5m -> 10m -> 20m).
    /// Returns `0` when rotation is due now, or `nil` if the queue is empty or making real byte progress.
    /// A cancelled transfer still lingering in `wcd` only holds off the next rotation for `cancellingGraceTimeout` (3m).
    public func nextStallRotationDelay(now: Date = Date()) -> TimeInterval? {
        let active = attempts.values.filter { $0.outstanding && $0.cancellationRequestedAt == nil }
        guard !active.isEmpty else { return nil }
        if hasRecentProgress(within: Self.stallThreshold, now: now) {
            return nil
        }
        guard let oldestProgressAt = active.map(\.lastProgressAt).min() else { return nil }
        let oldestDueAt = oldestProgressAt.addingTimeInterval(Self.stallThreshold)
        let backoffDueAt = lastStallRotationAt?.addingTimeInterval(nextStallRotationInterval) ?? oldestDueAt
        let cancelGraceDueAt = activeCancellingGraceDeadline(now: now) ?? oldestDueAt
        let dueAt = max(oldestDueAt, max(backoffDueAt, cancelGraceDueAt))
        return max(0, dueAt.timeIntervalSince(now))
    }

    /// Retires at most 1 oldest stalled background transfer so `wcd` can accept a fresh high-priority chunk,
    /// advancing the exponential backoff window (5m -> 10m -> 20m) to prevent cancel-retry storms.
    @discardableResult
    public mutating func rotateStalledAttempt(now: Date = Date()) -> UUID? {
        guard nextStallRotationDelay(now: now) == 0 else { return nil }
        let stalled = attempts.values.filter {
            $0.outstanding && $0.cancellationRequestedAt == nil
                && now.timeIntervalSince($0.lastProgressAt) >= Self.stallThreshold
        }
        guard let victim = stalled.min(by: { lhs, rhs in
            if lhs.completedUnits != rhs.completedUnits { return lhs.completedUnits < rhs.completedUnits }
            if lhs.lastProgressAt != rhs.lastProgressAt { return lhs.lastProgressAt < rhs.lastProgressAt }
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.chunkID.uuidString < rhs.chunkID.uuidString
        }) else {
            return nil
        }
        var updated = victim
        updated.cancellationRequestedAt = now
        updated.retryNotBefore = now.addingTimeInterval(Self.cancelledRetryCooldown)
        attempts[victim.chunkID] = updated
        stallRotationCount += 1
        lastStallRotationAt = now
        return victim.chunkID
    }

    public func nextCancelledRetryDelay(now: Date = Date()) -> TimeInterval? {
        attempts.values.compactMap { attempt -> TimeInterval? in
            guard !attempt.outstanding,
                  attempt.cancellationRequestedAt != nil,
                  let retryAt = attempt.retryNotBefore else { return nil }
            let remaining = retryAt.timeIntervalSince(now)
            return remaining > 0 ? remaining : nil
        }.min()
    }

    public func acceptsFileCallback(chunkID: UUID, attemptID: UUID?) -> Bool {
        guard let current = attempts[chunkID] else { return false }
        return current.attemptID == attemptID && current.cancellationRequestedAt == nil
    }

    public mutating func finish(chunkID: UUID, attemptID: UUID?, succeededAt: Date? = nil) {
        guard attempts[chunkID]?.attemptID == attemptID else { return }
        attempts[chunkID]?.outstanding = false
        if let succeededAt {
            let waitDuration = attempts[chunkID]?.receiptWaitDelay.map {
                min(LinkSubmissionState.maximumReceiptWaitDelay, $0 * 2)
            } ?? LinkSubmissionState.initialReceiptWaitDelay
            attempts[chunkID]?.completedAt = succeededAt
            attempts[chunkID]?.receiptWaitDelay = waitDuration
            resetStallRotationBackoff()
        } else {
            attempts[chunkID]?.completedAt = nil
        }
    }

    public mutating func confirm(chunkID: UUID) {
        attempts.removeValue(forKey: chunkID)
        resetStallRotationBackoff()
    }
}
