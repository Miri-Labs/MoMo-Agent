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
    func testCaptureDeviceSettingsPersistsPhoneSelectionAndBluetoothHighQualityFlag() throws {
        let suiteName = "com.momoagent.tests.capture-settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(CaptureDevice.allCases, [.watch, .phone, .earphone])
        XCTAssertFalse(CaptureDevice.watch.capturesOnPhone)
        XCTAssertTrue(CaptureDevice.phone.capturesOnPhone)
        XCTAssertTrue(CaptureDevice.earphone.capturesOnPhone)
        XCTAssertEqual(CaptureDevice.phone.symbol, "iphone")

        let settings = CaptureDeviceSettings(defaults: defaults)
        XCTAssertEqual(settings.device, .watch)
        XCTAssertFalse(settings.earphoneStoppedByUser)
        XCTAssertFalse(settings.preferBluetoothHighQualityRecording)

        settings.setEarphoneStoppedByUser(true)
        settings.select(.phone)
        XCTAssertEqual(settings.device, .phone)
        XCTAssertFalse(settings.earphoneStoppedByUser, "Selecting iPhone must clear prior manual stop flag")

        settings.setPreferBluetoothHighQualityRecording(true)
        let reloaded = CaptureDeviceSettings(defaults: defaults)
        XCTAssertEqual(reloaded.device, .phone)
        XCTAssertTrue(reloaded.preferBluetoothHighQualityRecording)
    }

    func testAudioRouteCategoryOptionsAndInputGateEnforceZeroDegradationAndIOS26Fallback() {
        // Default iPhone direct capture: A2DP stereo only, never HFP or HQ.
        let phoneDefault = EarphoneAudioRoute.categoryOptions(for: .phoneBuiltIn(preferBluetoothHighQuality: false))
        XCTAssertTrue(phoneDefault.contains(.mixWithOthers))
        XCTAssertTrue(phoneDefault.contains(.defaultToSpeaker))
        XCTAssertTrue(phoneDefault.contains(.allowBluetoothA2DP))
        XCTAssertFalse(phoneDefault.contains(.allowBluetoothHFP))
        if #available(iOS 26.0, *) {
            XCTAssertFalse(phoneDefault.contains(.bluetoothHighQualityRecording))
        }

        // iPhone direct capture with iOS 26 AirPods HQ enabled: still NEVER enables HFP fallback.
        let phoneHQ = EarphoneAudioRoute.categoryOptions(for: .phoneBuiltIn(preferBluetoothHighQuality: true))
        XCTAssertTrue(phoneHQ.contains(.allowBluetoothA2DP))
        XCTAssertFalse(phoneHQ.contains(.allowBluetoothHFP))
        if #available(iOS 26.0, *) {
            XCTAssertTrue(phoneHQ.contains(.bluetoothHighQualityRecording))
        }

        // Graceful downgrade when iOS 26 HQ API is disabled/unavailable.
        let phoneHQDowngraded = EarphoneAudioRoute.categoryOptions(
            for: .phoneBuiltIn(preferBluetoothHighQuality: true),
            enableIOS26HighQuality: false
        )
        XCTAssertTrue(phoneHQDowngraded.contains(.allowBluetoothA2DP))
        XCTAssertFalse(phoneHQDowngraded.contains(.allowBluetoothHFP))
        if #available(iOS 26.0, *) {
            XCTAssertFalse(phoneHQDowngraded.contains(.bluetoothHighQualityRecording))
        }

        // Earphone mode with iOS 26 HQ enabled combines HQ with HFP fallback.
        let headsetHQ = EarphoneAudioRoute.categoryOptions(for: .headset(preferBluetoothHighQuality: true))
        XCTAssertTrue(headsetHQ.contains(.allowBluetoothHFP))
        if #available(iOS 26.0, *) {
            XCTAssertTrue(headsetHQ.contains(.bluetoothHighQualityRecording))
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

        XCTAssertFalse(EarphoneInputGate.matches(builtIn, expected: .headset))
        XCTAssertTrue(EarphoneInputGate.matches(hfp, expected: .headset))
        XCTAssertTrue(EarphoneInputGate.matches(btHQ, expected: .headset))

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
        var requestedTakeoverDevices: [CaptureDevice] = []
        runtime.onRequestWatchStop = { device in
            requestedTakeoverDevices.append(device)
            return WatchStopRequestResult(outcome: .queuedForOfflineWatch, targetSessionID: watchSession)
        }

        // Switching Watch -> iPhone when Watch is offline queues remote stop, warns clearly, and selects iPhone.
        await runtime.select(.phone)
        XCTAssertEqual(runtime.settings.device, .phone)
        XCTAssertEqual(requestedTakeoverDevices, [.phone])
        XCTAssertEqual(runtime.switchNotice?.tone, .warning)
        XCTAssertEqual(runtime.switchNotice?.symbol, CaptureDevice.phone.symbol)
        XCTAssertNotNil(runtime.watchActiveWarning)

        let phonePresentation = EarphoneStatusPresentation(runtime)
        XCTAssertEqual(phonePresentation.device, .phone)

        // Restored historical .stopped snapshot must NOT clear active warning or pending stop state.
        let stoppedSnapshot = try makeWatchSnapshot(
            libraryID: libraryID, sessionID: watchSession, revision: 2,
            activity: .stopped, capturedDuration: 10, sealedDuration: 10
        )
        runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: stoppedSnapshot, observedAt: nil, restored: true))
        XCTAssertNotNil(runtime.watchActiveWarning, "Restored historical .stopped status must not clear active warning")
        XCTAssertEqual(runtime.switchNotice?.tone, .warning)

        // When Watch reconnects live and reports .stopped, warning clears and confirmation notice updates.
        runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: stoppedSnapshot, observedAt: Date(), restored: false))
        XCTAssertNil(runtime.watchActiveWarning)
        XCTAssertEqual(runtime.switchNotice?.tone, .info)

        // Concurrent select(.watch) superseding an in-flight select(.phone) must not clobber Watch state or notice.
        var releaseWatchStop: CheckedContinuation<WatchStopRequestResult, Never>?
        runtime.onRequestWatchStop = { _ in
            await withCheckedContinuation { continuation in
                releaseWatchStop = continuation
            }
        }
        await runtime.select(.watch)
        let pendingPhoneSwitch = Task { @MainActor in
            await runtime.select(.phone)
        }
        while releaseWatchStop == nil {
            await Task.yield()
        }
        await runtime.select(.watch)
        releaseWatchStop?.resume(returning: WatchStopRequestResult(outcome: .queuedForOfflineWatch, targetSessionID: UUID()))
        await pendingPhoneSwitch.value
        XCTAssertEqual(runtime.settings.device, .watch)
        XCTAssertNil(runtime.watchActiveWarning, "Superseded switch must not set warning on Watch mode")
        XCTAssertEqual(runtime.switchNotice?.symbol, CaptureDevice.watch.symbol, "Superseded switch must not overwrite Watch notice")

        // Toggling iOS 26 HQ preference updates settings and emits user feedback.
        runtime.setPreferBluetoothHighQualityRecording(true)
        XCTAssertTrue(runtime.settings.preferBluetoothHighQualityRecording)
        XCTAssertNotNil(runtime.switchNotice)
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
                    throw EarphoneRouteError.headsetUnavailable
                }
            )
            XCTFail("Expected immediate failure on non-occupied error")
        } catch let err as EarphoneRouteError {
            XCTAssertEqual(err, .headsetUnavailable)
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
            preferHQ: Bool,
            hasHQ: Bool,
            hq: () throws -> Bool = { true },
            builtIn: () throws -> Bool = { true }
        ) throws -> (matched: Bool, hqTried: Bool, builtInTried: Bool) {
            var hqTried = false, builtInTried = false
            let matched = try EarphoneAudioRoute.negotiatePhoneBuiltInInput(
                preferHighQuality: preferHQ,
                hasHQPort: hasHQ,
                selectHQ: { hqTried = true; return try hq() },
                selectBuiltIn: { builtInTried = true; return try builtIn() }
            )
            return (matched, hqTried, builtInTried)
        }

        struct TransientBluetoothError: Error {}

        // 1. HQ disabled or no supported port goes straight to built-in mic without touching HQ.
        let off = try negotiate(preferHQ: false, hasHQ: true)
        XCTAssertEqual([off.matched, off.hqTried, off.builtInTried], [true, false, true])

        let noPort = try negotiate(preferHQ: true, hasHQ: false)
        XCTAssertEqual([noPort.matched, noPort.hqTried, noPort.builtInTried], [true, false, true])

        // 2. HQ enabled with supported H2 port succeeding stays on AirPods HQ.
        let hqSuccess = try negotiate(preferHQ: true, hasHQ: true)
        XCTAssertEqual([hqSuccess.matched, hqSuccess.hqTried, hqSuccess.builtInTried], [true, true, false])

        // 3. HQ timeout or transient error smoothly falls back to built-in mic.
        let hqTimeout = try negotiate(preferHQ: true, hasHQ: true, hq: { false })
        XCTAssertEqual([hqTimeout.matched, hqTimeout.hqTried, hqTimeout.builtInTried], [true, true, true])

        let hqError = try negotiate(preferHQ: true, hasHQ: true, hq: { throw TransientBluetoothError() })
        XCTAssertEqual([hqError.matched, hqError.hqTried, hqError.builtInTried], [true, true, true])

        // 4. Both HQ and built-in unavailable returns false so caller surfaces builtInMicrophoneUnavailable.
        let bothFailed = try negotiate(preferHQ: true, hasHQ: true, hq: { false }, builtIn: { false })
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
        var watchStopCalls: [CaptureDevice] = []
        runtime.onRequestWatchStop = { device in
            watchStopCalls.append(device)
            return WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil)
        }

        // 1. select(.phone) suspends inside begin() at onWillClaimAudioSession; select(.watch) supersedes it.
        let switchToPhone = Task { @MainActor in await runtime.select(.phone) }
        while claimGates.isEmpty { await Task.yield() }
        await runtime.select(.watch)
        XCTAssertEqual(runtime.status, .off, "Switching to Watch must immediately clear .starting status")
        claimGates.removeFirst().resume()
        await switchToPhone.value

        XCTAssertEqual(runtime.settings.device, .watch)
        XCTAssertFalse(runtime.isActive, "Superseded begin() must never commit a zombie session")
        XCTAssertEqual(runtime.status, .off)
        XCTAssertEqual(runtime.switchNotice?.symbol, CaptureDevice.watch.symbol)

        // 2. Re-selecting the already selected device is a clean no-op.
        let priorNoticeID = runtime.switchNotice?.id
        let priorStopCalls = watchStopCalls.count
        await runtime.select(.watch)
        XCTAssertEqual(runtime.switchNotice?.id, priorNoticeID)
        XCTAssertEqual(watchStopCalls.count, priorStopCalls)

        // 3. stop() arriving while select(.phone) is mid-begin() immediately resets status to .off and prevents commit.
        let secondPhoneSwitch = Task { @MainActor in await runtime.select(.phone) }
        while claimGates.isEmpty { await Task.yield() }
        await runtime.stop()
        XCTAssertEqual(runtime.status, .off)
        claimGates.removeFirst().resume()
        await secondPhoneSwitch.value

        XCTAssertEqual(runtime.settings.device, .phone)
        XCTAssertTrue(runtime.settings.earphoneStoppedByUser)
        XCTAssertFalse(runtime.isActive, "stop() during begin() must prevent committing a session")
        XCTAssertEqual(runtime.status, .off)

        // 4. Stale superseded begin() resuming while a newer device's begin() is .starting must NOT clobber status to .off.
        await runtime.select(.watch)
        let stalePhone = Task { @MainActor in await runtime.select(.phone) }
        while claimGates.count < 1 { await Task.yield() }
        let newerEarphone = Task { @MainActor in await runtime.select(.earphone) }
        while claimGates.count < 2 { await Task.yield() }
        XCTAssertEqual(runtime.status, .starting)

        let staleGate = claimGates.removeFirst()
        staleGate.resume()
        await stalePhone.value
        XCTAssertEqual(runtime.settings.device, .earphone)
        XCTAssertEqual(runtime.status, .starting, "Superseded begin() must never reset a newer begin()'s status to .off")

        await runtime.stop()
        claimGates.removeFirst().resume()
        await newerEarphone.value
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

        // 1. Unsupported/unconfirmed Watch stop on switch shows warning tone and watchActiveWarning.
        runtime.onRequestWatchStop = { _ in
            WatchStopRequestResult(outcome: .watchUnsupportedOrUnconfirmed, targetSessionID: oldWatchSession)
        }
        await runtime.select(.phone)
        XCTAssertEqual(runtime.switchNotice?.tone, .warning)
        XCTAssertNotNil(runtime.watchActiveWarning)

        // 2. Paused Watch status neither kills iPhone capture nor falsely clears pending warning.
        let pausedWatch = try makeWatchSnapshot(
            libraryID: libraryID, sessionID: oldWatchSession, revision: 3,
            activity: .paused, capturedDuration: 120, sealedDuration: 120
        )
        runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: pausedWatch, observedAt: Date(), restored: false))
        XCTAssertEqual(runtime.settings.device, .phone)
        XCTAssertNotNil(runtime.watchActiveWarning)

        // 3. Seed an active iPhone session started 30s ago; a pre-existing Watch session (capturedDuration 300s)
        //    reconnecting late must warn rather than kill iPhone capture.
        let now = Date()
        runtime.seedActiveSessionForTesting(startedAt: now.addingTimeInterval(-30))
        let olderWatchRecording = try makeWatchSnapshot(
            libraryID: libraryID, sessionID: UUID(), epochID: UUID(), revision: 4,
            sampledAt: now.addingTimeInterval(-1), activity: .recording,
            capturedDuration: 300, sealedDuration: 240, pendingChunkCount: 1, pendingBytes: 1024
        )
        runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: olderWatchRecording, observedAt: now, restored: false))
        XCTAssertEqual(runtime.settings.device, .phone, "Older Watch recording must not hijack active iPhone capture")
        XCTAssertTrue(runtime.isActive)
        XCTAssertNotNil(runtime.watchActiveWarning)

        // 4. A fresh Watch session started after iPhone capture (capturedDuration 4s vs 30s local uptime)
        //    auto-stops iPhone capture, switches active device back to Apple Watch, and posts an info notice.
        let freshWatchRecording = try makeWatchSnapshot(
            libraryID: libraryID, sessionID: freshWatchSession, epochID: UUID(), revision: 5,
            sampledAt: now.addingTimeInterval(-1), activity: .recording,
            capturedDuration: 4, sealedDuration: 0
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

        // 5. Toggling HQ preference to the same value is a no-op; toggling off/on replaces notice cleanly.
        runtime.setPreferBluetoothHighQualityRecording(true)
        let hqOnNotice = runtime.switchNotice
        XCTAssertNotNil(hqOnNotice)
        runtime.setPreferBluetoothHighQualityRecording(true)
        XCTAssertEqual(runtime.switchNotice?.id, hqOnNotice?.id)
        runtime.setPreferBluetoothHighQualityRecording(false)
        XCTAssertNotEqual(runtime.switchNotice?.id, hqOnNotice?.id)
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
        pendingBytes: Int64 = 0
    ) throws -> StatusSnapshot {
        try StatusSnapshot(
            sourceDeviceID: UUID(),
            sourceBuild: "200",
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
                pendingBytes: pendingBytes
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
