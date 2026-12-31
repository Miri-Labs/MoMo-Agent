import AVFAudio
import XCTest
import MoMoArchive
import MoMoContracts
import MoMoLink
import MoMoRecording
@testable import MoMoAgent

final class EarphoneLocalDeliveryTests: XCTestCase {
    private var root: URL!
    private let deviceID = UUID()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("EarphoneLocalDelivery-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testSealedChunksAndEpochEndReachTheArchiveAndLeaveNoPendingReceipts() async throws {
        let (store, archive, delivery) = try await makeDelivery()
        let session = UUID(), epoch = UUID()
        try await seal(seconds: 2, session: session, epoch: epoch, store: store)
        try await store.recordEpochEnded(CaptureEpochEnded(sessionID: session, epochID: epoch,
            sourceDeviceID: deviceID, endFrame: 32_000, reason: .paused))

        let first = try await delivery.deliver(capturingSessionID: session)
        XCTAssertEqual(first.chunkIDs.count, 2)
        XCTAssertEqual(first.events, 1)
        XCTAssertNil(first.deletionAwaitingStop)
        let pendingChunks = try await store.pendingChunkCount()
        let pendingReceipts = try await archive.pendingReceiptCount()
        XCTAssertEqual(pendingChunks, 0)
        // Receipts are applied on both sides, so no watch is ever asked to confirm them.
        XCTAssertEqual(pendingReceipts, 0)

        let again = try await delivery.deliver(capturingSessionID: session)
        XCTAssertFalse(again.changed)
    }

    func testDeletingTheCapturingSessionWaitsForTheStopBarrier() async throws {
        let (store, archive, delivery) = try await makeDelivery()
        let session = UUID(), epoch = UUID()
        try await seal(seconds: 1, session: session, epoch: epoch, store: store)
        _ = try await delivery.deliver(capturingSessionID: session)
        _ = try await archive.deleteSession(id: session)

        let capturing = try await delivery.deliver(capturingSessionID: session)
        XCTAssertEqual(capturing.deletionAwaitingStop, session)
        let stillPending = try await archive.pendingDeletions()
        XCTAssertEqual(stillPending.map(\.sessionID), [session])

        let stopped = try await delivery.deliver(capturingSessionID: nil)
        XCTAssertNil(stopped.deletionAwaitingStop)
        let pending = try await archive.pendingDeletions()
        XCTAssertTrue(pending.isEmpty)
    }

    func testWatchSessionDeletionsStayWithTheWatch() async throws {
        let (_, archive, delivery) = try await makeDelivery()
        let watchSession = UUID()
        _ = try await archive.deleteSession(id: watchSession)
        _ = try await delivery.deliver(capturingSessionID: nil)
        let pending = try await archive.pendingDeletions()
        XCTAssertEqual(pending.map(\.sessionID), [watchSession])
    }

    @MainActor
    func testCaptureDeviceSettingsPersistsPhoneSelectionAndMigratesLegacyEarphone() throws {
        let suiteName = "com.momoagent.tests.capture-settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(CaptureDevice.allCases, [.watch, .phone])
        XCTAssertFalse(CaptureDevice.watch.capturesOnPhone)
        XCTAssertTrue(CaptureDevice.phone.capturesOnPhone)
        XCTAssertEqual(CaptureDevice.phone.symbol, "iphone")

        let settings = CaptureDeviceSettings(defaults: defaults)
        XCTAssertEqual(settings.device, .watch)
        XCTAssertFalse(settings.earphoneStoppedByUser)

        settings.setEarphoneStoppedByUser(true)
        settings.select(.phone)
        XCTAssertEqual(settings.device, .phone)
        XCTAssertFalse(settings.earphoneStoppedByUser, "Selecting iPhone must clear prior manual stop flag")

        let reloaded = CaptureDeviceSettings(defaults: defaults)
        XCTAssertEqual(reloaded.device, .phone)

        // Legacy "earphone" value from older installs silently migrates to .phone and rewrites UserDefaults.
        defaults.set("earphone", forKey: CaptureDeviceSettings.deviceKey)
        let migrated = CaptureDeviceSettings(defaults: defaults)
        XCTAssertEqual(migrated.device, .phone)
        XCTAssertEqual(defaults.string(forKey: CaptureDeviceSettings.deviceKey), CaptureDevice.phone.rawValue)
    }

    func testAudioRouteCategoryOptionsAndInputGateEnforceZeroDegradationAndIOS26Fallback() {
        // Unified iPhone capture automatically enables iOS 26 AirPods HQ when supported, and NEVER enables HFP fallback.
        let phoneDefault = EarphoneAudioRoute.categoryOptions(for: .phoneBuiltIn)
        XCTAssertTrue(phoneDefault.contains(.mixWithOthers))
        XCTAssertTrue(phoneDefault.contains(.defaultToSpeaker))
        XCTAssertTrue(phoneDefault.contains(.allowBluetoothA2DP))
        XCTAssertFalse(phoneDefault.contains(.allowBluetoothHFP))
        XCTAssertTrue(EarphoneRouteMode.phoneBuiltIn.prefersNoInterruptionsFromSystemAlerts)
        if #available(iOS 26.0, *) {
            XCTAssertTrue(phoneDefault.contains(.bluetoothHighQualityRecording))
            XCTAssertEqual(EarphoneAudioRoute.expectedInput(for: .phoneBuiltIn), .phoneBuiltInOrBluetoothHQ)
        } else {
            XCTAssertEqual(EarphoneAudioRoute.expectedInput(for: .phoneBuiltIn), .phoneBuiltIn)
        }

        // Graceful downgrade when iOS 26 HQ API fails or is unavailable.
        let phoneHQDowngraded = EarphoneAudioRoute.categoryOptions(
            for: .phoneBuiltIn,
            enableIOS26HighQuality: false
        )
        XCTAssertTrue(phoneHQDowngraded.contains(.allowBluetoothA2DP))
        XCTAssertFalse(phoneHQDowngraded.contains(.allowBluetoothHFP))
        XCTAssertEqual(EarphoneAudioRoute.expectedInput(for: .phoneBuiltIn, enableIOS26HighQuality: false), .phoneBuiltIn)
        if #available(iOS 26.0, *) {
            XCTAssertFalse(phoneHQDowngraded.contains(.bluetoothHighQualityRecording))
        }

        // Standby keeps A2DP only and never enables HFP, HQ, or system-alert suppression.
        let standby = EarphoneAudioRoute.categoryOptions(for: .standby)
        XCTAssertTrue(standby.contains(.allowBluetoothA2DP))
        XCTAssertFalse(standby.contains(.allowBluetoothHFP))
        XCTAssertFalse(EarphoneRouteMode.standby.prefersNoInterruptionsFromSystemAlerts)
        XCTAssertEqual(EarphoneAudioRoute.expectedInput(for: .standby), .none)
        if #available(iOS 26.0, *) {
            XCTAssertFalse(standby.contains(.bluetoothHighQualityRecording))
        }

        // Input gate matching across built-in mic, degraded HFP, and iOS 26 full-bandwidth BT HQ.
        let builtIn = [EarphoneInputGate.InputPortSnapshot(portKind: .builtInMic, highQualityRecordingEnabled: false)]
        let hfp = [EarphoneInputGate.InputPortSnapshot(portKind: .bluetoothHFP, highQualityRecordingEnabled: false)]
        let btHQ = [EarphoneInputGate.InputPortSnapshot(portKind: .bluetoothHFP, highQualityRecordingEnabled: true)]

        XCTAssertFalse(EarphoneInputGate.matches(builtIn, expected: .none))
        XCTAssertFalse(EarphoneInputGate.matches([], expected: .phoneBuiltIn))
        XCTAssertTrue(EarphoneInputGate.matches(builtIn, expected: .phoneBuiltIn))
        XCTAssertFalse(EarphoneInputGate.matches(hfp, expected: .phoneBuiltIn))
        XCTAssertFalse(EarphoneInputGate.matches(btHQ, expected: .phoneBuiltIn))

        XCTAssertTrue(EarphoneInputGate.matches(builtIn, expected: .phoneBuiltInOrBluetoothHQ))
        XCTAssertTrue(EarphoneInputGate.matches(btHQ, expected: .phoneBuiltInOrBluetoothHQ))
        XCTAssertFalse(EarphoneInputGate.matches(hfp, expected: .phoneBuiltInOrBluetoothHQ),
                       "Degraded non-HQ HFP must never pass the iPhone HQ gate")

        // Occupied microphone error classification (aligned with WatchAudioSession).
        let occupiedCodes: [AVAudioSession.ErrorCode] = [
            .insufficientPriority, .cannotInterruptOthers, .siriIsRecording,
            .isBusy, .cannotStartRecording, .resourceNotAvailable
        ]
        for code in occupiedCodes {
            let err = NSError(domain: NSOSStatusErrorDomain, code: Int(code.rawValue))
            XCTAssertTrue(EarphoneAudioRoute.microphoneIsOccupied(err))
        }
        XCTAssertFalse(EarphoneAudioRoute.microphoneIsOccupied(NSError(domain: NSPOSIXErrorDomain, code: 1)))
    }

    @MainActor
    func testDeviceSwitchMutualExclusionNoticeAndOfflineWatchRecovery() async throws {
        let (runtime, libraryID, cleanup) = try makeRuntime(tag: "runtime-switch")
        defer { cleanup() }

        let watchSession = UUID()
        let watchLease = CaptureLease(holder: .watch, lamport: 4, writer: .watch)
        let activeWatchSnapshot = try makeWatchSnapshot(
            libraryID: libraryID, sessionID: watchSession, epochID: UUID(), revision: 1,
            activity: .recording, capturedDuration: 15, sealedDuration: 0,
            captureLease: watchLease
        )
        let activeWatchObs = WatchStatusObservation(snapshot: activeWatchSnapshot, observedAt: Date(), restored: false)
        runtime.handleWatchStatusObservation(activeWatchObs)
        runtime.currentWatchObservation = { activeWatchObs }

        var publishedLeases: [CaptureLease] = []
        runtime.onPublishCaptureLease = { lease, _ in
            publishedLeases.append(lease)
            return nil // Simulate offline/unreachable Watch
        }

        // Switching Watch -> iPhone when Watch is offline commits L=5 .phone after local start, warns clearly.
        await runtime.select(.phone)
        XCTAssertEqual(runtime.settings.device, .phone)
        XCTAssertEqual(publishedLeases, [CaptureLease(holder: .phone, lamport: 5, writer: .phone)])
        XCTAssertEqual(runtime.switchNotice?.tone, .warning)
        XCTAssertEqual(runtime.switchNotice?.symbol, CaptureDevice.phone.symbol)
        XCTAssertNotNil(runtime.watchActiveWarning)

        let phonePresentation = EarphoneStatusPresentation(runtime)
        XCTAssertEqual(phonePresentation.device, .phone)

        // Restored historical .stopped snapshot must NOT clear active warning.
        let stoppedSnapshot = try makeWatchSnapshot(
            libraryID: libraryID, sessionID: watchSession, revision: 2,
            activity: .stopped, capturedDuration: 10, sealedDuration: 10,
            captureLease: CaptureLease(holder: .phone, lamport: 5, writer: .phone)
        )
        runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: stoppedSnapshot, observedAt: nil, restored: true))
        XCTAssertNotNil(runtime.watchActiveWarning, "Restored historical .stopped status must not clear active warning")
        XCTAssertEqual(runtime.switchNotice?.tone, .warning)

        // When Watch reconnects live and reports .stopped, warning clears and confirmation notice updates.
        runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: stoppedSnapshot, observedAt: Date(), restored: false))
        XCTAssertNil(runtime.watchActiveWarning)
        XCTAssertEqual(runtime.switchNotice?.tone, .info)

        // Concurrent select(.watch) superseding an in-flight select(.phone) publish must not clobber Watch state or notice.
        var releasePublish: CheckedContinuation<StatusSnapshot?, Never>?
        runtime.onPublishCaptureLease = { _, awaitReply in
            if awaitReply {
                return await withCheckedContinuation { continuation in
                    releasePublish = continuation
                }
            }
            return nil
        }
        await runtime.select(.watch)
        let pendingPhoneSwitch = Task { @MainActor in
            await runtime.select(.phone)
        }
        while releasePublish == nil {
            await Task.yield()
        }
        await runtime.select(.watch)
        releasePublish?.resume(returning: nil)
        await pendingPhoneSwitch.value
        XCTAssertEqual(runtime.settings.device, .watch)
        XCTAssertNil(runtime.watchActiveWarning, "Superseded switch must not set warning on Watch mode")
        XCTAssertEqual(runtime.switchNotice?.symbol, CaptureDevice.watch.symbol, "Superseded switch must not overwrite Watch notice")

        runtime.dismissSwitchNotice()
        XCTAssertNil(runtime.switchNotice)
    }

    @MainActor
    func testOccupiedMicrophoneRetrySucceedsOnFourthAttemptAndAbortsOnInterruptionOrCancel() async throws {
        let occupied = NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue)
        )

        // 1. Succeeds on the 4th attempt after 3 transient occupied-mic errors.
        var attempts = 0
        try await EarphoneAudioRoute.runOccupiedRetry(
            maxAttempts: 4,
            retryDelay: .milliseconds(5),
            shouldContinue: { true },
            operation: {
                attempts += 1
                if attempts < 4 { throw occupied }
            }
        )
        XCTAssertEqual(attempts, 4)

        // 2. Exhausts all 4 attempts and propagates the occupied error.
        var exhaustedAttempts = 0
        do {
            try await EarphoneAudioRoute.runOccupiedRetry(
                maxAttempts: 4,
                retryDelay: .milliseconds(5),
                shouldContinue: { true },
                operation: {
                    exhaustedAttempts += 1
                    throw occupied
                }
            )
            XCTFail("Expected occupied error after exhausting retries")
        } catch let err as NSError {
            XCTAssertEqual(exhaustedAttempts, 4)
            XCTAssertTrue(EarphoneAudioRoute.microphoneIsOccupied(err))
        }

        // 3. Non-occupied errors fail immediately on attempt 1 without retrying.
        var nonOccupiedAttempts = 0
        do {
            try await EarphoneAudioRoute.runOccupiedRetry(
                maxAttempts: 4,
                retryDelay: .milliseconds(5),
                shouldContinue: { true },
                operation: {
                    nonOccupiedAttempts += 1
                    throw EarphoneRouteError.builtInMicrophoneUnavailable
                }
            )
            XCTFail("Expected immediate failure on non-occupied error")
        } catch let err as EarphoneRouteError {
            XCTAssertEqual(err, .builtInMicrophoneUnavailable)
            XCTAssertEqual(nonOccupiedAttempts, 1)
        }

        // 4. Aborts during retry sleep when shouldContinue flips false (deterministic sync, no sleep race).
        var allowRetry = true
        var abortedAttempts = 0
        let abortTask = Task { @MainActor in
            try await EarphoneAudioRoute.runOccupiedRetry(
                maxAttempts: 4,
                retryDelay: .milliseconds(50),
                shouldContinue: { allowRetry },
                operation: {
                    abortedAttempts += 1
                    throw occupied
                }
            )
        }
        while abortedAttempts == 0 { await Task.yield() }
        allowRetry = false
        do {
            try await abortTask.value
            XCTFail("Expected CancellationError when shouldContinue becomes false during retry sleep")
        } catch is CancellationError {
            XCTAssertEqual(abortedAttempts, 1)
        }

        // 5. Aborts immediately if shouldContinue flips false while operation is in flight (both on error and on success).
        for shouldThrow in [true, false] {
            var allow = true
            var calls = 0
            do {
                try await EarphoneAudioRoute.runOccupiedRetry(
                    maxAttempts: 4,
                    retryDelay: .milliseconds(5),
                    shouldContinue: { allow },
                    operation: {
                        calls += 1
                        allow = false
                        if shouldThrow { throw occupied }
                    }
                )
                XCTFail("Expected CancellationError when shouldContinue becomes false during operation")
            } catch is CancellationError {
                XCTAssertEqual(calls, 1)
            }
        }

        // 6. Aborts immediately on Task cancellation during retry sleep.
        var cancelledAttempts = 0
        let cancelTask = Task { @MainActor in
            try await EarphoneAudioRoute.runOccupiedRetry(
                maxAttempts: 4,
                retryDelay: .milliseconds(500),
                shouldContinue: { true },
                operation: {
                    cancelledAttempts += 1
                    throw occupied
                }
            )
        }
        while cancelledAttempts == 0 { await Task.yield() }
        cancelTask.cancel()
        do {
            try await cancelTask.value
            XCTFail("Expected CancellationError on Task.cancel()")
        } catch is CancellationError {
            XCTAssertEqual(cancelledAttempts, 1)
        }
    }

    func testIOS26BluetoothHighQualityNegotiationFallbackAndInputGateTransitions() throws {
        func negotiate(
            hasHQ: Bool,
            hq: () throws -> Bool = { true },
            builtIn: () throws -> Bool = { true }
        ) throws -> (matched: Bool, hqTried: Bool, builtInTried: Bool) {
            var hqTried = false, builtInTried = false
            let matched = try EarphoneAudioRoute.negotiatePhoneBuiltInInput(
                hasHQPort: hasHQ,
                selectHQ: { hqTried = true; return try hq() },
                selectBuiltIn: { builtInTried = true; return try builtIn() }
            )
            return (matched, hqTried, builtInTried)
        }

        struct TransientBluetoothError: Error {}

        // 1. No supported HQ port goes straight to built-in mic without touching HQ.
        let noPort = try negotiate(hasHQ: false)
        XCTAssertEqual([noPort.matched, noPort.hqTried, noPort.builtInTried], [true, false, true])

        // 2. Supported H2 port succeeding stays on AirPods HQ automatically.
        let hqSuccess = try negotiate(hasHQ: true)
        XCTAssertEqual([hqSuccess.matched, hqSuccess.hqTried, hqSuccess.builtInTried], [true, true, false])

        // 3. HQ timeout or transient error smoothly falls back to built-in mic.
        let hqTimeout = try negotiate(hasHQ: true, hq: { false })
        XCTAssertEqual([hqTimeout.matched, hqTimeout.hqTried, hqTimeout.builtInTried], [true, true, true])

        let hqError = try negotiate(hasHQ: true, hq: { throw TransientBluetoothError() })
        XCTAssertEqual([hqError.matched, hqError.hqTried, hqError.builtInTried], [true, true, true])

        // 4. Both HQ and built-in unavailable returns false so caller surfaces builtInMicrophoneUnavailable.
        let bothFailed = try negotiate(hasHQ: true, hq: { false }, builtIn: { false })
        XCTAssertEqual([bothFailed.matched, bothFailed.hqTried, bothFailed.builtInTried], [false, true, true])

        // 5. Live EarphoneInputGate transitions across built-in, H2 HQ, degraded HFP rejection, and interruption.
        let gate = EarphoneInputGate()
        let builtIn = [EarphoneInputGate.InputPortSnapshot(portKind: .builtInMic, highQualityRecordingEnabled: false)]
        let btHQ = [EarphoneInputGate.InputPortSnapshot(portKind: .bluetoothHFP, highQualityRecordingEnabled: true)]
        let degradedHFP = [EarphoneInputGate.InputPortSnapshot(portKind: .bluetoothHFP, highQualityRecordingEnabled: false)]

        gate.setExpected(.phoneBuiltInOrBluetoothHQ, matched: true)
        XCTAssertTrue(gate.allowsInput())
        gate.updateRoute(with: btHQ)
        XCTAssertTrue(gate.allowsInput())
        gate.updateRoute(with: degradedHFP)
        XCTAssertFalse(gate.allowsInput(), "Route drop to degraded HFP must close phone HQ gate synchronously")
        gate.updateRoute(with: builtIn)
        XCTAssertTrue(gate.allowsInput(), "Fallback to built-in mic must reopen phone HQ gate")
        gate.interruptionBegan()
        XCTAssertFalse(gate.allowsInput())
        XCTAssertTrue(gate.interruptionActive)
        gate.interruptionEnded(shouldResume: true)
        XCTAssertFalse(gate.interruptionActive)
        gate.setExpected(.phoneBuiltInOrBluetoothHQ, matched: true)
        XCTAssertTrue(gate.allowsInput())
        gate.updateRoute(with: [])
        XCTAssertFalse(gate.allowsInput())
    }

    @MainActor
    func testRapidDeviceSwitchAndStopDuringBeginPreventZombieSessionAndStaleNotices() async throws {
        let (runtime, _, cleanup) = try makeRuntime(tag: "rapid-switch")
        defer { cleanup() }

        var claimGates: [CheckedContinuation<Void, Never>] = []
        runtime.onWillClaimAudioSession = {
            await withCheckedContinuation { continuation in
                claimGates.append(continuation)
            }
        }
        var publishedLeases: [CaptureLease] = []
        runtime.onPublishCaptureLease = { lease, _ in
            publishedLeases.append(lease)
            return nil
        }

        // 1. select(.phone) suspends inside Make-before-Break at onWillClaimAudioSession; select(.watch) is a no-op
        //    since settings.device is still .watch, while stop() supersedes it cleanly without mutating settings.device.
        let switchToPhone = Task { @MainActor in await runtime.select(.phone) }
        while claimGates.isEmpty { await Task.yield() }
        await runtime.stop()
        XCTAssertEqual(runtime.status, .off, "Stopping during in-flight select(.phone) must clear .starting immediately")
        claimGates.removeFirst().resume()
        await switchToPhone.value

        XCTAssertEqual(runtime.settings.device, .watch)
        XCTAssertFalse(runtime.isActive, "Superseded Make-before-Break must never commit a zombie session")
        XCTAssertEqual(runtime.status, .off)

        // 2. Re-selecting the already selected device is a clean no-op.
        let priorNoticeID = runtime.switchNotice?.id
        let priorPublishCount = publishedLeases.count
        await runtime.select(.watch)
        XCTAssertEqual(runtime.switchNotice?.id, priorNoticeID)
        XCTAssertEqual(publishedLeases.count, priorPublishCount)

        // 3. Stale superseded start() resuming while a newer start() is .starting must NOT clobber status to .off.
        runtime.settings.select(.phone)
        let staleStart = Task { @MainActor in await runtime.start() }
        while claimGates.count < 1 { await Task.yield() }
        await runtime.stop()
        let newerStart = Task { @MainActor in await runtime.start() }
        while claimGates.count < 2 { await Task.yield() }
        XCTAssertEqual(runtime.status, .starting)

        let staleGate = claimGates.removeFirst()
        staleGate.resume()
        await staleStart.value
        XCTAssertEqual(runtime.settings.device, .phone)
        XCTAssertEqual(runtime.status, .starting, "Superseded start() must never reset a newer start()'s status to .off")

        await runtime.stop()
        claimGates.removeFirst().resume()
        await newerStart.value
        XCTAssertEqual(runtime.status, .off)
    }

    @MainActor
    func testMultipleOverlappingAudioLeasesForVoiceprintAndPlaybackYieldUntilLastRelease() async throws {
        let (runtime, _, cleanup) = try makeRuntime(tag: "multi-lease")
        defer { cleanup() }

        var shutdownEntered = false
        var releaseShutdown: CheckedContinuation<Void, Never>?
        runtime.onYieldShutdownForTesting = {
            shutdownEntered = true
            await withCheckedContinuation { continuation in
                releaseShutdown = continuation
            }
        }

        let voiceprintLease = UUID()
        let playbackLease = UUID()

        // First caller (e.g. VoiceprintOnboardingView) triggers yield shutdown; second caller (Playback) joins it.
        let firstAcquire = Task { @MainActor in await runtime.acquireAudioSessionLease(id: voiceprintLease) }
        while !shutdownEntered { await Task.yield() }
        let secondAcquire = Task { @MainActor in await runtime.acquireAudioSessionLease(id: playbackLease) }
        await Task.yield()

        XCTAssertTrue(runtime.isAudioSessionYielded)
        XCTAssertEqual(runtime.activeAudioSessionLeaseCount, 2)

        // Idempotent re-acquire of the same lease ID must not double-count.
        let duplicateAcquire = Task { @MainActor in await runtime.acquireAudioSessionLease(id: voiceprintLease) }
        await Task.yield()
        XCTAssertEqual(runtime.activeAudioSessionLeaseCount, 2)

        releaseShutdown?.resume()
        _ = await firstAcquire.value
        _ = await secondAcquire.value
        _ = await duplicateAcquire.value

        // Dismissing VoiceprintOnboardingView releases only its lease; Playback keeps capture yielded.
        runtime.releaseAudioSessionLease(voiceprintLease)
        XCTAssertTrue(runtime.isAudioSessionYielded)
        XCTAssertEqual(runtime.activeAudioSessionLeaseCount, 1)

        // Duplicate release of already released lease is a safe no-op.
        runtime.releaseAudioSessionLease(voiceprintLease)
        XCTAssertEqual(runtime.activeAudioSessionLeaseCount, 1)

        // Releasing the final lease clears yield completely.
        runtime.releaseAudioSessionLease(playbackLease)
        XCTAssertFalse(runtime.isAudioSessionYielded)
        XCTAssertEqual(runtime.activeAudioSessionLeaseCount, 0)
    }

    @MainActor
    func testWatchMutualExclusionAutoTakeoverOldSessionWarningAndDualNoticeConsistency() async throws {
        let (runtime, libraryID, cleanup) = try makeRuntime(tag: "watch-mutex")
        defer { cleanup() }

        let oldWatchSession = UUID()
        let freshWatchSession = UUID()

        // 1. Clean-cut legacy Watch (captureLease == nil) active on switch shows warning tone and watchActiveWarning.
        let legacyActiveWatch = try makeWatchSnapshot(
            libraryID: libraryID, sessionID: oldWatchSession, epochID: UUID(), revision: 1,
            activity: .recording, capturedDuration: 20, sealedDuration: 0,
            captureLease: nil
        )
        let legacyObs = WatchStatusObservation(snapshot: legacyActiveWatch, observedAt: Date(), restored: false)
        runtime.currentWatchObservation = { legacyObs }
        runtime.onPublishCaptureLease = { _, _ in nil }
        await runtime.select(.phone)
        XCTAssertEqual(runtime.switchNotice?.tone, .warning)
        XCTAssertNotNil(runtime.watchActiveWarning)

        // 2. Stale lower-Lamport Watch recording never hijacks active iPhone capture.
        let now = Date()
        runtime.seedActiveSessionForTesting()
        let olderWatchRecording = try makeWatchSnapshot(
            libraryID: libraryID, sessionID: UUID(), epochID: UUID(), revision: 4,
            sampledAt: now.addingTimeInterval(-1), activity: .recording,
            capturedDuration: 300, sealedDuration: 240, pendingChunkCount: 1, pendingBytes: 1024,
            captureLease: CaptureLease(holder: .watch, lamport: 0, writer: .watch)
        )
        runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: olderWatchRecording, observedAt: now, restored: false))
        XCTAssertEqual(runtime.settings.device, .phone, "Lower-Lamport Watch recording must not hijack active iPhone capture")
        XCTAssertTrue(runtime.isActive)

        // 3. Higher-Lamport Watch recording auto-stops iPhone capture, switches active device to Apple Watch, and posts info notice.
        let freshWatchRecording = try makeWatchSnapshot(
            libraryID: libraryID, sessionID: freshWatchSession, epochID: UUID(), revision: 5,
            sampledAt: now.addingTimeInterval(-1), activity: .recording,
            capturedDuration: 4, sealedDuration: 0,
            captureLease: runtime.settings.captureLease.next(holder: .watch, by: .watch)
        )
        runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: freshWatchRecording, observedAt: now, restored: false))
        XCTAssertEqual(runtime.settings.device, .watch)
        XCTAssertNil(runtime.watchActiveWarning)

        // Wait for the spawned end(expectedSessionID:) Task to finish and post the Watch takeover notice.
        let deadline = ContinuousClock.now + .seconds(2)
        while runtime.isActive || runtime.switchNotice?.symbol != CaptureDevice.watch.symbol {
            guard ContinuousClock.now < deadline else {
                XCTFail("Expected active iPhone session to stop and post Apple Watch takeover notice")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(runtime.isActive)
        XCTAssertEqual(runtime.switchNotice?.tone, .info)
        XCTAssertEqual(runtime.switchNotice?.symbol, CaptureDevice.watch.symbol)
    }

    @MainActor
    private func makeRuntime(tag: String) throws -> (EarphoneCaptureRuntime, UUID, () -> Void) {
        let store = try RecordingStore(rootURL: root.appendingPathComponent("Ledger-\(tag)"))
        let archive = try ArchiveStore(rootURL: root.appendingPathComponent("Archive-\(tag)"), receiverDeviceID: deviceID)
        let suiteName = "com.momoagent.tests.\(tag).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = CaptureDeviceSettings(defaults: defaults)
        let runtime = EarphoneCaptureRuntime(
            store: store,
            archive: archive,
            deviceID: deviceID,
            sourceBuild: "test",
            directory: root.appendingPathComponent("Dir-\(tag)"),
            settings: settings
        )
        return (runtime, archive.libraryInstanceID, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeWatchSnapshot(
        libraryID: UUID,
        sessionID: UUID,
        epochID: UUID? = nil,
        revision: Int64,
        sampledAt: Date = Date(),
        activity: WatchCaptureActivity,
        capturedDuration: TimeInterval,
        sealedDuration: TimeInterval,
        pendingChunkCount: Int = 0,
        pendingBytes: Int64 = 0,
        captureLease: CaptureLease? = nil
    ) throws -> StatusSnapshot {
        try StatusSnapshot(
            sourceDeviceID: UUID(),
            sourceBuild: "215",
            sourceStoreInstanceID: UUID(),
            revision: revision,
            sampledAt: sampledAt,
            payload: .watch(try WatchCaptureStatus(
                receiverLibraryInstanceID: libraryID,
                sessionID: sessionID,
                epochID: epochID,
                activity: activity,
                capturedDuration: capturedDuration,
                sealedDuration: sealedDuration,
                pendingChunkCount: pendingChunkCount,
                pendingBytes: pendingBytes,
                lastSampleFrame: activity == .recording ? Int64(max(1, capturedDuration * 16_000)) : nil,
                timebaseHz: activity == .recording ? 16_000 : nil,
                captureLease: captureLease
            ))
        )
    }

    private func makeDelivery() async throws -> (RecordingStore, ArchiveStore, EarphoneLocalDelivery) {
        let store = try RecordingStore(rootURL: root.appendingPathComponent("Ledger"))
        let archive = try ArchiveStore(rootURL: root.appendingPathComponent("Archive"), receiverDeviceID: deviceID)
        let delivery = EarphoneLocalDelivery(store: store, archive: archive, deviceID: deviceID,
                                             stagingURL: root.appendingPathComponent("Staging"))
        try await delivery.bindReceiver()
        return (store, archive, delivery)
    }

    private func seal(seconds: Int, session: UUID, epoch: UUID, store: RecordingStore) async throws {
        try await store.saveIntent(.recording, sessionID: session)
        try await store.beginEpoch(sessionID: session, epochID: epoch, sourceDeviceID: deviceID)
        var writer = try PCM16SegmentWriter(directory: root.appendingPathComponent("pcm-\(epoch)"),
            sessionID: session, epochID: epoch, sourceDeviceID: deviceID, sourceBuild: "tests",
            sourceKind: .phone, sampleRate: 16_000, targetFrames: 16_000,
            wallClockAnchor: Date(timeIntervalSince1970: 1_800_000_000), timezoneOffset: 0)
        var chunks = try writer.append((0..<(16_000 * seconds)).map { Int16($0 % 200 - 100) })
        if let last = try writer.finish() { chunks.append(last) }
        for chunk in chunks { _ = try await store.sealChunk(audioAt: chunk.audioURL, envelope: chunk.envelope) }
    }
}
