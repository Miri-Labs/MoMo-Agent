import AVFAudio
import CoreLocation
import Foundation
import SQLite3
import XCTest
import MoMoContracts
import MoMoLink
import MoMoRecording
@testable import MoMoAgentWatch

#if DEBUG && targetEnvironment(simulator)
/// Admitted capture uses native simulator input. Capacity, event delivery and the diagnostic write fault are controlled;
/// these tests do not prove physical Watch route switching or an actual media-server reset.
@MainActor
final class WatchCaptureReliabilityTests: XCTestCase {
    func testInterruptionEndWithoutPlaybackHintResumesTheSameRecordingAndRetainsAudio() async throws {
        let fixture = try await makeFixture()
        let runtime = fixture.runtime
        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        let session = try XCTUnwrap(runtime.sessionID)
        let firstEpoch = try XCTUnwrap(runtime.epochID)
        fixture.audioSession.microphoneGate.interruptionBegan()
        await runtime.handleAudioEvent(.interruptionBegan)
        XCTAssertEqual(runtime.captureState.intent, .recording)
        XCTAssertEqual(runtime.captureState.activity, .interrupted)
        XCTAssertNil(runtime.epochID)
        fixture.audioSession.microphoneGate.interruptionEnded(shouldResume: false)
        await runtime.handleAudioEvent(.interruptionEnded(shouldResume: false))
        try await waitForSamples(runtime, store: fixture.store)
        XCTAssertEqual(runtime.sessionID, session)
        XCTAssertNotEqual(runtime.epochID, firstEpoch)
        try await runtime.stop()
        let chunks = try await fixture.store.pendingChunks()
        XCTAssertTrue(chunks.contains { $0.envelope.manifest.epochID == firstEpoch })
        XCTAssertEqual(Set(chunks.map { $0.envelope.manifest.epochID }).count, 2)
        let stopped = runtime.captureState
        await runtime.handleAudioEvent(.interruptionEnded(shouldResume: false))
        XCTAssertEqual(runtime.captureState, stopped)
        XCTAssertNil(runtime.epochID)
    }

    func testPreflightCapacityRefusalKeepsItsReasonAfterFinalizationAndRestart() async throws {
        continueAfterFailure = false
        let capacityReader = CaptureCapacityReader { _ in 1 }
        let fixture = try await makeFixture(capacityReader: capacityReader)
        let runtime = fixture.runtime
        var refusal: CaptureCapacitySnapshot?
        do {
            try await runtime.start()
            XCTFail("Insufficient capacity must reject capture before starting an epoch.")
        } catch CaptureCapacityError.insufficient(let snapshot) {
            refusal = snapshot
        }
        let snapshot = try XCTUnwrap(refusal)
        XCTAssertEqual(snapshot.availableBytes, 1)
        XCTAssertEqual(snapshot.stage, .starting)
        XCTAssertGreaterThan(snapshot.budget.requiredBytes, snapshot.availableBytes)
        let sessionID = try XCTUnwrap(runtime.sessionID)
        XCTAssertEqual(runtime.captureState.intent, .paused)
        XCTAssertEqual(runtime.captureState.activity, .failed)
        XCTAssertEqual(runtime.captureState.capturedFrames, 0)
        XCTAssertNil(runtime.epochID)
        XCTAssertFalse(runtime.isFinalizingCapture)
        XCTAssertFalse(fixture.audioSession.microphoneGate.allowsInput())
        let reason = try XCTUnwrap(runtime.diagnostic)
        XCTAssertEqual(reason.code, .lowSpace)
        XCTAssertEqual(reason.capacity, snapshot)
        let history = try await fixture.store.captureDiagnostics()
        XCTAssertEqual(history.first?.code, .finalized, "Successful cleanup must still be persisted.")
        XCTAssertTrue(history.contains { $0.id == reason.id && $0.code == .lowSpace })
        let intent = try await fixture.store.intent(sessionID: sessionID)
        XCTAssertEqual(intent, .paused)
        let chunks = try await fixture.store.pendingChunks()
        let events = try await fixture.store.pendingCaptureEvents()
        XCTAssertTrue(chunks.isEmpty)
        XCTAssertTrue(events.isEmpty, "Preflight refusal must not create an epoch or capture event.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.rootURL.appendingPathComponent("Encoding").path))
        for name in ["CaptureWorking", "CaptureReady", "CaptureRepair"] {
            let entries = try FileManager.default.contentsOfDirectory(at: fixture.rootURL.appendingPathComponent(name),
                                                                      includingPropertiesForKeys: nil)
            XCTAssertTrue(entries.isEmpty, "No audio may be written after preflight refusal.")
        }

        let controls = try ControlInbox(directory: fixture.rootURL.appendingPathComponent("ControlInbox", isDirectory: true))
        let transport = try WatchConnectivityTransport(
            preserveFile: { _, _ in throw ReliabilityTestError.unexpectedConnectivity },
            preserveControl: { try controls.preserve($0) }, event: { _ in })
        let restoredAudio = WatchAudioSession()
        defer { restoredAudio.close() }
        let restored = WatchRuntime(store: fixture.store,
            encoderDirectory: fixture.rootURL.appendingPathComponent("Encoding", isDirectory: true),
            sourceDeviceID: UUID(), sourceBuild: "watch-reliability-test", controls: controls, transport: transport,
            capacityReader: capacityReader, audioSession: restoredAudio)
        restored.configureSimulatorTestCapture()
        await restored.bootstrap()
        XCTAssertTrue(restored.ready, restored.failure ?? "Bootstrap failed.")
        XCTAssertNil(restored.sessionID)
        XCTAssertEqual(restored.captureState.intent, .stopped)
        XCTAssertEqual(restored.elapsedSeconds, 0)
        XCTAssertEqual(restored.diagnostic?.id, reason.id)
        XCTAssertEqual(restored.diagnostic?.code, .lowSpace)
        let restoredState = restored.captureState
        await restored.handleAudioEvent(.interruptionEnded(shouldResume: true))
        await restored.handleAudioEvent(.mediaServicesReset)
        XCTAssertEqual(restored.captureState, restoredState)
        XCTAssertNil(restored.epochID)
        XCTAssertFalse(restoredAudio.microphoneGate.allowsInput())
        XCTAssertEqual(restored.diagnostic?.id, reason.id)
        let finalHistory = try await fixture.store.captureDiagnostics()
        XCTAssertEqual(finalHistory.map(\.id), history.map(\.id), "Late system events must not attempt a restart.")
        attach("watch-capacity-reason-survives-finalization", fields: [
            "scope": "controlled_capacity_preflight_real_runtime_and_persistent_ledger_no_audio_input",
            "rootID": fixture.rootURL.lastPathComponent, "sessionID": sessionID.uuidString,
            "availableBytes": snapshot.availableBytes, "requiredBytes": snapshot.budget.requiredBytes,
            "visibleCode": reason.code.rawValue, "historyCodes": history.map { $0.code.rawValue },
            "retainedChunkCount": chunks.count, "captureEventCount": events.count,
            "restartPreservedReason": restored.diagnostic?.id == reason.id
        ])
    }

    func testRealTapCapacityRefusalKeepsLowSpaceAfterSuccessfulCleanup() async throws {
        continueAfterFailure = false
        let reads = CapacityAdmissionReads()
        let fixture = try await makeFixture(capacityReader: CaptureCapacityReader { _ in
            reads.next() == 1 ? Int64.max : 1
        })
        let runtime = fixture.runtime
        try await runtime.start()
        let sessionID = try XCTUnwrap(runtime.sessionID)
        let deadline = ContinuousClock.now + .seconds(15)
        while runtime.failure == nil || runtime.isFinalizingCapture || runtime.epochID != nil {
            guard ContinuousClock.now < deadline else { throw ReliabilityTestError.timedOut("native first-chunk capacity refusal") }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(reads.value, 2, "Preflight must pass; the real encoder's first chunk must be refused.")
        let reason = try XCTUnwrap(runtime.diagnostic)
        XCTAssertEqual(reason.code, .lowSpace)
        let snapshot = try XCTUnwrap(reason.capacity)
        XCTAssertEqual(snapshot.availableBytes, 1)
        XCTAssertEqual(snapshot.stage, .starting)
        let epochID = try XCTUnwrap(reason.epochID)
        let tap = try XCTUnwrap(reason.context?.tap)
        XCTAssertGreaterThan(tap.receivedFrames, 0, "This refusal must follow actual microphone input.")
        XCTAssertGreaterThan(tap.receivedBlocks, 0)
        XCTAssertEqual(runtime.captureState.intent, .paused)
        XCTAssertEqual(runtime.captureState.activity, .failed)
        XCTAssertEqual(runtime.captureState.capturedFrames, 0)
        XCTAssertFalse(fixture.audioSession.microphoneGate.allowsInput())
        XCTAssertTrue(runtime.failure?.contains(CaptureCapacityError.insufficient(snapshot).localizedDescription) == true,
                      "The original capacity refusal must still reach the user after successful cleanup.")
        let history = try await fixture.store.captureDiagnostics()
        let completion = try XCTUnwrap(history.first)
        XCTAssertEqual(completion.code, .finalized)
        XCTAssertEqual(completion.epochID, epochID)
        XCTAssertNil(completion.context?.safeError)
        XCTAssertFalse(history.contains { $0.code == .cleanupFailed })
        XCTAssertTrue(history.contains { $0.id == reason.id })
        let chunks = try await fixture.store.pendingChunks()
        XCTAssertTrue(chunks.isEmpty)
        let epochDirectory = fixture.rootURL.appendingPathComponent("Encoding")
            .appendingPathComponent(sessionID.uuidString).appendingPathComponent(epochID.uuidString)
        let entries = try FileManager.default.contentsOfDirectory(at: epochDirectory, includingPropertiesForKeys: nil)
        XCTAssertTrue(entries.isEmpty, "Capacity refusal must happen before creating the AAC file.")
        let intent = try await fixture.store.intent(sessionID: sessionID)
        XCTAssertEqual(intent, .paused)
        let events = try await fixture.store.pendingCaptureEvents()
        let interruptions = events.compactMap { message -> CaptureEpochInterrupted? in
            if case .epochInterrupted(let event) = message { return event }
            return nil
        }
        XCTAssertEqual(interruptions.count, 1)
        XCTAssertEqual(interruptions.first?.epochID, epochID)
        XCTAssertEqual(interruptions.first?.reason, .failed)
        let stoppedState = runtime.captureState
        await runtime.handleAudioEvent(.interruptionEnded(shouldResume: true))
        await runtime.handleAudioEvent(.mediaServicesReset)
        XCTAssertEqual(runtime.captureState, stoppedState)
        XCTAssertNil(runtime.epochID)
        XCTAssertEqual(reads.value, 2)
        XCTAssertEqual(runtime.diagnostic?.id, reason.id)
        let finalHistory = try await fixture.store.captureDiagnostics()
        XCTAssertEqual(finalHistory.map(\.id), history.map(\.id))
        attach("watch-native-capacity-refusal-keeps-reason", fields: [
            "scope": "real_simulator_tap_controlled_capacity_refusal_before_first_AAC_no_WC",
            "rootID": fixture.rootURL.lastPathComponent, "sessionID": sessionID.uuidString,
            "epochID": epochID.uuidString, "capacityReadCount": reads.value,
            "receivedTapFrames": tap.receivedFrames, "receivedTapBlocks": tap.receivedBlocks,
            "visibleCode": reason.code.rawValue, "completionCode": completion.code.rawValue,
            "retainedChunkCount": chunks.count, "epochInterruptionCount": interruptions.count
        ])
    }

    func testRealTapRejectsDisallowedInputBeforeDeliveringAnyPCM() async throws {
        continueAfterFailure = false
        let session = WatchAudioSession()
        let engine = AudioCaptureEngine()
        addTeardownBlock { @MainActor in
            engine.stop()
            defer { session.close() }
            try await session.deactivate()
        }
        try await session.activate()
        let selected = AVAudioSession.sharedInstance()
        XCTAssertEqual(selected.category, .record)
        XCTAssertEqual(selected.categoryOptions.rawValue, 0)
        XCTAssertFalse(selected.currentRoute.inputs.isEmpty)
        XCTAssertTrue(selected.currentRoute.inputs.allSatisfy { $0.portType == .builtInMic })

        let input = try engine.start(inputAllowed: { false })
        let rejection = try await withThrowingTaskGroup(of: RejectedInput.self) { group in
            group.addTask {
                var delivered = 0
                var iterator = input.blocks.makeAsyncIterator()
                do {
                    while try await iterator.next() != nil { delivered += 1 }
                } catch let error as AudioCaptureError {
                    return RejectedInput(deliveredBlocks: delivered, error: error)
                }
                throw ReliabilityTestError.inputEndedWithoutRejection
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw ReliabilityTestError.timedOut("first real microphone tap")
            }
            defer { group.cancelAll() }
            let first = try await group.next()
            return try XCTUnwrap(first)
        }
        engine.stop()
        XCTAssertEqual(rejection.error, .unexpectedInputRoute)
        XCTAssertEqual(rejection.deliveredBlocks, 0)
        let health = engine.healthSnapshot
        XCTAssertGreaterThan(health.receivedBlocks, 0)
        XCTAssertGreaterThan(health.receivedFrames, 0)
        XCTAssertNotNil(health.lastTapUptime)
        XCTAssertEqual(health.droppedBlocks, 0)
        attach("watch-route-gate-real-tap", fields: [
            "scope": "real_simulator_tap_with_controlled_closed_gate_no_physical_route_switch",
            "inputRate": input.sampleRate, "deliveredBlocks": rejection.deliveredBlocks,
            "receivedTapBlocks": health.receivedBlocks, "receivedTapFrames": health.receivedFrames,
            "routeType": "builtInMic", "categoryOptions": selected.categoryOptions.rawValue
        ])
    }

    func testMediaResetStartsANewRealEpochAndLateEventsCannotUndoUserPause() async throws {
        continueAfterFailure = false
        let fixture = try await makeFixture()
        let runtime = fixture.runtime
        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        let sessionID = try XCTUnwrap(runtime.sessionID)
        let firstEpoch = try XCTUnwrap(runtime.epochID)
        let firstFrames = runtime.captureState.capturedFrames

        await runtime.handleAudioEvent(.mediaServicesReset)
        XCTAssertEqual(runtime.sessionID, sessionID)
        XCTAssertEqual(runtime.captureState.intent, .recording, runtime.failure ?? "Recording intent was lost.")
        let secondEpoch = try XCTUnwrap(runtime.epochID, runtime.failure ?? "Reset recovery did not create an epoch.")
        XCTAssertNotEqual(secondEpoch, firstEpoch)
        try await waitForSamples(runtime, store: fixture.store)
        let diagnostics = try await fixture.store.captureDiagnostics()
        let reset = try XCTUnwrap(diagnostics.first { $0.code == .mediaServicesReset })
        XCTAssertEqual(reset.sessionID, sessionID)
        XCTAssertEqual(reset.epochID, firstEpoch, "The diagnosis must preserve the disrupted epoch identity.")
        XCTAssertGreaterThanOrEqual(reset.observedFrames, firstFrames)
        XCTAssertEqual(reset.context?.trigger, .audioSession)
        XCTAssertEqual(reset.context?.intent, .recording)
        XCTAssertTrue(diagnostics.contains { $0.code == .resumeSucceeded && $0.epochID == secondEpoch })
        let recordingIntent = try await fixture.store.intent(sessionID: sessionID)
        XCTAssertEqual(recordingIntent, .recording)

        try await runtime.stop()
        let stoppedState = runtime.captureState
        let stoppedDuration = runtime.elapsedSeconds
        XCTAssertEqual(stoppedState.intent, .stopped)
        XCTAssertNil(runtime.epochID)
        XCTAssertEqual(runtime.inputLevel, 0)
        let chunks = try await fixture.store.pendingChunks()
        XCTAssertEqual(Set(chunks.map { $0.envelope.manifest.epochID }), [firstEpoch, secondEpoch])
        let events = try await fixture.store.pendingCaptureEvents()
        let endings = epochEndings(events)
        XCTAssertEqual(endings.count, 2)
        XCTAssertTrue(endings.contains { $0.epochID == firstEpoch && $0.reason == .interrupted })
        XCTAssertTrue(endings.contains { $0.epochID == secondEpoch && $0.reason == .stopped })
        try validateAudio(chunks, endings: endings)

        await runtime.handleAudioEvent(.interruptionEnded(shouldResume: true))
        await runtime.handleAudioEvent(.mediaServicesReset)
        let observationEnds = ContinuousClock.now + .milliseconds(500)
        repeat {
            XCTAssertEqual(runtime.captureState, stoppedState)
            XCTAssertNil(runtime.epochID)
            XCTAssertEqual(runtime.inputLevel, 0)
            XCTAssertEqual(runtime.elapsedSeconds, stoppedDuration)
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < observationEnds

        let reopened = try RecordingStore(rootURL: fixture.rootURL)
        let stoppedIntent = try await reopened.intent(sessionID: sessionID)
        XCTAssertEqual(stoppedIntent, .stopped)
        let retained = try await reopened.pendingChunks()
        XCTAssertEqual(retained.map { $0.envelope.manifest.chunkID }, chunks.map { $0.envelope.manifest.chunkID })
        let retainedEvents = try await reopened.pendingCaptureEvents()
        XCTAssertEqual(retainedEvents, events)
        try validateAudio(retained, endings: endings)
        let cleanup = try await reopened.cleanupAcknowledgedChunks()
        XCTAssertTrue(cleanup.isEmpty, "No receipt exists; both epochs must retain their original audio.")
        attach("watch-media-reset-recovery", fields: [
            "scope": "real_simulator_sampling_controlled_runtime_media_reset_event_no_WC",
            "rootID": fixture.rootURL.lastPathComponent, "sessionID": sessionID.uuidString,
            "disruptedEpoch": firstEpoch.uuidString, "recoveredEpoch": secondEpoch.uuidString,
            "diagnosticEpoch": reset.epochID?.uuidString ?? "", "stoppedFrames": stoppedState.capturedFrames,
            "retainedChunkCount": retained.count, "lateEventsKeptStopped": true
        ])
    }

    func testDiagnosticInsertFailureStillStopsSealsAndPreservesOriginalAudio() async throws {
        continueAfterFailure = false
        let fixture = try await makeFixture()
        let runtime = fixture.runtime
        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        let sessionID = try XCTUnwrap(runtime.sessionID)
        let epochID = try XCTUnwrap(runtime.epochID)
        let observedFrames = runtime.captureState.capturedFrames
        try execute("""
            CREATE TRIGGER reliability_reject_diagnostic BEFORE INSERT ON capture_diagnostics
            BEGIN SELECT RAISE(FAIL, 'reliability_diagnostic_write_fault'); END;
            """, root: fixture.rootURL)
        var stopError: (any Error)?
        do { try await runtime.stop() }
        catch { stopError = error }
        let reported = try XCTUnwrap(stopError, "A failed diagnostic write must remain visible to the caller.")
        let safe = CaptureDiagnosticSafeError(error: reported, family: .database)
        XCTAssertEqual(safe.domain, .sqlite)
        XCTAssertEqual(safe.code, Int(SQLITE_CONSTRAINT))
        XCTAssertTrue(String(describing: reported).contains("reliability_diagnostic_write_fault"))
        XCTAssertEqual(runtime.captureState.intent, .stopped)
        XCTAssertEqual(runtime.captureState.activity, .stopped)
        XCTAssertNil(runtime.epochID)
        XCTAssertFalse(runtime.isFinalizingCapture)
        XCTAssertEqual(runtime.inputLevel, 0)
        XCTAssertFalse(fixture.audioSession.microphoneGate.allowsInput())
        let stoppedIntent = try await fixture.store.intent(sessionID: sessionID)
        XCTAssertEqual(stoppedIntent, .stopped)
        let stoppedState = runtime.captureState
        let chunks = try await fixture.store.pendingChunks()
        XCTAssertFalse(chunks.isEmpty)
        XCTAssertEqual(Set(chunks.map { $0.envelope.manifest.epochID }), [epochID])
        let events = try await fixture.store.pendingCaptureEvents()
        let endings = epochEndings(events)
        let ending = try XCTUnwrap(endings.first { $0.epochID == epochID })
        XCTAssertEqual(ending.reason, .stopped)
        XCTAssertGreaterThanOrEqual(ending.endFrame, observedFrames)
        try validateAudio(chunks, endings: endings)

        try execute("DROP TRIGGER reliability_reject_diagnostic", root: fixture.rootURL)
        let reopened = try RecordingStore(rootURL: fixture.rootURL)
        let recovery = try await reopened.recover()
        XCTAssertTrue(recovery.damaged.isEmpty && recovery.missing.isEmpty && recovery.unfinished.isEmpty)
        let reopenedIntent = try await reopened.intent(sessionID: sessionID)
        XCTAssertEqual(reopenedIntent, .stopped)
        let retained = try await reopened.pendingChunks()
        XCTAssertEqual(retained.map { $0.envelope.manifest.chunkID }, chunks.map { $0.envelope.manifest.chunkID })
        let retainedEvents = try await reopened.pendingCaptureEvents()
        XCTAssertEqual(retainedEvents, events)
        try validateAudio(retained, endings: endings)
        XCTAssertEqual(runtime.captureState, stoppedState)
        let diagnostics = try await reopened.captureDiagnostics()
        XCTAssertTrue(diagnostics.contains { $0.code == .firstSamples && $0.epochID == epochID })
        XCTAssertFalse(diagnostics.contains { $0.code == .stopped || $0.code == .finalized },
                       "The trigger must reject actual diagnostic writes, not manufacture successful evidence.")
        attach("watch-diagnostic-fault-stopped-safely", fields: [
            "scope": "real_simulator_sampling_with_SQLite_diagnostic_insert_fault_no_WC",
            "rootID": fixture.rootURL.lastPathComponent, "sessionID": sessionID.uuidString,
            "epochID": epochID.uuidString, "sealedFrames": ending.endFrame,
            "sqliteCode": safe.code ?? -1, "retainedChunkCount": retained.count,
            "chunks": retained.map { ["id": $0.envelope.manifest.chunkID.uuidString,
                "sha256": $0.envelope.manifest.audioSHA256] }
        ])
    }

    func testSilentWatchFileQueueKeepsBoundedRecoveryOnlyForActionableAudio() {
        let full = LinkSubmissionState.fallbackMaximumOutstandingFiles
        XCTAssertEqual(full, 2)
        // Reachable mode bypasses transferFile via AudioBlock/LocalSync, so no BLE fallback recheck timer is needed.
        XCTAssertNil(WatchTransportPolicy.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: full, peerAvailable: true, isReachable: true, fallbackQueueStalled: false))
        // Unreachable moving fallback queue rechecks every 300s.
        XCTAssertEqual(WatchTransportPolicy.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: full, peerAvailable: true, isReachable: false, fallbackQueueStalled: false), 300)
        // Unreachable stalled fallback queue schedules bounded single-slot rotation rechecks (5m -> 10m -> 20m)
        // or a <=300s safety check while a cancelled transfer is still exiting wcd; nil only if no rotation is pending.
        XCTAssertNil(WatchTransportPolicy.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: full, peerAvailable: true, isReachable: false, fallbackQueueStalled: true))
        XCTAssertEqual(WatchTransportPolicy.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: full, peerAvailable: true, isReachable: false, fallbackQueueStalled: true,
            fallbackRotationDelay: 600), 600)
        XCTAssertEqual(WatchTransportPolicy.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: full, peerAvailable: true, isReachable: false, fallbackQueueStalled: true,
            fallbackRotationDelay: nil, hasCancellingFallback: true), 300)
        XCTAssertEqual(WatchTransportPolicy.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: full, peerAvailable: true, isReachable: false, fallbackQueueStalled: true,
            fallbackRotationDelay: 120, hasCancellingFallback: true), 120)
        XCTAssertNil(WatchTransportPolicy.fileBacklogRecheckDelay(
            hasActionableAudio: false, hasAdmittedAudio: false,
            outstandingFileCount: full, peerAvailable: false, isReachable: false, fallbackQueueStalled: false))
        XCTAssertEqual(WatchTransportPolicy.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: full, peerAvailable: false, isReachable: false, fallbackQueueStalled: false), 300)
        XCTAssertNil(WatchTransportPolicy.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: false,
            outstandingFileCount: 0, peerAvailable: true, isReachable: false, fallbackQueueStalled: false))
    }

    func testMissingReconciliationResponseWaitsForTheRoundAndSubmissionGrace() {
        let timing = WatchTransportPolicy.reconciliationTiming()
        XCTAssertEqual(timing, .init(roundInterval: 300, graceInterval: 300))
        XCTAssertFalse(timing.isDue(now: 299, lastRoundAt: 0, oldestSubmissionAt: nil))
        XCTAssertTrue(timing.isDue(now: 300, lastRoundAt: 0, oldestSubmissionAt: nil))
        XCTAssertFalse(timing.isDue(now: 300, lastRoundAt: 0, oldestSubmissionAt: 30))
        XCTAssertTrue(timing.isDue(now: 330, lastRoundAt: 0, oldestSubmissionAt: 30))
    }

    func testWatchTransportPolicyReservesWiFiAndCoalescesUnattendedControls() {
        // Wi-Fi bulk sync never wakes for <6 chunks or un-admitted battery-batched chunks, and never subtracts zombie BLE slots.
        XCTAssertFalse(WatchTransportPolicy.shouldTriggerLocalBulkSync(hasAdmittedAudio: true, pendingChunkCount: 0, phonePendingReceiptCount: 0))
        XCTAssertFalse(WatchTransportPolicy.shouldTriggerLocalBulkSync(hasAdmittedAudio: true, pendingChunkCount: 5, phonePendingReceiptCount: 31))
        XCTAssertFalse(WatchTransportPolicy.shouldTriggerLocalBulkSync(hasAdmittedAudio: false, pendingChunkCount: 6, phonePendingReceiptCount: 0))
        XCTAssertTrue(WatchTransportPolicy.shouldTriggerLocalBulkSync(hasAdmittedAudio: true, pendingChunkCount: 6, phonePendingReceiptCount: 0))
        XCTAssertTrue(WatchTransportPolicy.shouldTriggerLocalBulkSync(hasAdmittedAudio: false, pendingChunkCount: 0, phonePendingReceiptCount: 32, hasLocalPendingReceipts: true))
        XCTAssertFalse(WatchTransportPolicy.shouldTriggerLocalBulkSync(hasAdmittedAudio: false, pendingChunkCount: 0, phonePendingReceiptCount: 32, hasLocalPendingReceipts: false))
        // Invalid localSync sources never starve AudioBlock/fallback by repeatedly triggering Wi-Fi.
        XCTAssertFalse(WatchTransportPolicy.shouldTriggerLocalBulkSync(
            hasAdmittedAudio: true, pendingChunkCount: 6, invalidLocalSyncChunkCount: 6, phonePendingReceiptCount: 0
        ))

        // Reconciliation & control pacing have zero UI-visibility dependency.
        XCTAssertEqual(WatchTransportPolicy.reconciliationTiming(), .init(roundInterval: 300, graceInterval: 300))
        XCTAssertFalse(WatchTransportPolicy.shouldAllowInteractiveControl(phonePendingReceiptCount: 0, isReachable: false))
        XCTAssertFalse(WatchTransportPolicy.shouldAllowInteractiveControl(phonePendingReceiptCount: 4, isReachable: true))
        XCTAssertTrue(WatchTransportPolicy.shouldAllowInteractiveControl(phonePendingReceiptCount: 6, isReachable: true))
        XCTAssertTrue(WatchTransportPolicy.shouldAllowInteractiveControl(phonePendingReceiptCount: 0, isReachable: true, explicitReplay: true))
        XCTAssertFalse(WatchTransportPolicy.shouldAllowInteractiveControl(phonePendingReceiptCount: 12, isReachable: false, explicitReplay: true))

        // Backlog with admitted audio refreshes stale/missing phone status passively to discover fresh LocalSync URLs.
        XCTAssertFalse(WatchTransportPolicy.shouldRefreshPeerStatusForBacklog(
            hasAdmittedAudio: false, pendingChunkCount: 6, phoneStatusAge: nil, hasLocalSync: false, isReachable: true
        ))
        XCTAssertTrue(WatchTransportPolicy.shouldRefreshPeerStatusForBacklog(
            hasAdmittedAudio: true, pendingChunkCount: 1, phoneStatusAge: nil, hasLocalSync: false, isReachable: true
        ))
        XCTAssertFalse(WatchTransportPolicy.shouldRefreshPeerStatusForBacklog(
            hasAdmittedAudio: true, pendingChunkCount: 1, phoneStatusAge: nil, hasLocalSync: false, isReachable: false
        ))
        XCTAssertFalse(WatchTransportPolicy.shouldRefreshPeerStatusForBacklog(
            hasAdmittedAudio: true, pendingChunkCount: 5, phoneStatusAge: 600, hasLocalSync: false, isReachable: true
        ))
        XCTAssertFalse(WatchTransportPolicy.shouldRefreshPeerStatusForBacklog(
            hasAdmittedAudio: true, pendingChunkCount: 10, phoneStatusAge: 60, hasLocalSync: false, isReachable: true
        ))
        XCTAssertTrue(WatchTransportPolicy.shouldRefreshPeerStatusForBacklog(
            hasAdmittedAudio: true, pendingChunkCount: 10, phoneStatusAge: 120, hasLocalSync: false, isReachable: true
        ))
        XCTAssertFalse(WatchTransportPolicy.shouldRefreshPeerStatusForBacklog(
            hasAdmittedAudio: true, pendingChunkCount: 10, phoneStatusAge: 150, hasLocalSync: true, isReachable: true
        ))
        XCTAssertTrue(WatchTransportPolicy.shouldRefreshPeerStatusForBacklog(
            hasAdmittedAudio: true, pendingChunkCount: 10, phoneStatusAge: 180, hasLocalSync: true, isReachable: true
        ))

        // Matured receipt batches confirm interactively when reachable (outside connectivity grants).
        XCTAssertTrue(WatchTransportPolicy.shouldAllowInteractiveReceiptBatch(connectivityGrant: false, isReachable: true))
        XCTAssertFalse(WatchTransportPolicy.shouldAllowInteractiveReceiptBatch(connectivityGrant: false, isReachable: false))
        XCTAssertFalse(WatchTransportPolicy.shouldAllowInteractiveReceiptBatch(connectivityGrant: true, isReachable: true))

        // Battery recording coalesces receiptApplied up to 5 items / 300s, flushing immediately when charging or stopped.
        XCTAssertTrue(WatchTransportPolicy.shouldDeferReceiptAppliedBatch(
            connectivityGrant: false, isChargingOrFull: false, isRecording: true, itemCount: 4, oldestAge: 299
        ))
        XCTAssertFalse(WatchTransportPolicy.shouldDeferReceiptAppliedBatch(
            connectivityGrant: false, isChargingOrFull: false, isRecording: true, itemCount: 5, oldestAge: 10
        ))
        XCTAssertFalse(WatchTransportPolicy.shouldDeferReceiptAppliedBatch(
            connectivityGrant: false, isChargingOrFull: false, isRecording: true, itemCount: 1, oldestAge: 300
        ))
        XCTAssertFalse(WatchTransportPolicy.shouldDeferReceiptAppliedBatch(
            connectivityGrant: false, isChargingOrFull: true, isRecording: true, itemCount: 1, oldestAge: 1
        ))
        XCTAssertFalse(WatchTransportPolicy.shouldDeferReceiptAppliedBatch(
            connectivityGrant: false, isChargingOrFull: false, isRecording: false, itemCount: 1, oldestAge: 1
        ))
    }

    func testWatchSynchronizationStateReflectsUnboundReceiverAndStalledBLEQueueHonestly() {
        // Unbound Watch with pending chunks surfaces waiting for iPhone library link rather than caughtUp/retained.
        XCTAssertEqual(WatchSynchronizationState.resolve(
            linkActivated: true, peerAvailable: true,
            hasBoundReceiver: false, pendingChunkCount: 12, queuedFileCount: 0,
            hasActiveDirectTransfer: false, hasStalledBackgroundFiles: false,
            hasSyncFailureOrRetryableTransport: false, hasAudioBatchRetryDelay: false,
            hasActionableAudio: false
        ), .awaitingReceiverIdentity)

        // Fresh unbound Watch with no pending chunks remains caughtUp.
        XCTAssertEqual(WatchSynchronizationState.resolve(
            linkActivated: true, peerAvailable: true,
            hasBoundReceiver: false, pendingChunkCount: 0, queuedFileCount: 0,
            hasActiveDirectTransfer: false, hasStalledBackgroundFiles: false,
            hasSyncFailureOrRetryableTransport: false, hasAudioBatchRetryDelay: false,
            hasActionableAudio: false
        ), .caughtUp)

        // Active BLE queue without long stall reports transferring.
        XCTAssertEqual(WatchSynchronizationState.resolve(
            linkActivated: true, peerAvailable: true,
            hasBoundReceiver: true, pendingChunkCount: 12, queuedFileCount: 4,
            hasActiveDirectTransfer: false, hasStalledBackgroundFiles: false,
            hasSyncFailureOrRetryableTransport: false, hasAudioBatchRetryDelay: false,
            hasActionableAudio: true
        ), .transferring)

        // Long-stalled BLE queue with no direct transfer honestly reports waitingForTransfer.
        XCTAssertEqual(WatchSynchronizationState.resolve(
            linkActivated: true, peerAvailable: true,
            hasBoundReceiver: true, pendingChunkCount: 196, queuedFileCount: 5,
            hasActiveDirectTransfer: false, hasStalledBackgroundFiles: true,
            hasSyncFailureOrRetryableTransport: false, hasAudioBatchRetryDelay: false,
            hasActionableAudio: true
        ), .waitingForTransfer)

        // Active local Wi-Fi or AudioBlock transfer overrides stalled BLE queue to report transferring.
        XCTAssertEqual(WatchSynchronizationState.resolve(
            linkActivated: true, peerAvailable: true,
            hasBoundReceiver: true, pendingChunkCount: 196, queuedFileCount: 6,
            hasActiveDirectTransfer: true, hasStalledBackgroundFiles: true,
            hasSyncFailureOrRetryableTransport: false, hasAudioBatchRetryDelay: false,
            hasActionableAudio: true
        ), .transferring)
    }

    func testProtectionRepairRunsOnceWithMarkerAndRespectsCancellation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-watch-protection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let activeDir = root.appendingPathComponent("Active", isDirectory: true)
        let nestedDir = activeDir.appendingPathComponent("CaptureReady/chunk-1", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: nestedDir.appendingPathComponent("audio"))

        let markerURL = WatchComposition.protectionRepairMarkerURL(in: activeDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
        XCTAssertEqual(WatchComposition.repairProtectionTreeIfNeeded(at: activeDir), .repaired)
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
        XCTAssertEqual(
            WatchComposition.repairProtectionTreeIfNeeded(at: activeDir),
            .alreadyRepaired,
            "Once repaired and marked, subsequent launches must skip recursive directory traversal."
        )

        // Unreadable child directory must return .incomplete without writing a permanent marker.
        let blockedDir = root.appendingPathComponent("Blocked", isDirectory: true)
        let lockedSubdir = blockedDir.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedSubdir, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: lockedSubdir.appendingPathComponent("audio"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedSubdir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedSubdir.path) }
        XCTAssertEqual(WatchComposition.repairProtectionTreeIfNeeded(at: blockedDir), .incomplete)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: WatchComposition.protectionRepairMarkerURL(in: blockedDir).path),
            "Transient directory/permission errors must not lock the tree behind a permanent completion marker."
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedSubdir.path)
        XCTAssertEqual(WatchComposition.repairProtectionTreeIfNeeded(at: blockedDir), .repaired)
        XCTAssertTrue(FileManager.default.fileExists(atPath: WatchComposition.protectionRepairMarkerURL(in: blockedDir).path))

        let cancelledDir = root.appendingPathComponent("Cancelled", isDirectory: true)
        try FileManager.default.createDirectory(at: cancelledDir, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: cancelledDir.appendingPathComponent("file"))
        let cancelledResult = await Task.detached { () -> WatchComposition.ProtectionRepairOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return WatchComposition.repairProtectionTreeIfNeeded(at: cancelledDir)
        }.value
        XCTAssertEqual(cancelledResult, .incomplete)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: WatchComposition.protectionRepairMarkerURL(in: cancelledDir).path),
            "Cancelled repair must not write the completion marker."
        )
    }

    func testForegroundMaintenanceSkipsColdConnectivityGrantCancelsAndMemoizesCompletion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-watch-maintenance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try RecordingStore(rootURL: root)
        let controls = try ControlInbox(directory: root.appendingPathComponent("ControlInbox", isDirectory: true))
        let transport = try WatchConnectivityTransport(
            preserveFile: { _, _ in throw ReliabilityTestError.unexpectedConnectivity },
            preserveControl: { try controls.preserve($0) },
            event: { _ in }
        )
        let audioSession = WatchAudioSession()
        defer { audioSession.close() }

        let probe = MaintenanceProbe()
        let runtime = WatchRuntime(
            store: store,
            encoderDirectory: root.appendingPathComponent("Encoding", isDirectory: true),
            sourceDeviceID: UUID(),
            sourceBuild: "watch-reliability-test",
            controls: controls,
            transport: transport,
            audioSession: audioSession,
            foregroundMaintenance: {
                probe.runUntilCancelledOrReleased()
            }
        )
        runtime.configureSimulatorTestCapture()
        runtime.setPresentationActive(false)

        XCTAssertEqual(probe.starts, 0, "Cold WatchRuntime init must never start recursive maintenance.")

        runtime.beginConnectivityGrant()
        _ = await runtime.drainBackgroundConnectivity()
        runtime.endConnectivityGrant()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(probe.starts, 0, "WatchConnectivity background grant must never run foreground maintenance.")

        await runtime.bootstrap()
        XCTAssertTrue(runtime.ready, runtime.failure ?? "Bootstrap failed.")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(probe.starts, 0, "Background bootstrap (presentationActive=false) must not run foreground maintenance.")

        runtime.setPresentationActive(true)
        await runtime.foreground()

        let startDeadline = ContinuousClock.now + .seconds(2)
        while probe.starts == 0 {
            guard ContinuousClock.now < startDeadline else {
                XCTFail("Foreground transition after ready bootstrap must start deferred maintenance.")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(probe.starts, 1)

        runtime.cancelForegroundMaintenance()
        let cancelDeadline = ContinuousClock.now + .seconds(2)
        while !probe.sawCancellation {
            guard ContinuousClock.now < cancelDeadline else {
                XCTFail("Entering background must cancel in-flight foreground maintenance.")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(probe.sawCancellation)

        // After cancellation, a subsequent wrist raise retries and, once completed, memoizes completion in-process.
        probe.allowImmediateCompletion()
        await runtime.foreground()
        let secondDeadline = ContinuousClock.now + .seconds(2)
        while probe.completions == 0 {
            guard ContinuousClock.now < secondDeadline else {
                XCTFail("Cancelled maintenance must retry and complete on next foreground.")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(probe.starts, 2)
        try await Task.sleep(for: .milliseconds(50))

        // Further foreground transitions must not spawn additional detached maintenance tasks.
        runtime.setPresentationActive(false)
        runtime.setPresentationActive(true)
        await runtime.foreground()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(probe.starts, 2, "Completed foreground maintenance must not spawn again in the same process.")
    }

    func testWarmConnectivityGrantPartialDrainUpdatesPendingCountAndBytesTogether() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-watch-grant-bytes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let store = try RecordingStore(rootURL: root)
        let audioURL = root.appendingPathComponent("sample.pcm")
        let audioData = Data(repeating: 0x2A, count: 4096)
        try audioData.write(to: audioURL)
        let audioHash = try ContentHash.sha256(fileAt: audioURL)
        let sessionID = UUID()
        let epochID = UUID()
        let sourceDeviceID = UUID()
        let receiverDeviceID = UUID()
        let libraryID = UUID()
        try await store.bindReceiver(deviceID: receiverDeviceID, libraryInstanceID: libraryID)

        var envelopes: [ManifestEnvelope] = []
        for sequence in 0..<2 {
            let envelope = try ManifestEnvelope(manifest: ChunkManifest(
                sessionID: sessionID,
                epochID: epochID,
                sourceDeviceID: sourceDeviceID,
                sourceBuild: "watch-reliability-test",
                sequence: Int64(sequence),
                frames: FrameRange(start: Int64(sequence) * 160, count: 160),
                timebaseHz: 16_000,
                wallClockAnchor: Date(timeIntervalSince1970: 1_762_070_400),
                timezoneOffset: 0,
                codec: .pcmInt16,
                sampleRate: 16_000,
                channels: 1,
                decodedFrameCount: 160,
                byteCount: Int64(audioData.count),
                audioSHA256: audioHash,
                sourceKind: .fixture
            ))
            _ = try await store.sealChunk(audioAt: audioURL, envelope: envelope)
            envelopes.append(envelope)
        }

        let controls = try ControlInbox(directory: root.appendingPathComponent("ControlInbox", isDirectory: true))
        let transport = try WatchConnectivityTransport(
            preserveFile: { _, _ in throw ReliabilityTestError.unexpectedConnectivity },
            preserveControl: { try controls.preserve($0) },
            event: { _ in }
        )
        let audioSession = WatchAudioSession()
        defer { audioSession.close() }
        let runtime = WatchRuntime(
            store: store,
            encoderDirectory: root.appendingPathComponent("Encoding", isDirectory: true),
            sourceDeviceID: sourceDeviceID,
            sourceBuild: "watch-reliability-test",
            controls: controls,
            transport: transport,
            audioSession: audioSession
        )
        runtime.configureSimulatorTestCapture()
        await runtime.bootstrap()
        XCTAssertTrue(runtime.ready, runtime.failure ?? "Bootstrap failed.")
        // Let bootstrap's initial async reconciliation pass finish before entering a warm grant.
        try await Task.sleep(for: .milliseconds(100))

        let beforeSnapshot = try await runtime.statusSnapshot()
        guard case .watch(let beforePayload) = beforeSnapshot.payload else {
            XCTFail("Expected watch status payload")
            return
        }
        XCTAssertEqual(beforePayload.pendingChunkCount, 2)
        XCTAssertEqual(beforePayload.pendingBytes, Int64(audioData.count * 2))

        // Acknowledge one of the two chunks, then run a warm background connectivityGrant reconcile.
        let receipt = try Receipt(
            receiverDeviceID: receiverDeviceID,
            libraryInstanceID: libraryID,
            chunkID: envelopes[0].manifest.chunkID,
            audioSHA256: audioHash,
            manifestSHA256: envelopes[0].manifestSHA256
        )
        _ = try await store.applyReceipt(receipt)

        runtime.beginConnectivityGrant()
        _ = await runtime.drainBackgroundConnectivity()
        let duringGrant = try await runtime.statusSnapshot()
        runtime.endConnectivityGrant()

        guard case .watch(let afterPayload) = duringGrant.payload else {
            XCTFail("Expected watch status payload")
            return
        }
        XCTAssertEqual(afterPayload.pendingChunkCount, 1)
        XCTAssertEqual(
            afterPayload.pendingBytes,
            Int64(audioData.count),
            "Warm connectivityGrant partial drain must update pendingBytes alongside pendingChunkCount."
        )
    }

    func testCoreLocationContinuityStateMachinePermissionsErrorsAndIdempotency() async throws {
        let backend = FakeLocationContinuityBackend()
        let session = WatchContinuitySession(backend: backend)
        var observedStatuses: [WatchContinuityStatus] = []
        session.onUpdate = { observedStatuses.append(session.status) }

        // Missing UIBackgroundModes location must fail closed without touching allowsBackgroundLocationUpdates.
        backend.supportsBackgroundLocation = false
        backend.authorizationStatus = .authorizedWhenInUse
        backend.isApplicationActive = true
        await session.ensureActive()
        XCTAssertEqual(session.status, .unavailable)
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(backend.startCount, 0)

        // Background ensureActive while notDetermined must never prompt.
        backend.supportsBackgroundLocation = true
        backend.authorizationStatus = .notDetermined
        backend.isApplicationActive = false
        await session.ensureActive()
        XCTAssertEqual(session.status, .inactive)
        XCTAssertEqual(backend.requestAuthCount, 0)

        // Foreground ensureActive prompts once; stop() during awaitingPermission clears the latch.
        backend.isApplicationActive = true
        await session.ensureActive()
        XCTAssertEqual(session.status, .awaitingPermission)
        XCTAssertEqual(backend.requestAuthCount, 1)
        await session.ensureActive()
        XCTAssertEqual(backend.requestAuthCount, 1, "Duplicate ensureActive must not re-prompt while awaiting permission.")

        await session.stop()
        XCTAssertEqual(session.status, .inactive)
        await session.ensureActive()
        XCTAssertEqual(session.status, .awaitingPermission)
        XCTAssertEqual(backend.requestAuthCount, 2, "stop() must reset prompt latch for subsequent recordings.")

        // Wrist-down dismissal without answering clears the latch when off-foreground.
        backend.isApplicationActive = false
        await session.ensureActive()
        XCTAssertEqual(session.status, .inactive)
        backend.isApplicationActive = true
        await session.ensureActive()
        XCTAssertEqual(session.status, .awaitingPermission)
        XCTAssertEqual(backend.requestAuthCount, 3)

        // Authorization callback arriving off-foreground (e.g. during alert dismissal or external Settings change)
        // must NOT create a silently dead off-foreground CLBackgroundActivitySession or falsely report .active.
        backend.isApplicationActive = false
        backend.authorizationStatus = .authorizedWhenInUse
        backend.onAuthorizationChange?(.authorizedWhenInUse)
        XCTAssertEqual(session.status, .inactive)
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(backend.startCount, 0)

        // Once foregrounded (scenePhase == .active -> foreground()), ensureActive() creates a genuinely live session.
        backend.isApplicationActive = true
        await session.ensureActive()
        XCTAssertEqual(session.status, .active)
        XCTAssertTrue(session.isActive)
        XCTAssertEqual(backend.startCount, 1)

        // Background ensureActive while already active must stay a no-op (never recreate CLBackgroundActivitySession).
        backend.isApplicationActive = false
        let stopsBeforeBackgroundEnsure = backend.stopCount
        await session.ensureActive()
        XCTAssertEqual(session.status, .active)
        XCTAssertEqual(backend.startCount, 1)
        XCTAssertEqual(backend.stopCount, stopsBeforeBackgroundEnsure)

        // Transient locationUnknown errors must keep continuity alive.
        backend.onLocationError?(CLError(.locationUnknown))
        XCTAssertEqual(session.status, .active)
        XCTAssertTrue(session.isActive)

        // CLBackgroundActivitySession diagnostic insufficientlyInUse must stop the dead session cleanly
        // so the next foreground return can re-arm a real session instead of permanently lying .active.
        backend.onSessionDiagnostic?(WatchLocationSessionDiagnostic(
            authorizationDenied: false,
            authorizationDeniedGlobally: false,
            authorizationRestricted: false,
            insufficientlyInUse: true
        ))
        XCTAssertEqual(session.status, .inactive)
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(backend.stopCount, stopsBeforeBackgroundEnsure + 1)

        // Re-arm in foreground, then verify global location denial diagnostic degrades cleanly to .unavailable.
        backend.isApplicationActive = true
        await session.ensureActive()
        XCTAssertEqual(session.status, .active)
        XCTAssertEqual(backend.startCount, 2)

        backend.onSessionDiagnostic?(WatchLocationSessionDiagnostic(
            authorizationDenied: false,
            authorizationDeniedGlobally: true,
            authorizationRestricted: false,
            insufficientlyInUse: false
        ))
        XCTAssertEqual(session.status, .unavailable)
        XCTAssertFalse(session.isActive)

        // Runtime CLError.denied stops background location cleanly and degrades to audio-only.
        backend.isApplicationActive = true
        await session.ensureActive()
        XCTAssertEqual(session.status, .active)
        XCTAssertEqual(backend.startCount, 3)

        backend.authorizationStatus = .denied
        backend.onLocationError?(CLError(.denied))
        XCTAssertEqual(session.status, .unavailable)
        XCTAssertFalse(session.isActive)

        // Returning to foreground after re-enabling permission re-activates cleanly and captures coarse region anchors.
        backend.authorizationStatus = .authorizedWhenInUse
        backend.isApplicationActive = true
        await session.ensureActive()
        XCTAssertEqual(session.status, .active)
        XCTAssertEqual(backend.startCount, 4)
        XCTAssertNil(session.latestLocationAnchor)

        let anchor = WatchCoarseLocationAnchor(
            latitude: 31.2304,
            longitude: 121.4737,
            horizontalAccuracy: 1500,
            timestamp: Date(timeIntervalSince1970: 1_766_000_000)
        )
        backend.onLocationAnchor?(anchor)
        XCTAssertEqual(session.latestLocationAnchor, anchor)

        await session.stop()
        XCTAssertEqual(session.status, .inactive)
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.latestLocationAnchor)
        XCTAssertFalse(observedStatuses.isEmpty)
    }

    func testContinuityLifecycleToggleAndPreflightFailureGuard() async throws {
        // 1. Preflight refusal must never start continuity or prompt for location even when opted in.
        let lowSpaceBackend = FakeLocationContinuityBackend()
        let lowSpaceSession = WatchContinuitySession(backend: lowSpaceBackend)
        let lowSpaceFixture = try await makeFixture(
            capacityReader: CaptureCapacityReader { _ in 1 },
            continuitySession: lowSpaceSession
        )
        await lowSpaceFixture.runtime.setContinuityEnabled(true)
        do {
            try await lowSpaceFixture.runtime.start()
            XCTFail("Expected preflight capacity failure.")
        } catch CaptureCapacityError.insufficient {}
        XCTAssertEqual(lowSpaceBackend.startCount, 0)
        XCTAssertEqual(lowSpaceBackend.requestAuthCount, 0)
        XCTAssertFalse(lowSpaceFixture.runtime.continuityActive)

        // 2. Clean install defaults continuityEnabled to false (audio-only, zero location prompt),
        //    supports opting in while recording, captures coarse location anchors, and persists across relaunch.
        let backend = FakeLocationContinuityBackend()
        let session = WatchContinuitySession(backend: backend)
        let fixture = try await makeFixture(continuitySession: session)
        let runtime = fixture.runtime
        XCTAssertFalse(runtime.continuityEnabled)

        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        XCTAssertFalse(runtime.continuityActive)
        XCTAssertEqual(runtime.continuityStatus, .inactive)
        XCTAssertEqual(backend.startCount, 0)
        XCTAssertEqual(backend.requestAuthCount, 0)

        // Opting in while recording activates coarse location continuity immediately.
        await runtime.setContinuityEnabled(true)
        XCTAssertTrue(runtime.continuityEnabled)
        XCTAssertEqual(runtime.continuityStatus, .active)
        XCTAssertTrue(runtime.continuityActive)
        XCTAssertEqual(backend.startCount, 1)

        let anchor = WatchCoarseLocationAnchor(
            latitude: 31.2304,
            longitude: 121.4737,
            horizontalAccuracy: 1500,
            timestamp: Date(timeIntervalSince1970: 1_766_000_000)
        )
        backend.onLocationAnchor?(anchor)
        XCTAssertEqual(runtime.latestLocationAnchor, anchor)

        // Reloading runtime from the same rootURL must preserve opted-in continuityEnabled == true.
        let reloadedControls = try ControlInbox(directory: fixture.rootURL.appendingPathComponent("ControlInbox", isDirectory: true))
        let reloadedTransport = try WatchConnectivityTransport(
            preserveFile: { _, _ in throw ReliabilityTestError.unexpectedConnectivity },
            preserveControl: { try reloadedControls.preserve($0) }, event: { _ in })
        let reloadedBackend = FakeLocationContinuityBackend()
        let reloadedRuntime = WatchRuntime(
            store: fixture.store,
            encoderDirectory: fixture.rootURL.appendingPathComponent("Encoding", isDirectory: true),
            sourceDeviceID: UUID(),
            sourceBuild: "watch-reliability-test",
            controls: reloadedControls,
            transport: reloadedTransport,
            continuitySession: WatchContinuitySession(backend: reloadedBackend)
        )
        XCTAssertTrue(reloadedRuntime.continuityEnabled)

        // Disabling while recording stops continuity and clears the coarse anchor.
        await runtime.setContinuityEnabled(false)
        XCTAssertFalse(runtime.continuityEnabled)
        XCTAssertFalse(runtime.continuityActive)
        XCTAssertEqual(runtime.continuityStatus, .inactive)
        XCTAssertNil(runtime.latestLocationAnchor)
        XCTAssertEqual(backend.stopCount, 1)

        // Re-enabling while recording immediately re-activates continuity.
        await runtime.setContinuityEnabled(true)
        XCTAssertTrue(runtime.continuityEnabled)
        XCTAssertTrue(runtime.continuityActive)
        XCTAssertEqual(backend.startCount, 2)

        try await runtime.stop()
        XCTAssertFalse(runtime.continuityActive)
        XCTAssertEqual(runtime.continuityStatus, .inactive)
        XCTAssertNil(runtime.latestLocationAnchor)
        XCTAssertGreaterThanOrEqual(backend.stopCount, 2)
    }

    func testInterruptionHoldTimeoutAndLowBatteryCutoffReleaseContinuity() async throws {
        // Part A: Interruption hold timeout releases continuity and suppresses stale background resume until foreground.
        let backend = FakeLocationContinuityBackend()
        let session = WatchContinuitySession(backend: backend)
        let fixture = try await makeFixture(
            continuitySession: session,
            interruptionHoldTimeout: .milliseconds(250),
            isBatteryLowForContinuity: { false }
        )
        let runtime = fixture.runtime
        await runtime.setContinuityEnabled(true)
        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        XCTAssertTrue(runtime.continuityActive)

        runtime.setPresentationActive(false)
        backend.isApplicationActive = false
        fixture.audioSession.microphoneGate.interruptionBegan()
        await runtime.handleAudioEvent(.interruptionBegan)
        XCTAssertEqual(runtime.captureState.activity, .interrupted)
        XCTAssertTrue(runtime.continuityActive, "Continuity must remain active during bounded interruption window.")

        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(runtime.continuityActive, "Continuity must stop once interruption hold timeout expires.")
        XCTAssertEqual(runtime.captureState.activity, .interrupted)
        XCTAssertNotNil(runtime.failure)

        // Late background interruptionEnded after cutoff must not auto-restart until foreground.
        fixture.audioSession.microphoneGate.interruptionEnded(shouldResume: false)
        await runtime.handleAudioEvent(.interruptionEnded(shouldResume: false))
        XCTAssertEqual(runtime.captureState.activity, .interrupted)
        XCTAssertFalse(runtime.continuityActive)

        // Returning to foreground clears timeout expiry, restores continuity, and resumes capture.
        runtime.setPresentationActive(true)
        backend.isApplicationActive = true
        await runtime.foreground()
        try await waitForSamples(runtime, store: fixture.store)
        XCTAssertTrue(runtime.continuityActive)

        // Part B: Toggling continuity off then on while .interrupted must re-arm the bounded hold timeout,
        // and cancelling/re-arming across consecutive interruptions must not orphan the newer hold task.
        fixture.audioSession.microphoneGate.interruptionBegan()
        await runtime.handleAudioEvent(.interruptionBegan)
        XCTAssertEqual(runtime.captureState.activity, .interrupted)
        await runtime.setContinuityEnabled(false)
        XCTAssertFalse(runtime.continuityActive)
        await runtime.setContinuityEnabled(true)
        XCTAssertTrue(runtime.continuityActive)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(runtime.continuityActive, "Re-enabling continuity while interrupted must still obey the hold timeout.")
        try await runtime.stop()

        // Part C: Low battery during background interruption cuts off continuity immediately,
        // AND opening MoMo Agent in foreground still resumes audio-only without flashing CoreLocation.
        var batteryLow = false
        let lowBatteryBackend = FakeLocationContinuityBackend()
        let lowBatterySession = WatchContinuitySession(backend: lowBatteryBackend)
        let lowBatteryFixture = try await makeFixture(
            continuitySession: lowBatterySession,
            interruptionHoldTimeout: .seconds(60),
            isBatteryLowForContinuity: { batteryLow }
        )
        let lowBatteryRuntime = lowBatteryFixture.runtime
        await lowBatteryRuntime.setContinuityEnabled(true)
        try await lowBatteryRuntime.start()
        try await waitForSamples(lowBatteryRuntime, store: lowBatteryFixture.store)
        XCTAssertTrue(lowBatteryRuntime.continuityActive)
        let startsBeforeLowBattery = lowBatteryBackend.startCount

        batteryLow = true
        lowBatteryRuntime.setPresentationActive(false)
        lowBatteryBackend.isApplicationActive = false
        lowBatteryFixture.audioSession.microphoneGate.interruptionBegan()
        await lowBatteryRuntime.handleAudioEvent(.interruptionBegan)
        XCTAssertEqual(lowBatteryRuntime.captureState.activity, .interrupted)
        XCTAssertFalse(lowBatteryRuntime.continuityActive, "Low battery during background interruption must release continuity immediately.")

        // User obeys the prompt and opens MoMo Agent while battery is still low: audio MUST resume cleanly without starting CoreLocation.
        lowBatteryRuntime.setPresentationActive(true)
        lowBatteryBackend.isApplicationActive = true
        lowBatteryFixture.audioSession.microphoneGate.interruptionEnded(shouldResume: false)
        await lowBatteryRuntime.foreground()
        try await waitForSamples(lowBatteryRuntime, store: lowBatteryFixture.store)
        XCTAssertEqual(lowBatteryRuntime.captureState.activity, .recording)
        XCTAssertFalse(lowBatteryRuntime.continuityActive)
        XCTAssertEqual(lowBatteryBackend.startCount, startsBeforeLowBattery, "Foreground resume at low battery must not flash CoreLocation.")

        // Part D: Audio-only mode (continuityEnabled == false) must not be blocked by low-battery continuity cutoff.
        await lowBatteryRuntime.setContinuityEnabled(false)
        lowBatteryRuntime.setPresentationActive(false)
        lowBatteryFixture.audioSession.microphoneGate.interruptionBegan()
        await lowBatteryRuntime.handleAudioEvent(.interruptionBegan)
        XCTAssertEqual(lowBatteryRuntime.captureState.activity, .interrupted)
        lowBatteryFixture.audioSession.microphoneGate.interruptionEnded(shouldResume: false)
        await lowBatteryRuntime.handleAudioEvent(.interruptionEnded(shouldResume: false))
        let resumeDeadline = ContinuousClock.now + .seconds(5)
        while lowBatteryRuntime.captureState.activity != .recording, ContinuousClock.now < resumeDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(lowBatteryRuntime.captureState.activity, .recording)
        lowBatteryRuntime.setPresentationActive(true)
        try await waitForSamples(lowBatteryRuntime, store: lowBatteryFixture.store)
        XCTAssertEqual(lowBatteryRuntime.captureState.activity, .recording)
        XCTAssertFalse(lowBatteryRuntime.continuityActive)
        try await lowBatteryRuntime.stop()
    }

    private func makeFixture(
        capacityReader: CaptureCapacityReader = .live,
        continuitySession: (any WatchContinuityManaging)? = nil,
        interruptionHoldTimeout: Duration = .seconds(3_600),
        isBatteryLowForContinuity: (@MainActor () -> Bool)? = nil
    ) async throws -> ReliabilityFixture {
        var root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        for component in ["MoMoAgentSimulatorTests", UUID().uuidString] {
            root.appendPathComponent(component, isDirectory: true)
            if FileManager.default.fileExists(atPath: root.path) {
                let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { throw ReliabilityTestError.invalidDirectory }
            } else { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
        }
        let store = try RecordingStore(rootURL: root)
        let controls = try ControlInbox(directory: root.appendingPathComponent("ControlInbox", isDirectory: true))
        let transport = try WatchConnectivityTransport(
            preserveFile: { _, _ in throw ReliabilityTestError.unexpectedConnectivity },
            preserveControl: { try controls.preserve($0) }, event: { _ in })
        let audioSession = WatchAudioSession()
        let runtime = WatchRuntime(store: store, encoderDirectory: root.appendingPathComponent("Encoding", isDirectory: true),
            sourceDeviceID: UUID(), sourceBuild: "watch-reliability-test", controls: controls, transport: transport,
            capacityReader: capacityReader, audioSession: audioSession,
            continuitySession: continuitySession,
            interruptionHoldTimeout: interruptionHoldTimeout,
            isBatteryLowForContinuity: isBatteryLowForContinuity)
        runtime.configureSimulatorTestCapture()
        let fixture = ReliabilityFixture(runtime: runtime, store: store, audioSession: audioSession, rootURL: root)
        addTeardownBlock { @MainActor in
            var firstError: (any Error)?
            do { try self.execute("DROP TRIGGER IF EXISTS reliability_reject_diagnostic", root: fixture.rootURL) }
            catch { firstError = error }
            do { if runtime.sessionID != nil { try await runtime.stop() } }
            catch { if firstError == nil { firstError = error } }
            do { try await audioSession.deactivate() }
            catch { if firstError == nil { firstError = error } }
            audioSession.close()
            if let firstError { throw firstError }
        }
        await runtime.bootstrap()
        XCTAssertTrue(runtime.ready, runtime.failure ?? "Bootstrap failed.")
        XCTAssertNil(runtime.sessionID)
        return fixture
    }

    private func waitForSamples(_ runtime: WatchRuntime, store: RecordingStore) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            if runtime.captureState.activity == .failed || runtime.captureState.activity == .interrupted {
                XCTFail(runtime.failure ?? "Native capture stopped before one second of samples.")
                throw ReliabilityTestError.captureStopped
            }
            let diagnostics = try await store.captureDiagnostics()
            if runtime.captureState.capturedFrames >= 16_000,
               diagnostics.contains(where: { $0.code == .firstSamples && $0.epochID == runtime.epochID }) {
                XCTAssertEqual(runtime.captureState.activity, .recording)
                XCTAssertNotNil(runtime.captureState.lastSampleUptime)
                return
            }
            guard ContinuousClock.now < deadline else { throw ReliabilityTestError.timedOut("one second of native samples") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func epochEndings(_ events: [ControlMessage]) -> [CaptureEpochEnded] {
        events.compactMap { if case .epochEnded(let event) = $0 { event } else { nil } }
    }

    private func validateAudio(_ chunks: [RecordedChunk], endings: [CaptureEpochEnded]) throws {
        XCTAssertFalse(chunks.isEmpty)
        for (epoch, group) in Dictionary(grouping: chunks, by: { $0.envelope.manifest.epochID }) {
            var through: Int64 = 0
            for chunk in group.sorted(by: { $0.envelope.manifest.frames.start < $1.envelope.manifest.frames.start }) {
                let manifest = chunk.envelope.manifest
                XCTAssertEqual(chunk.state, .ready)
                XCTAssertEqual(manifest.sourceKind, .fixture)
                XCTAssertEqual(manifest.codec, .aac)
                XCTAssertEqual(manifest.sampleRate, 16_000)
                XCTAssertEqual(manifest.frames.start, through)
                XCTAssertGreaterThan(manifest.frames.count, 0)
                XCTAssertEqual(try ContentHash.sha256(fileAt: chunk.audioURL), manifest.audioSHA256)
                let audio = try AVAudioFile(forReading: chunk.audioURL)
                XCTAssertEqual(audio.length, manifest.decodedFrameCount + manifest.primingFrames + manifest.paddingFrames)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4_096))
                while audio.framePosition < audio.length {
                    try audio.read(into: buffer, frameCount: AVAudioFrameCount(min(4_096, audio.length - audio.framePosition)))
                    guard buffer.frameLength > 0 else { throw ReliabilityTestError.incompleteAudio }
                }
                through = manifest.frames.end
            }
            XCTAssertEqual(endings.first { $0.epochID == epoch }?.endFrame, through)
        }
    }

    private func execute(_ sql: String, root: URL) throws {
        var connection: OpaquePointer?
        let status = sqlite3_open_v2(root.appendingPathComponent("recording.sqlite").path, &connection,
                                   SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let connection else {
            if let connection { sqlite3_close(connection) }
            throw ReliabilityTestError.sqlite(status)
        }
        defer { sqlite3_close(connection) }
        sqlite3_busy_timeout(connection, 5_000)
        let result = sqlite3_exec(connection, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw ReliabilityTestError.sqlite(result) }
    }

    func testUserPauseSealsEpochBlocksAutoResumeAndResumesSameSession() async throws {
        continueAfterFailure = false
        let fixture = try await makeFixture()
        let runtime = fixture.runtime
        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        let sessionID = try XCTUnwrap(runtime.sessionID)
        let firstEpoch = try XCTUnwrap(runtime.epochID)

        try await runtime.pause()
        XCTAssertEqual(runtime.sessionID, sessionID)
        XCTAssertEqual(runtime.captureState.intent, .paused)
        XCTAssertEqual(runtime.captureState.activity, .stopped)
        XCTAssertNil(runtime.epochID)
        XCTAssertEqual(runtime.inputLevel, 0)
        XCTAssertFalse(runtime.captureMeter.hasSignal)
        XCTAssertFalse(runtime.captureMeter.isVoiceActive)
        let persistedIntent = try await fixture.store.intent(sessionID: sessionID)
        XCTAssertEqual(persistedIntent, .paused)

        // Late system interruption/reset events and foregrounding must never undo an explicit user pause.
        let pausedState = runtime.captureState
        await runtime.handleAudioEvent(.interruptionEnded(shouldResume: true))
        await runtime.handleAudioEvent(.mediaServicesReset)
        await runtime.foreground()
        XCTAssertEqual(runtime.captureState, pausedState)
        XCTAssertNil(runtime.epochID)

        // Pausing an already-paused session must be rejected without mutating state.
        do {
            try await runtime.pause()
            XCTFail("Expected pause() while already paused to throw noActiveSession.")
        } catch WatchRuntimeError.noActiveSession {}

        // Resuming starts a new epoch in the same session and preserves all audio.
        try await runtime.resume()
        try await waitForSamples(runtime, store: fixture.store)
        XCTAssertEqual(runtime.sessionID, sessionID)
        let secondEpoch = try XCTUnwrap(runtime.epochID)
        XCTAssertNotEqual(secondEpoch, firstEpoch)
        XCTAssertEqual(runtime.captureState.intent, .recording)
        XCTAssertEqual(runtime.captureState.activity, .recording)

        try await runtime.stop()
        // Pausing after stop() must fail and must never resurrect a stopped session.
        do {
            try await runtime.pause()
            XCTFail("Expected pause() after stop() to throw noActiveSession.")
        } catch WatchRuntimeError.noActiveSession {}
        XCTAssertEqual(runtime.captureState.intent, .stopped)
        let stoppedIntent = try await fixture.store.intent(sessionID: sessionID)
        XCTAssertEqual(stoppedIntent, .stopped)

        let chunks = try await fixture.store.pendingChunks()
        XCTAssertTrue(chunks.contains { $0.envelope.manifest.epochID == firstEpoch })
        XCTAssertTrue(chunks.contains { $0.envelope.manifest.epochID == secondEpoch })
        let endings = epochEndings(try await fixture.store.pendingCaptureEvents())
        XCTAssertTrue(endings.contains { $0.epochID == firstEpoch && $0.reason == .paused })
        XCTAssertTrue(endings.contains { $0.epochID == secondEpoch && $0.reason == .stopped })
    }

    func testStopPreemptingPausePreservesStoppedIntentAndSealsEpoch() async throws {
        continueAfterFailure = false
        let fixture = try await makeFixture()
        let runtime = fixture.runtime
        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        let sessionID = try XCTUnwrap(runtime.sessionID)
        let activeEpoch = try XCTUnwrap(runtime.epochID)

        // Start pause() and yield so it enters finalization and suspends before completing.
        let pauseTask = Task { @MainActor in
            try await runtime.pause()
        }
        await Task.yield()
        XCTAssertTrue(runtime.isFinalizingCapture, "pause() must hold finalizing across awaits before stop() preempts it.")

        // Preempt pause() with stop() while finalizing is still true; stop() must wait for finalization
        // to complete and seal the epoch as .stopped before returning (not return early).
        try await runtime.stop()
        XCTAssertEqual(runtime.captureState.intent, .stopped)
        XCTAssertEqual(runtime.captureState.activity, .stopped)
        XCTAssertNil(runtime.epochID, "stop() must wait for in-flight pause finalization to seal epochID before returning.")
        XCTAssertFalse(runtime.isFinalizingCapture, "stop() must not return while finalization is still running.")
        let persistedIntent = try await fixture.store.intent(sessionID: sessionID)
        XCTAssertEqual(persistedIntent, .stopped, "Preempted pause() must never overwrite .stopped back to .paused.")
        let endings = epochEndings(try await fixture.store.pendingCaptureEvents())
        XCTAssertTrue(endings.contains { $0.epochID == activeEpoch && $0.reason == .stopped },
                      "Preempted pause() must seal the active epoch as .stopped.")

        try await pauseTask.value
        let intentAfterPauseReturns = try await fixture.store.intent(sessionID: sessionID)
        XCTAssertEqual(intentAfterPauseReturns, .stopped)
    }

    func testReinstalledPhoneStatusAndReceiptAutoRotateWithoutDeadlockOrPingPong() async throws {
        continueAfterFailure = false
        let fixture = try await makeFixture()
        let runtime = fixture.runtime
        let oldPhoneID = UUID(), oldLibraryID = UUID(), newPhoneID = UUID(), newLibraryID = UUID()
        try await fixture.store.bindReceiver(deviceID: oldPhoneID, libraryInstanceID: oldLibraryID)

        let endpoint = try LocalSyncEndpoint(baseURLs: ["http://192.168.1.50:54321"], bearerToken: String(repeating: "a", count: 64))
        let newPhoneSnapshot = try StatusSnapshot(
            sourceDeviceID: newPhoneID, sourceBuild: "194", sourceStoreInstanceID: newLibraryID, revision: 1, sampledAt: Date(),
            payload: .phone(PhoneArchiveStatus(libraryInstanceID: newLibraryID, recordingCount: 25, pendingAnalysisCount: 0,
                                               pendingReceiptCount: 0, audioBlockVersion: AudioBlock.version,
                                               binaryAudioBlocks: true, localSync: endpoint))
        )

        // 1. Cached restored context must NOT rotate receiver binding (negative control).
        await runtime.handleLinkEvent(.statusReceived(newPhoneSnapshot, origin: .restoredApplicationContext))
        let stillOld = try await fixture.store.boundReceiver()
        XCTAssertEqual(stillOld?.libraryInstanceID, oldLibraryID)

        // 2. Live status from reinstalled iPhone auto-rotates with ZERO manual taps and exposes LocalSyncEndpoint immediately.
        await runtime.handleLinkEvent(.statusReceived(newPhoneSnapshot, origin: .applicationContextCallback))
        let rotated = try await fixture.store.boundReceiver()
        XCTAssertEqual(rotated?.deviceID, newPhoneID)
        XCTAssertEqual(rotated?.libraryInstanceID, newLibraryID)
        if case .phone(let status) = runtime.phoneStatus?.payload {
            XCTAssertEqual(status.libraryInstanceID, newLibraryID)
            XCTAssertEqual(status.localSync, endpoint)
        } else {
            XCTFail("Expected phoneStatus with LocalSyncEndpoint immediately after auto-rotation")
        }

        // 3. Delayed live status (even with conflicting revision!) from retired oldLibraryID must be ignored cleanly (no ping-pong or cache error).
        let staleOldSnapshot = try StatusSnapshot(
            sourceDeviceID: oldPhoneID, sourceBuild: "193", sourceStoreInstanceID: oldLibraryID, revision: 2, sampledAt: Date(),
            payload: .phone(PhoneArchiveStatus(libraryInstanceID: oldLibraryID, recordingCount: 1, pendingAnalysisCount: 0, pendingReceiptCount: 0))
        )
        let conflictingOldSnapshot = try StatusSnapshot(
            sourceDeviceID: oldPhoneID, sourceBuild: "193", sourceStoreInstanceID: oldLibraryID, revision: 2, sampledAt: Date().addingTimeInterval(5),
            payload: .phone(PhoneArchiveStatus(libraryInstanceID: oldLibraryID, recordingCount: 99, pendingAnalysisCount: 0, pendingReceiptCount: 0))
        )
        await runtime.handleLinkEvent(.statusReceived(staleOldSnapshot, origin: .applicationContextCallback))
        await runtime.handleLinkEvent(.statusReceived(conflictingOldSnapshot, origin: .applicationContextCallback))
        let stillNew = try await fixture.store.boundReceiver()
        XCTAssertEqual(stillNew?.libraryInstanceID, newLibraryID)
        XCTAssertNil(runtime.syncFailure)

        // 4. Receipt auto-rotation validates chunk hashes before rotating, applies the valid receipt in-place, and retains unconfirmed audio.
        let secondFixture = try await makeFixture()
        try await secondFixture.store.bindReceiver(deviceID: oldPhoneID, libraryInstanceID: oldLibraryID)
        try await secondFixture.runtime.start()
        try await waitForSamples(secondFixture.runtime, store: secondFixture.store)
        try await secondFixture.runtime.stop()
        let initialChunks = try await secondFixture.store.pendingChunks()
        let chunkA = try XCTUnwrap(initialChunks.first)
        var writerB = try PCM16SegmentWriter(
            directory: secondFixture.rootURL.appendingPathComponent("second-chunk"),
            sessionID: chunkA.envelope.manifest.sessionID,
            epochID: UUID(),
            sourceDeviceID: chunkA.envelope.manifest.sourceDeviceID,
            sourceBuild: "194",
            sourceKind: .watch,
            targetFrames: 160,
            wallClockAnchor: Date().addingTimeInterval(2),
            timezoneOffset: 0
        )
        let segB = try XCTUnwrap(writerB.append(Array(repeating: 2, count: 160)).first)
        let chunkB = try await secondFixture.store.sealChunk(audioAt: segB.audioURL, envelope: segB.envelope)
        let controls = try ControlInbox(directory: secondFixture.rootURL.appendingPathComponent("ControlInbox", isDirectory: true))

        // 4a. Hash-mismatched receipt from newLibraryID MUST NOT rotate receiver binding.
        let bogusReceipt = try Receipt(
            receiverDeviceID: newPhoneID, libraryInstanceID: newLibraryID,
            chunkID: chunkA.envelope.manifest.chunkID,
            audioSHA256: String(repeating: "0", count: 64),
            manifestSHA256: chunkA.envelope.manifestSHA256
        )
        try controls.preserve(.receipt(bogusReceipt))
        await secondFixture.runtime.handleLinkEvent(.controlPreserved)
        try await Task.sleep(for: .milliseconds(150))
        let stillOldAfterBogus = try await secondFixture.store.boundReceiver()
        XCTAssertEqual(stillOldAfterBogus?.libraryInstanceID, oldLibraryID, "Hash-mismatched receipt must never rotate Watch receiver")

        // 4b. Valid receipt for chunkA from newLibraryID rotates Watch, applies chunkA immediately in-place, and retains chunkB.
        let validReceiptA = try Receipt(
            receiverDeviceID: newPhoneID, libraryInstanceID: newLibraryID,
            chunkID: chunkA.envelope.manifest.chunkID,
            audioSHA256: chunkA.envelope.manifest.audioSHA256,
            manifestSHA256: chunkA.envelope.manifestSHA256
        )
        try controls.preserve(try ControlMessage.packReceipts([validReceiptA]))
        await secondFixture.runtime.handleLinkEvent(.controlPreserved)
        let deadline = ContinuousClock.now + .seconds(3)
        while (try await secondFixture.store.boundReceiver())?.libraryInstanceID != newLibraryID, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let secondBound = try await secondFixture.store.boundReceiver()
        XCTAssertEqual(secondBound?.libraryInstanceID, newLibraryID)
        let appliedReceipts = try await secondFixture.store.pendingReceiptApplications()
        XCTAssertEqual(appliedReceipts.map(\.receipt.chunkID), [chunkA.envelope.manifest.chunkID],
                       "Valid receipt that triggered rotation must be applied in-place, not dropped when inbox deletes the control")
        let remainingPending = try await secondFixture.store.pendingChunks()
        XCTAssertTrue(remainingPending.contains(where: { $0.envelope.manifest.chunkID == chunkB.envelope.manifest.chunkID }),
                      "Auto-rotation must retain all unconfirmed Watch audio.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: chunkB.audioURL.path))
    }

    func testDeclarativeCaptureLeaseReconciliationAndInteractivePhoneSync() async throws {
        let fixture = try await makeFixture()
        let runtime = fixture.runtime
        let phoneID = UUID()
        let libraryID = UUID()
        try await fixture.store.bindReceiver(deviceID: phoneID, libraryInstanceID: libraryID)

        // 1. Starting Watch advances CaptureLease to (1, .watch, .watch) and persists to SQLite.
        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        let leaseAfterStart = try await fixture.store.captureLease()
        XCTAssertEqual(leaseAfterStart, CaptureLease(holder: .watch, lamport: 1, writer: .watch))

        // 2. Stale Phone lease (lamport 0) or release (holder: nil, lamport 2) never kills active Watch.
        await runtime.reconcileRemotePhoneLease(CaptureLease(holder: .phone, lamport: 0, writer: .phone))
        XCTAssertEqual(runtime.captureState.intent, .recording)
        await runtime.reconcileRemotePhoneLease(CaptureLease(holder: nil, lamport: 2, writer: .phone))
        XCTAssertEqual(runtime.captureState.intent, .recording)
        let leaseAfterNil = try await fixture.store.captureLease()
        XCTAssertEqual(leaseAfterNil, CaptureLease(holder: nil, lamport: 2, writer: .phone))

        // 3. Higher Phone claim (3, .phone, .phone) stops Watch cleanly, preserves audio, sets notice,
        //    and persists (3, .phone, .phone) WITHOUT incrementing lamport.
        let phoneClaim = CaptureLease(holder: .phone, lamport: 3, writer: .phone)
        let phoneSnap = try StatusSnapshot(
            sourceDeviceID: phoneID,
            sourceBuild: "215",
            sourceStoreInstanceID: libraryID,
            revision: 1,
            sampledAt: Date(),
            payload: .phone(try PhoneArchiveStatus(
                libraryInstanceID: libraryID,
                recordingCount: 0,
                pendingAnalysisCount: 0,
                pendingReceiptCount: 0,
                captureLease: phoneClaim
            ))
        )
        let reply = await runtime.handleInteractivePhoneStatus(phoneSnap)
        XCTAssertEqual(runtime.captureState.intent, .stopped)
        XCTAssertNil(runtime.epochID)
        XCTAssertNotNil(runtime.remoteStopNotice)
        let leaseAfterStop = try await fixture.store.captureLease()
        XCTAssertEqual(leaseAfterStop, phoneClaim)
        let chunks = try await fixture.store.pendingChunks()
        XCTAssertFalse(chunks.isEmpty, "Stopping via CaptureLease must preserve already captured audio")
        if let reply, case .watch(let watchPayload) = reply.payload {
            XCTAssertEqual(watchPayload.activity, .stopped)
            XCTAssertEqual(watchPayload.captureLease, phoneClaim)
        } else {
            XCTFail("handleInteractivePhoneStatus must return fresh Watch StatusSnapshot in same RTT")
        }

        // 4. Starting a fresh Watch session clears remoteStopNotice and advances lease to (4, .watch, .watch).
        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        XCTAssertNil(runtime.remoteStopNotice)
        let leaseAfterRestart = try await fixture.store.captureLease()
        XCTAssertEqual(leaseAfterRestart, CaptureLease(holder: .watch, lamport: 4, writer: .watch))

        // 5. Pausing releases lease to (5, nil, .watch); resuming advances to (6, .watch, .watch).
        try await runtime.pause()
        let leaseAfterPause = try await fixture.store.captureLease()
        XCTAssertEqual(leaseAfterPause, CaptureLease(holder: nil, lamport: 5, writer: .watch))
        try await runtime.resume()
        try await waitForSamples(runtime, store: fixture.store)
        let leaseAfterResume = try await fixture.store.captureLease()
        XCTAssertEqual(leaseAfterResume, CaptureLease(holder: .watch, lamport: 6, writer: .watch))
        try await runtime.stop()
        let leaseAfterManualStop = try await fixture.store.captureLease()
        XCTAssertEqual(leaseAfterManualStop, CaptureLease(holder: nil, lamport: 7, writer: .watch))
    }

    func testDeclarativeCaptureLeaseOfflineTieBreakAndInterruptionExpiry() async throws {
        let backend = FakeLocationContinuityBackend()
        let session = WatchContinuitySession(backend: backend)
        let fixture = try await makeFixture(
            continuitySession: session,
            interruptionHoldTimeout: .milliseconds(200),
            isBatteryLowForContinuity: { false }
        )
        let runtime = fixture.runtime
        let phoneID = UUID()
        let libraryID = UUID()
        try await fixture.store.bindReceiver(deviceID: phoneID, libraryInstanceID: libraryID)

        // 1. Offline concurrent equal-Lamport tie-break: Watch (1, .watch) vs Phone (1, .phone) -> Watch wins!
        try await runtime.start()
        try await waitForSamples(runtime, store: fixture.store)
        let initialWatchLease = try await fixture.store.captureLease()
        XCTAssertEqual(initialWatchLease, CaptureLease(holder: .watch, lamport: 1, writer: .watch))

        let tiePhoneSnap = try StatusSnapshot(
            sourceDeviceID: phoneID,
            sourceBuild: "215",
            sourceStoreInstanceID: libraryID,
            revision: 1,
            sampledAt: Date().addingTimeInterval(600), // +10 min clock skew ignored
            payload: .phone(try PhoneArchiveStatus(
                libraryInstanceID: libraryID,
                recordingCount: 0,
                pendingAnalysisCount: 0,
                pendingReceiptCount: 0,
                captureLease: CaptureLease(holder: .phone, lamport: 1, writer: .phone)
            ))
        )
        let tieReply = await runtime.handleInteractivePhoneStatus(tiePhoneSnap)
        XCTAssertEqual(runtime.captureState.intent, .recording, "Equal-lamport concurrent tie-break must keep Watch recording")
        XCTAssertNil(runtime.remoteStopNotice)
        if let tieReply, case .watch(let watchPayload) = tieReply.payload {
            XCTAssertEqual(watchPayload.activity, .recording)
            XCTAssertEqual(watchPayload.captureLease, CaptureLease(holder: .watch, lamport: 1, writer: .watch))
        } else {
            XCTFail("Expected Watch winning snapshot in tie-break reply")
        }

        // 2. Interruption hold expiry releases CaptureLease to nil and reports .paused instead of stuck .interrupted.
        await runtime.setContinuityEnabled(true)
        runtime.setPresentationActive(false)
        backend.isApplicationActive = false
        fixture.audioSession.microphoneGate.interruptionBegan()
        await runtime.handleAudioEvent(.interruptionBegan)
        try await Task.sleep(for: .milliseconds(350))

        let leaseAfterExpiry = try await fixture.store.captureLease()
        XCTAssertNil(leaseAfterExpiry.holder, "Interruption hold expiry must release CaptureLease holder to nil")
        let expiredStatus = try await runtime.statusSnapshot(refreshObservation: true)
        if case .watch(let report) = expiredStatus.payload {
            XCTAssertEqual(report.activity, .paused, "Expired interruption hold must not keep reporting .interrupted")
            XCTAssertEqual(report.captureLease, leaseAfterExpiry)
        } else {
            XCTFail("Expected Watch status payload")
        }
        try await runtime.stop()
    }

    private func attach(_ name: String, fields: [String: Any]) {
        do {
            let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
                                           uniformTypeIdentifier: "public.json")
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        } catch { XCTFail("Could not encode capture evidence: \(error)") }
    }
}

private struct ReliabilityFixture {
    let runtime: WatchRuntime
    let store: RecordingStore
    let audioSession: WatchAudioSession
    let rootURL: URL
}
private struct RejectedInput: Sendable { let deliveredBlocks: Int; let error: AudioCaptureError }
private final class CapacityAdmissionReads: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}
private final class MaintenanceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _starts = 0
    private var _completions = 0
    private var _sawCancellation = false
    private var _completeImmediately = false
    var starts: Int { lock.withLock { _starts } }
    var completions: Int { lock.withLock { _completions } }
    var sawCancellation: Bool { lock.withLock { _sawCancellation } }
    func allowImmediateCompletion() { lock.withLock { _completeImmediately = true } }
    func runUntilCancelledOrReleased() -> Bool {
        let immediate = lock.withLock { () -> Bool in
            _starts += 1
            return _completeImmediately
        }
        if immediate {
            lock.withLock { _completions += 1 }
            return true
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if Task.isCancelled {
                lock.withLock { _sawCancellation = true }
                return false
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        lock.withLock { _completions += 1 }
        return true
    }
}
@MainActor
private final class FakeLocationContinuityBackend: WatchLocationContinuityBackend {
    var authorizationStatus: CLAuthorizationStatus = .authorizedWhenInUse
    var supportsBackgroundLocation = true
    var isApplicationActive = true
    var onAuthorizationChange: (@MainActor (CLAuthorizationStatus) -> Void)?
    var onLocationAnchor: (@MainActor (WatchCoarseLocationAnchor) -> Void)?
    var onLocationError: (@MainActor (Error) -> Void)?
    var onSessionDiagnostic: (@MainActor (WatchLocationSessionDiagnostic) -> Void)?
    private(set) var requestAuthCount = 0
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func requestWhenInUseAuthorization() {
        requestAuthCount += 1
    }

    func startBackgroundLocation() {
        startCount += 1
    }

    func stopBackgroundLocation() {
        stopCount += 1
    }
}

private enum ReliabilityTestError: Error {
    case timedOut(String), inputEndedWithoutRejection, captureStopped, invalidDirectory
    case unexpectedConnectivity, incompleteAudio, sqlite(Int32)
}
#endif
