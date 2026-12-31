import Foundation
import MoMoContracts

public enum WatchStopOutcome: Equatable, Sendable {
    case notNeeded
    case stoppedWatch
    case queuedForOfflineWatch
    case watchUnsupportedOrUnconfirmed
}

public struct WatchStopRequestResult: Equatable, Sendable {
    public let outcome: WatchStopOutcome
    public let targetSessionID: UUID?

    public init(outcome: WatchStopOutcome, targetSessionID: UUID?) {
        self.outcome = outcome
        self.targetSessionID = targetSessionID
    }
}

public enum WatchStopControlDelivery: Equatable, Sendable {
    case delivered(stopAcknowledgement: StopCaptureAcknowledgement?, stoppedSessionID: UUID?)
    case queuedForBackground
    case rejected
    case peerUnavailable
}

public enum WatchStopRequestPlan: Equatable, Sendable {
    case skip(WatchStopRequestResult)
    case send(targetSessionID: UUID?, fallbackToBackground: Bool, watchKnownActive: Bool)
}

/// Pure, cross-platform decision logic for Phone -> Watch remote capture stop requests.
public enum WatchStopRequestPolicy {
    public static let knownActiveMaxAge: TimeInterval = 12 * 3_600
    public static let confirmedIdleMinAge: TimeInterval = -5
    public static let confirmedIdleMaxAge: TimeInterval = 30

    public static func plan(
        snapshot: StatusSnapshot?,
        restored: Bool,
        observedAt: Date?,
        canSendToPeer: Bool,
        isReachable: Bool,
        now: Date
    ) -> WatchStopRequestPlan {
        let report: WatchCaptureStatus? = {
            guard let snapshot, case .watch(let value) = snapshot.payload else { return nil }
            return value
        }()
        let watchKnownActive: Bool = {
            guard let snapshot, let report else { return false }
            let active = report.activity == .recording
                || report.activity == .preparing
                || report.activity == .interrupted
                || report.activity == .paused
            guard active else { return false }
            let referenceDate = restored ? snapshot.sampledAt : (observedAt ?? snapshot.sampledAt)
            let age = now.timeIntervalSince(referenceDate)
            return age >= -300 && age <= knownActiveMaxAge
        }()
        let watchConfirmedIdle: Bool = {
            guard let report, !restored, let observedAt else { return false }
            let age = now.timeIntervalSince(observedAt)
            return (confirmedIdleMinAge...confirmedIdleMaxAge).contains(age)
                && (report.activity == .idle || report.activity == .stopped)
        }()
        let targetSessionID = watchKnownActive ? report?.sessionID : nil
        if watchConfirmedIdle {
            return .skip(WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil))
        }
        // Capability gate: older Watch builds without `supportsRemoteStop == true` do not decode
        // `.stopCapture` and would surface a persistent transport failure on Watch if sent one.
        guard report?.supportsRemoteStop == true else {
            return .skip(WatchStopRequestResult(
                outcome: watchKnownActive ? .watchUnsupportedOrUnconfirmed : .notNeeded,
                targetSessionID: targetSessionID
            ))
        }
        guard canSendToPeer else {
            return .skip(WatchStopRequestResult(
                outcome: watchKnownActive ? .watchUnsupportedOrUnconfirmed : .notNeeded,
                targetSessionID: targetSessionID
            ))
        }
        if !watchKnownActive && !isReachable {
            return .skip(WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil))
        }
        return .send(
            targetSessionID: targetSessionID,
            fallbackToBackground: watchKnownActive,
            watchKnownActive: watchKnownActive
        )
    }

    public static func resolve(
        watchKnownActive: Bool,
        targetSessionID: UUID?,
        delivery: WatchStopControlDelivery
    ) -> WatchStopRequestResult {
        switch delivery {
        case .delivered(let acknowledgement, let stoppedSessionID):
            switch acknowledgement {
            case .stopped:
                return WatchStopRequestResult(
                    outcome: .stoppedWatch,
                    targetSessionID: stoppedSessionID ?? targetSessionID
                )
            case .alreadyIdle:
                return WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil)
            case .rejected, nil:
                // Transport-level `control_preserved: true` without explicit execution confirmation
                // cannot claim Watch actually stopped.
                return WatchStopRequestResult(
                    outcome: watchKnownActive ? .watchUnsupportedOrUnconfirmed : .notNeeded,
                    targetSessionID: targetSessionID
                )
            }
        case .queuedForBackground:
            return WatchStopRequestResult(
                outcome: .queuedForOfflineWatch,
                targetSessionID: targetSessionID
            )
        case .rejected, .peerUnavailable:
            return WatchStopRequestResult(
                outcome: watchKnownActive ? .watchUnsupportedOrUnconfirmed : .notNeeded,
                targetSessionID: targetSessionID
            )
        }
    }
}

public enum WatchTakeoverDecision: Equatable, Sendable {
    case ignore
    case watchStopped
    case takeoverToWatch
    case warnConcurrent
}

/// Pure, cross-platform decision logic for Watch -> Phone automatic takeover vs concurrent warning.
/// Prevents stale pre-existing Watch snapshots and in-flight snapshots from a just-stopped Watch
/// session from causing mutual annihilation.
public enum WatchTakeoverPolicy {
    public static func evaluate(
        snapshot: StatusSnapshot?,
        restored: Bool,
        observedAt: Date?,
        localCapturesOnPhone: Bool,
        isLocalActive: Bool,
        inTransition: Bool,
        localSessionStartedAt: Date?,
        preexistingWatchSessionID: UUID?,
        stoppingWatchSessionID: UUID?,
        lastStopRequestedAt: Date?
    ) -> WatchTakeoverDecision {
        guard let snapshot, case .watch(let report) = snapshot.payload else {
            return .ignore
        }
        let isFresh = !restored && observedAt != nil
        let watchIsStopped = report.activity == .idle || report.activity == .stopped
        if watchIsStopped {
            return isFresh ? .watchStopped : .ignore
        }
        let watchIsRecording = report.activity == .recording || report.activity == .preparing
        guard watchIsRecording else { return .ignore }

        let isStoppingSession = stoppingWatchSessionID != nil && report.sessionID == stoppingWatchSessionID
        if isStoppingSession {
            return .ignore
        }

        let isPreexistingSession = preexistingWatchSessionID != nil && report.sessionID == preexistingWatchSessionID
        let startedAfterLocalSession: Bool = {
            guard isFresh,
                  !isPreexistingSession,
                  let observedAt,
                  let startedAt = localSessionStartedAt else {
                return false
            }
            let elapsedSinceLocalStart = observedAt.timeIntervalSince(startedAt)
            let snapshotLag = observedAt.timeIntervalSince(snapshot.sampledAt)
            let sampledAfterLocalStart = snapshot.sampledAt.timeIntervalSince(startedAt) > 1.0
            let sampledAfterStopFence = lastStopRequestedAt.map {
                snapshot.sampledAt.timeIntervalSince($0) > 1.0
            } ?? true
            let estimatedWatchStart = snapshot.sampledAt.addingTimeInterval(-report.capturedDuration)
            let watchStartedAfterLocal = estimatedWatchStart.timeIntervalSince(startedAt) > -2.0
            return elapsedSinceLocalStart > 3.0
                && sampledAfterLocalStart
                && sampledAfterStopFence
                && snapshotLag >= -15.0
                && snapshotLag <= 60.0
                && report.capturedDuration < elapsedSinceLocalStart + 2.0
                && watchStartedAfterLocal
        }()

        if isLocalActive, !inTransition, localCapturesOnPhone, startedAfterLocalSession {
            return .takeoverToWatch
        }
        if localCapturesOnPhone {
            return .warnConcurrent
        }
        return .ignore
    }
}

public enum WatchRemoteStopDecision: Equatable, Sendable {
    case stop(sessionID: UUID)
    case alreadyIdle
    case reject
}

/// Pure, cross-platform decision logic executed on Apple Watch when receiving `StopCapture`.
public enum WatchRemoteStopPolicy {
    public static let maxClockLeadSkew: TimeInterval = 30
    public static let scopedCommandTTL: TimeInterval = 15 * 60
    public static let unscopedCommandTTL: TimeInterval = 120
    public static let activationGraceSeconds: TimeInterval = 5

    public static func evaluate(
        command: StopCapture,
        boundReceiverDeviceID: UUID?,
        boundLibraryInstanceID: UUID?,
        activeSessionID: UUID?,
        isSessionActive: Bool,
        lastUserActivatedAt: Date?,
        now: Date
    ) -> WatchRemoteStopDecision {
        guard let boundReceiverDeviceID,
              let boundLibraryInstanceID,
              boundReceiverDeviceID == command.receiverDeviceID,
              boundLibraryInstanceID == command.libraryInstanceID else {
            return .reject
        }
        guard let activeSessionID, isSessionActive else {
            return .alreadyIdle
        }
        let age = now.timeIntervalSince(command.requestedAt)
        if let targetSessionID = command.targetSessionID {
            guard activeSessionID == targetSessionID else { return .reject }
            guard age >= -maxClockLeadSkew, age <= scopedCommandTTL else { return .reject }
        } else {
            guard age >= -maxClockLeadSkew, age <= unscopedCommandTTL else { return .reject }
        }
        if let lastUserActivatedAt,
           lastUserActivatedAt > command.requestedAt.addingTimeInterval(activationGraceSeconds) {
            return .reject
        }
        return .stop(sessionID: activeSessionID)
    }
}
