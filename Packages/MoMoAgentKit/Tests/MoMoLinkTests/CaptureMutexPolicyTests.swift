import Foundation
import Testing
import MoMoContracts
@testable import MoMoLink

struct CaptureMutexPolicyTests {
    private func makeWatchSnapshot(
        libraryID: UUID = UUID(),
        sessionID: UUID? = UUID(),
        epochID: UUID? = nil,
        revision: Int64 = 1,
        sampledAt: Date,
        activity: WatchCaptureActivity,
        capturedDuration: TimeInterval = 0,
        sealedDuration: TimeInterval = 0,
        supportsRemoteStop: Bool? = true
    ) throws -> StatusSnapshot {
        let resolvedEpoch = activity == .recording ? (epochID ?? UUID()) : epochID
        let lastFrame: Int64? = activity == .recording ? Int64(max(1, capturedDuration * 16_000)) : nil
        let hz: Double? = activity == .recording ? 16_000 : nil
        return try StatusSnapshot(
            sourceDeviceID: UUID(),
            sourceBuild: "210",
            sourceStoreInstanceID: UUID(),
            revision: revision,
            sampledAt: sampledAt,
            payload: .watch(try WatchCaptureStatus(
                receiverLibraryInstanceID: libraryID,
                sessionID: sessionID,
                epochID: resolvedEpoch,
                activity: activity,
                capturedDuration: capturedDuration,
                sealedDuration: sealedDuration,
                pendingChunkCount: 0,
                pendingBytes: 0,
                lastSampleFrame: lastFrame,
                timebaseHz: hz,
                audioBatchVersion: 1,
                supportsRemoteStop: supportsRemoteStop
            ))
        )
    }

    // MARK: - Axis 2 P0 #1: Mutual Annihilation & Stale Pre-existing Snapshot Defense

    @Test func stalePreexistingWatchSnapshotNeverKillsActivePhoneCapture() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // Watch recorded 10s at T=-50..-40 while disconnected, then reconnected at T=+4 after iPhone started at T=0.
        let staleSnapshot = try makeWatchSnapshot(
            sampledAt: t0.addingTimeInterval(-40),
            activity: .recording,
            capturedDuration: 10,
            sealedDuration: 0
        )
        let decision = WatchTakeoverPolicy.evaluate(
            snapshot: staleSnapshot,
            restored: false,
            observedAt: t0.addingTimeInterval(4),
            localCapturesOnPhone: true,
            isLocalActive: true,
            inTransition: false,
            localSessionStartedAt: t0,
            preexistingWatchSessionID: nil,
            stoppingWatchSessionID: nil,
            lastStopRequestedAt: nil
        )
        #expect(decision == .warnConcurrent)
    }

    @Test func concurrentWatchStartAndPhoneSelectNeverMutuallyAnnihilate() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // T=10.0 Watch starts W1; T=10.5 iPhone selects .phone (unscoped stop fence at 10.5);
        // T=11.0 iPhone local session starts; T=14.5 in-flight W1 snapshot (sampled at 10.5, duration 0.5s) lands.
        let w1 = UUID()
        let inFlightSnapshot = try makeWatchSnapshot(
            sessionID: w1,
            sampledAt: t0.addingTimeInterval(10.5),
            activity: .recording,
            capturedDuration: 0.5,
            sealedDuration: 0
        )
        let decision = WatchTakeoverPolicy.evaluate(
            snapshot: inFlightSnapshot,
            restored: false,
            observedAt: t0.addingTimeInterval(14.5),
            localCapturesOnPhone: true,
            isLocalActive: true,
            inTransition: false,
            localSessionStartedAt: t0.addingTimeInterval(11.0),
            preexistingWatchSessionID: nil,
            stoppingWatchSessionID: nil,
            lastStopRequestedAt: t0.addingTimeInterval(10.5)
        )
        #expect(decision == .warnConcurrent)
    }

    @Test func genuineFreshWatchStartAfterPhoneSessionTriggersCleanTakeover() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let freshWatchSession = UUID()
        // iPhone started at T=0; Watch started at T=5, sampled at T=6 (duration 1s), observed at T=6.2.
        let freshSnapshot = try makeWatchSnapshot(
            sessionID: freshWatchSession,
            sampledAt: t0.addingTimeInterval(6.0),
            activity: .recording,
            capturedDuration: 1.0,
            sealedDuration: 0
        )
        let decision = WatchTakeoverPolicy.evaluate(
            snapshot: freshSnapshot,
            restored: false,
            observedAt: t0.addingTimeInterval(6.2),
            localCapturesOnPhone: true,
            isLocalActive: true,
            inTransition: false,
            localSessionStartedAt: t0,
            preexistingWatchSessionID: UUID(),
            stoppingWatchSessionID: UUID(),
            lastStopRequestedAt: t0.addingTimeInterval(-1.0)
        )
        #expect(decision == .takeoverToWatch)
    }

    @Test func preexistingOrStoppingWatchSessionNeverTriggersTakeover() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let priorSession = UUID()
        let snapshot = try makeWatchSnapshot(
            sessionID: priorSession,
            sampledAt: t0.addingTimeInterval(10),
            activity: .recording,
            capturedDuration: 2,
            sealedDuration: 0
        )
        #expect(WatchTakeoverPolicy.evaluate(
            snapshot: snapshot,
            restored: false,
            observedAt: t0.addingTimeInterval(11),
            localCapturesOnPhone: true,
            isLocalActive: true,
            inTransition: false,
            localSessionStartedAt: t0,
            preexistingWatchSessionID: priorSession,
            stoppingWatchSessionID: nil,
            lastStopRequestedAt: nil
        ) == .warnConcurrent)

        #expect(WatchTakeoverPolicy.evaluate(
            snapshot: snapshot,
            restored: false,
            observedAt: t0.addingTimeInterval(11),
            localCapturesOnPhone: true,
            isLocalActive: true,
            inTransition: false,
            localSessionStartedAt: t0,
            preexistingWatchSessionID: nil,
            stoppingWatchSessionID: priorSession,
            lastStopRequestedAt: nil
        ) == .ignore)
    }

    // MARK: - Axis 2 P1 #6: Mixed-Version Capability Gate & Stale Live Status Cap

    @Test func legacyWatchWithoutRemoteStopCapabilityNeverReceivesStopCapture() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_500)
        let watchSession = UUID()
        let legacyRecording = try makeWatchSnapshot(
            sessionID: watchSession,
            sampledAt: now.addingTimeInterval(-5),
            activity: .recording,
            capturedDuration: 15,
            supportsRemoteStop: nil
        )
        let planRecording = WatchStopRequestPolicy.plan(
            snapshot: legacyRecording,
            restored: false,
            observedAt: now.addingTimeInterval(-2),
            canSendToPeer: true,
            isReachable: true,
            now: now
        )
        #expect(planRecording == .skip(WatchStopRequestResult(
            outcome: .watchUnsupportedOrUnconfirmed,
            targetSessionID: watchSession
        )))

        let legacyIdle = try makeWatchSnapshot(
            sessionID: nil,
            sampledAt: now.addingTimeInterval(-60),
            activity: .idle,
            capturedDuration: 0,
            supportsRemoteStop: nil
        )
        let planIdle = WatchStopRequestPolicy.plan(
            snapshot: legacyIdle,
            restored: false,
            observedAt: now.addingTimeInterval(-60),
            canSendToPeer: true,
            isReachable: true,
            now: now
        )
        #expect(planIdle == .skip(WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil)))
    }

    @Test func staleLiveWatchObservationBeyond12HoursIsNotTreatedAsKnownActive() throws {
        let now = Date(timeIntervalSince1970: 1_800_100_000)
        let oldLive = try makeWatchSnapshot(
            sessionID: UUID(),
            sampledAt: now.addingTimeInterval(-13 * 3_600),
            activity: .recording,
            capturedDuration: 20,
            supportsRemoteStop: true
        )
        let planOffline = WatchStopRequestPolicy.plan(
            snapshot: oldLive,
            restored: false,
            observedAt: now.addingTimeInterval(-13 * 3_600),
            canSendToPeer: true,
            isReachable: false,
            now: now
        )
        #expect(planOffline == .skip(WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil)))
    }

    // MARK: - Axis 2 P1 #3: Explicit Stop Execution ACK vs Bare control_preserved

    @Test func controlReplyMetadataRoundTripsExplicitStopCaptureAcknowledgement() throws {
        let session = UUID()
        let stoppedMeta = try LinkWireFormat.controlReplyMetadata(
            preserved: true,
            stopAcknowledgement: .stopped,
            stoppedSessionID: session
        )
        let parsedStopped = LinkWireFormat.stopCaptureReply(stoppedMeta)
        #expect(parsedStopped?.acknowledgement == .stopped)
        #expect(parsedStopped?.stoppedSessionID == session)

        let rejectedMeta = try LinkWireFormat.controlReplyMetadata(
            preserved: true,
            stopAcknowledgement: .rejected
        )
        let parsedRejected = LinkWireFormat.stopCaptureReply(rejectedMeta)
        #expect(parsedRejected?.acknowledgement == .rejected)
        #expect(parsedRejected?.stoppedSessionID == nil)

        let bareAckOnly = try LinkWireFormat.controlReplyMetadata(preserved: true)
        #expect(LinkWireFormat.stopCaptureReply(bareAckOnly) == nil)
    }

    @Test func stopResultResolutionRequiresExplicitExecutionConfirmation() {
        let sid = UUID()
        let actualStopped = UUID()
        #expect(WatchStopRequestPolicy.resolve(
            watchKnownActive: true,
            targetSessionID: sid,
            delivery: .delivered(stopAcknowledgement: .stopped, stoppedSessionID: actualStopped)
        ) == WatchStopRequestResult(outcome: .stoppedWatch, targetSessionID: actualStopped))

        #expect(WatchStopRequestPolicy.resolve(
            watchKnownActive: true,
            targetSessionID: sid,
            delivery: .delivered(stopAcknowledgement: .alreadyIdle, stoppedSessionID: nil)
        ) == WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil))

        // Bare control_preserved: true (nil ack) or explicit .rejected must NOT claim Watch stopped!
        #expect(WatchStopRequestPolicy.resolve(
            watchKnownActive: true,
            targetSessionID: sid,
            delivery: .delivered(stopAcknowledgement: nil, stoppedSessionID: nil)
        ) == WatchStopRequestResult(outcome: .watchUnsupportedOrUnconfirmed, targetSessionID: sid))

        #expect(WatchStopRequestPolicy.resolve(
            watchKnownActive: true,
            targetSessionID: sid,
            delivery: .delivered(stopAcknowledgement: .rejected, stoppedSessionID: nil)
        ) == WatchStopRequestResult(outcome: .watchUnsupportedOrUnconfirmed, targetSessionID: sid))
    }

    // MARK: - Axis 2 P1 #2: Watch-Side Session-Scoped TTL & Resume Protection

    @Test func watchRemoteStopEnforcesScopedTTLAndProtectsResumedSession() {
        let phone = UUID()
        let lib = UUID()
        let s1 = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        let scopedCmd = StopCapture(
            receiverDeviceID: phone,
            libraryInstanceID: lib,
            targetSessionID: s1,
            requestedAt: t0,
            takeoverDevice: "phone"
        )

        // 1. Valid scoped command within 15 min TTL stops active session S1.
        #expect(WatchRemoteStopPolicy.evaluate(
            command: scopedCmd,
            boundReceiverDeviceID: phone,
            boundLibraryInstanceID: lib,
            activeSessionID: s1,
            isSessionActive: true,
            lastUserActivatedAt: t0.addingTimeInterval(-60),
            now: t0.addingTimeInterval(600)
        ) == .stop(sessionID: s1))

        // 2. Stale scoped command arriving 2 hours later MUST be rejected.
        #expect(WatchRemoteStopPolicy.evaluate(
            command: scopedCmd,
            boundReceiverDeviceID: phone,
            boundLibraryInstanceID: lib,
            activeSessionID: s1,
            isSessionActive: true,
            lastUserActivatedAt: t0.addingTimeInterval(-60),
            now: t0.addingTimeInterval(7_200)
        ) == .reject)

        // 3. Watch paused & resumed the SAME session S1 at T=+20s after iPhone requested stop at T=0 -> rejected!
        #expect(WatchRemoteStopPolicy.evaluate(
            command: scopedCmd,
            boundReceiverDeviceID: phone,
            boundLibraryInstanceID: lib,
            activeSessionID: s1,
            isSessionActive: true,
            lastUserActivatedAt: t0.addingTimeInterval(20),
            now: t0.addingTimeInterval(25)
        ) == .reject)

        // 4. Foreign library rejected; stopped Watch reports .alreadyIdle.
        #expect(WatchRemoteStopPolicy.evaluate(
            command: scopedCmd,
            boundReceiverDeviceID: phone,
            boundLibraryInstanceID: UUID(),
            activeSessionID: s1,
            isSessionActive: true,
            lastUserActivatedAt: t0.addingTimeInterval(-10),
            now: t0.addingTimeInterval(5)
        ) == .reject)

        #expect(WatchRemoteStopPolicy.evaluate(
            command: scopedCmd,
            boundReceiverDeviceID: phone,
            boundLibraryInstanceID: lib,
            activeSessionID: s1,
            isSessionActive: false,
            lastUserActivatedAt: t0.addingTimeInterval(-10),
            now: t0.addingTimeInterval(5)
        ) == .alreadyIdle)
    }

    // MARK: - Axis 2 P2 #9: Urgent stopCapture Bypasses Receipt Cooldown & Byte Budget

    @Test func urgentStopCaptureBypassesChannelCooldownAndReceiptBudget() throws {
        var state = LinkControlSubmissionState()
        let phone = UUID()
        let lib = UUID()
        let hash = String(repeating: "a", count: 64)

        // Fill state with receipts and force a channel cooldown.
        let r0 = ControlMessage.receipt(try Receipt(
            receiverDeviceID: phone, libraryInstanceID: lib, chunkID: UUID(),
            audioSHA256: hash, manifestSHA256: hash
        ))
        #expect(try state.reserve(r0, now: 100) == .submitted)
        _ = try state.didFinish(r0, failed: true, channelFailure: true, now: 101)
        #expect(state.isRecoveringChannel)

        // Normal receipt is deferred during channel cooldown.
        let r1 = ControlMessage.receipt(try Receipt(
            receiverDeviceID: phone, libraryInstanceID: lib, chunkID: UUID(),
            audioSHA256: hash, manifestSHA256: hash
        ))
        #expect(try state.reserve(r1, now: 102) == .deferred)

        // Urgent stopCapture bypasses channel cooldown and budget.
        let stop = ControlMessage.stopCapture(StopCapture(
            receiverDeviceID: phone, libraryInstanceID: lib,
            targetSessionID: UUID(), requestedAt: Date(timeIntervalSince1970: 1_800_000_100),
            takeoverDevice: "phone"
        ))
        #expect(try state.reserve(stop, now: 102, bypassChannelCooldownAndBudget: true) == .submitted)
    }
}
