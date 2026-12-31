import Foundation
import MoMoArchive
import MoMoContracts
import MoMoLink
import MoMoRecording

// MARK: - Deterministic Test Doubles for Real Production EarphoneCaptureRuntime

private struct FakeOccupiedError: Error {}
private struct FakeTransientError: LocalizedError {
    var errorDescription: String? { "transient route error" }
}

@MainActor
private final class FakeCaptureRoute: CaptureRouteControlling {
    let gate = EarphoneInputGate()
    private(set) var mode: EarphoneRouteMode?
    var snapshot = EarphoneRouteSnapshot(routeDescription: "in[builtInMic] out[builtInSpeaker]")
    var onEvent: (@MainActor (EarphoneRouteEvent) -> Void)?
    var onRouteChanged: (@MainActor () -> Void)?

    var permissionGranted = true
    var configurePlan: [Result<Void, any Error>] = []
    var configuredModes: [EarphoneRouteMode] = []
    var configuredRetryFlags: [Bool] = []
    var deactivateCount = 0
    var resetInterruptionCount = 0
    var onConfigure: (@MainActor (EarphoneRouteMode) async throws -> Void)?

    func isMicrophoneOccupied(_ error: any Error) -> Bool {
        error is FakeOccupiedError
    }

    func resetInterruption() {
        resetInterruptionCount += 1
        gate.resetInterruption()
    }

    func requestPermission() async throws {
        guard permissionGranted else { throw EarphoneRouteError.permissionDenied }
    }

    func configure(
        _ next: EarphoneRouteMode,
        retryIfOccupied: Bool,
        shouldContinue: (@MainActor () -> Bool)?
    ) async throws {
        mode = nil
        configuredModes.append(next)
        configuredRetryFlags.append(retryIfOccupied)
        try await OccupiedMicrophoneRetry.run(
            maxAttempts: retryIfOccupied ? 4 : 1,
            retryDelay: .milliseconds(1),
            sleep: { _ in },
            isOccupied: { $0 is FakeOccupiedError },
            shouldContinue: { [gate] in !gate.interruptionActive && (shouldContinue?() ?? true) },
            operation: { [self] in
                if let onConfigure {
                    try await onConfigure(next)
                }
                if !configurePlan.isEmpty {
                    let result = configurePlan.removeFirst()
                    switch result {
                    case .success: break
                    case .failure(let error): throw error
                    }
                }
            }
        )
        mode = next
        switch next {
        case .phoneBuiltIn:
            gate.setExpected(.phoneBuiltInOrBluetoothHQ, matched: true)
        case .standby:
            gate.setExpected(.none, matched: false)
        }
    }

    func deactivate() async throws {
        deactivateCount += 1
        mode = nil
        gate.setExpected(.none, matched: false)
    }

    func simulateInterruptionBegan() {
        gate.interruptionBegan()
        drainEvents()
    }

    func simulateInterruptionEnded(shouldResume: Bool = true) {
        gate.interruptionEnded(shouldResume: shouldResume)
        drainEvents()
    }

    func simulateMediaServicesReset() {
        gate.mediaServicesReset()
        drainEvents()
    }

    func simulateRouteChanged(_ next: EarphoneRouteSnapshot) {
        snapshot = next
        onRouteChanged?()
    }

    private func drainEvents() {
        for event in gate.takeEvents() {
            mode = nil
            onEvent?(event)
        }
    }
}

@MainActor
private final class FakeCaptureEngine: CaptureEngineRunning {
    var isRunning = false
    var onConfigurationChange: (@MainActor () -> Void)?
    var startCount = 0
    var stopCount = 0
    private var continuation: AsyncThrowingStream<CapturedAudioBlock, any Error>.Continuation?

    func start(inputAllowed: @escaping @Sendable () -> Bool) throws -> AudioCaptureInput {
        startCount += 1
        isRunning = true
        let pair = AsyncThrowingStream<CapturedAudioBlock, any Error>.makeStream(bufferingPolicy: .bufferingOldest(16))
        continuation = pair.continuation
        _ = inputAllowed
        return AudioCaptureInput(sampleRate: 16_000, blocks: pair.stream)
    }

    func emitSamples(frames: Int = 1_600, sampleTime: Int64 = 0, uptime: TimeInterval = 1.0) {
        let samples = (0..<frames).map { Float(sin(2.0 * .pi * 440.0 * Double($0) / 16_000.0) * 0.2) }
        continuation?.yield(CapturedAudioBlock(
            mono: samples,
            sampleTime: sampleTime,
            uptime: uptime,
            wallClock: Date(timeIntervalSince1970: 1_800_000_000 + uptime),
            normalizedLevel: 0.2
        ))
    }

    func finishStream(throwing error: any Error) {
        isRunning = false
        continuation?.finish(throwing: error)
        continuation = nil
    }

    func simulateConfigChangeStop() {
        isRunning = false
        onConfigurationChange?()
    }

    func stop() {
        stopCount += 1
        isRunning = false
        continuation?.finish()
        continuation = nil
    }
}

// MARK: - Assertions & Harness

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    if !condition() {
        fputs("FAIL (\(file):\(line)): \(message)\n", stderr)
        exit(1)
    }
}

@MainActor
private struct RuntimeHarness {
    let root: URL
    let deviceID = UUID()
    let store: RecordingStore
    let archive: ArchiveStore
    let settings: CaptureDeviceSettings
    let route: FakeCaptureRoute
    let runtime: EarphoneCaptureRuntime
    let defaultsSuite: String
    var createdEngines: [FakeCaptureEngine] = []
    var fakeUptime: TimeInterval = 100.0
    var fakeNow = Date(timeIntervalSince1970: 1_800_000_000)

    init(tag: String, startupTimeout: Duration = .seconds(3)) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoMoPhoneDirectChecks-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = root.appendingPathComponent("Earphone", isDirectory: true)
        store = try RecordingStore(rootURL: dir.appendingPathComponent("Ledger", isDirectory: true))
        archive = try ArchiveStore(rootURL: root.appendingPathComponent("Archive", isDirectory: true), receiverDeviceID: deviceID)
        defaultsSuite = "com.momoagent.macchecks.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        settings = CaptureDeviceSettings(defaults: defaults, libraryInstanceID: archive.libraryInstanceID)
        route = FakeCaptureRoute()
        let box = HarnessClockAndEngines()
        self.box = box
        runtime = EarphoneCaptureRuntime(
            store: store,
            archive: archive,
            deviceID: deviceID,
            sourceBuild: "test-mac",
            directory: dir,
            settings: settings,
            route: route,
            makeEngine: {
                let engine = FakeCaptureEngine()
                box.engines.append(engine)
                return engine
            },
            nowUptime: { box.uptime },
            nowDate: { box.now },
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) },
            startupTimeout: startupTimeout,
            schedulePoll: false
        )
    }

    let box: HarnessClockAndEngines

    func cleanup() {
        UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: root)
    }

    func settle() async {
        for _ in 0..<25 {
            await runtime.waitForPendingOperationsForTesting()
            await Task.yield()
        }
    }

    func makeWatchSnapshot(
        sessionID: UUID?,
        epochID: UUID? = nil,
        revision: Int64,
        sampledAt: Date,
        activity: WatchCaptureActivity,
        capturedDuration: TimeInterval,
        sealedDuration: TimeInterval = 0,
        captureLease: CaptureLease? = nil
    ) throws -> StatusSnapshot {
        let resolvedEpoch = activity == .recording ? (epochID ?? UUID()) : epochID
        let lastFrame: Int64? = activity == .recording ? Int64(max(1, capturedDuration * 16_000)) : nil
        let hz: Double? = activity == .recording ? 16_000 : nil
        return try StatusSnapshot(
            sourceDeviceID: UUID(),
            sourceBuild: "215",
            sourceStoreInstanceID: UUID(),
            revision: revision,
            sampledAt: sampledAt,
            payload: .watch(try WatchCaptureStatus(
                receiverLibraryInstanceID: archive.libraryInstanceID,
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
                captureLease: captureLease
            ))
        )
    }
}

@MainActor
private final class HarnessClockAndEngines {
    var engines: [FakeCaptureEngine] = []
    var uptime: TimeInterval = 100.0
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

// MARK: - Stress & Boundary Tests

@MainActor
@main
enum PhoneDirectCaptureRuntimeChecks {
    static func main() async {
        do {
            try await testCrashRecoverySalvagesUnsealedSpoolPCM()
            try await testStalePreStartInterruptionDoesNotDeadlock()
            try await testMediaServicesResetWhileInterruptedRecoversPromptly()
            try await testDiscontinuousInputDoesNotFlashFailedAndResumes()
            try await testMakeBeforeBreakRollbackAndMidSessionStandbyKeepAlive()
            try await testPermissionDeniedAndTimeoutRollBackWithoutMutatingLease()
            try await testColdStartForegroundNeverIncrementsLamportAndYieldsToNewerWatch()
            try await testSwitchBackAndStopPublishNilHolderLeaseForOfflineRecovery()
            try await testYieldDeactivatesAndEndWhileYieldedDoesNotDeactivate()
            try await testDeclarativeCaptureLeaseTakeoverTieBreakClockDriftAndReassert()
            try await testHotPlugHQWhileBusyConsumesPendingUpgrade()
            try await testPhoneImplicitHQFallbackDoesNotLoopEvenWithRouteFlicker()
            try await testLegacyEarphoneSettingMigratesToPhoneAndPreservesHQAcrossYield()
            try await testEngineConfigChangeTriggersImmediateRecovery()
            try await testRandomizedSwitchStopInterruptionLeaseChaos()
            print("PASS: all 15 real EarphoneCaptureRuntime macOS stress checks succeeded")
        } catch {
            fputs("FAIL: uncaught error: \(error)\n", stderr)
            exit(1)
        }
    }

    // 1. Axis 1 P0 #1: Crash/force-kill mid-chunk salvages Encoding/ PCM via CaptureSpool.recover
    static func testCrashRecoverySalvagesUnsealedSpoolPCM() async throws {
        let h = try RuntimeHarness(tag: "crash-recovery")
        defer { h.cleanup() }

        let oldSession = UUID()
        let oldEpoch = UUID()
        try await h.store.saveIntent(.recording, sessionID: oldSession)
        try await h.store.beginEpoch(sessionID: oldSession, epochID: oldEpoch, sourceDeviceID: h.deviceID)

        let encodingDir = h.root
            .appendingPathComponent("Earphone/Encoding", isDirectory: true)
            .appendingPathComponent(oldSession.uuidString, isDirectory: true)
            .appendingPathComponent(oldEpoch.uuidString, isDirectory: true)
        if #available(macOS 15, *) {
            let writer = try AACSegmentWriter(
                directory: encodingDir,
                sessionID: oldSession,
                epochID: oldEpoch,
                sourceDeviceID: h.deviceID,
                sourceBuild: "crash-test",
                sourceKind: .phone,
                inputSampleRate: 16_000,
                targetSeconds: 60,
                wallClockAnchor: h.box.now,
                timezoneOffset: 28_800
            )
            // Append 2 seconds of audio WITHOUT calling writer.finish() (simulates SIGKILL mid-chunk!)
            let samples = (0..<32_000).map { Float(sin(2.0 * .pi * 440.0 * Double($0) / 16_000.0) * 0.25) }
            for offset in stride(from: 0, to: samples.count, by: 4_000) {
                _ = try writer.append(Array(samples[offset..<(offset + 4_000)]))
            }
            // Drop writer without finishing; draft + shadow PCM remain on disk.
            _ = writer
        }

        var deliveredChunks: [UUID] = []
        h.runtime.onDelivered = { ids in deliveredChunks.append(contentsOf: ids) }

        await h.runtime.foreground()
        for _ in 0..<40 where deliveredChunks.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        check(!deliveredChunks.isEmpty, "Crash recovery must salvage unsealed PCM spool chunk and deliver it to ArchiveStore")
        let sealed = try await h.store.sealedDuration(sessionID: oldSession)
        check(sealed >= 1.5, "Recovered sealed duration should reflect salvaged 2s PCM, got \(sealed)")
    }

    // 2. Axis 1 P1 #7: Stale interruption while sessionID == nil must NOT deadlock first start
    static func testStalePreStartInterruptionDoesNotDeadlock() async throws {
        let h = try RuntimeHarness(tag: "stale-interruption")
        defer { h.cleanup() }

        h.route.simulateInterruptionBegan()
        check(h.route.gate.interruptionActive, "Gate should be interrupted prior to start")

        await h.runtime.select(.phone)
        await h.settle()

        check(!h.route.gate.interruptionActive, "begin() must reset stale pre-start interruption")
        check(h.runtime.isActive, "Runtime should be active")
        check(h.runtime.status == .recording, "Expected .recording, got \(h.runtime.status)")
        check(h.runtime.switchNotice?.symbol == CaptureDevice.phone.symbol && h.runtime.switchNotice?.detail == nil,
              "Normal iPhone switch notice should not include verbose explanatory detail")
    }

    // 3. Axis 1 P0 #2: mediaServicesWereReset during active interruption clears deadlock & recovers immediately
    static func testMediaServicesResetWhileInterruptedRecoversPromptly() async throws {
        let h = try RuntimeHarness(tag: "media-reset")
        defer { h.cleanup() }

        await h.runtime.select(.phone)
        await h.settle()
        check(h.runtime.status == .recording, "Expected initial .recording")

        h.route.simulateInterruptionBegan()
        await h.settle()
        check(h.runtime.status == .interrupted, "Expected .interrupted after interruptionBegan")
        check(h.route.gate.interruptionActive, "Gate should be interrupted")

        // mediaserverd crashes; no interruptionEnded ever arrives!
        h.route.simulateMediaServicesReset()
        await h.settle()

        check(!h.route.gate.interruptionActive, "mediaServicesReset must clear interruptionActive")
        check(h.runtime.status == .recording, "Expected prompt recovery to .recording without foreground(), got \(h.runtime.status)")
    }

    // 4. Axis 1 P1 #8: discontinuousInput (HQ <-> built-in mic clock shift) must NOT flash .failed
    static func testDiscontinuousInputDoesNotFlashFailedAndResumes() async throws {
        let h = try RuntimeHarness(tag: "discontinuous")
        defer { h.cleanup() }

        await h.runtime.select(.phone)
        await h.settle()
        check(h.runtime.status == .recording, "Expected .recording")
        let initialEngineCount = h.box.engines.count
        let activeEngine = h.box.engines.last!

        activeEngine.finishStream(throwing: AudioCaptureError.discontinuousInput)
        await h.settle()

        if case .failed(let msg) = h.runtime.status {
            check(false, "discontinuousInput must not surface .failed(\(msg))")
        }
        check(h.box.engines.count > initialEngineCount, "Runtime should seamlessly launch a new epoch after discontinuousInput")
        check(h.runtime.status == .recording, "Expected seamless recovery to .recording, got \(h.runtime.status)")
    }

    // 5. Make-before-Break rolls back select(.phone) on initial configure failure;
    //    mid-session .phoneBuiltIn failure on active phone still falls back to .standby keep-alive and retries.
    static func testMakeBeforeBreakRollbackAndMidSessionStandbyKeepAlive() async throws {
        let h = try RuntimeHarness(tag: "mbb-and-keepalive")
        defer { h.cleanup() }

        let watchLease = CaptureLease(holder: .watch, lamport: 5, writer: .watch)
        h.settings.applyMergedLease(watchLease, switchToWatch: true)
        var publishedLeases: [CaptureLease] = []
        h.runtime.onPublishCaptureLease = { lease, _ in
            publishedLeases.append(lease)
            return nil
        }

        // Part A: select(.phone) fails during configure(.phoneBuiltIn) -> Make-before-Break rolls back cleanly!
        h.route.configurePlan = [.failure(FakeTransientError())]
        await h.runtime.select(.phone)
        await h.settle()

        check(h.settings.device == .watch, "Make-before-Break failure must preserve .watch preference")
        check(h.settings.captureLease == watchLease, "Make-before-Break failure must NOT advance CaptureLease")
        check(publishedLeases.isEmpty, "Make-before-Break failure must NOT publish a phone claim to Watch")
        check(!h.runtime.isActive, "Failed select(.phone) must not leave an active session")
        check(h.runtime.switchNotice?.tone == .warning, "Failed select(.phone) must post warning notice")

        // Part B: Once select(.phone) succeeds, a later mid-session configure failure uses .standby keep-alive & retries.
        await h.runtime.select(.phone)
        await h.settle()
        check(h.settings.device == .phone && h.runtime.status == .recording, "Expected active .phone recording")
        check(h.settings.captureLease == CaptureLease(holder: .phone, lamport: 6, writer: .phone), "Expected lamport 6 phone claim")

        // Simulate mid-session engine stop + transient configure failure -> standby keep-alive -> retry recovery.
        h.route.configurePlan = [.failure(FakeTransientError()), .success(())]
        h.box.engines.last?.simulateConfigChangeStop()
        await h.settle()

        check(h.route.mode == .standby, "Mid-session failed .phoneBuiltIn must fall back to .standby keep-alive, got \(String(describing: h.route.mode))")
        check(h.box.engines.last?.isRunning == true, "Standby keep-alive engine must remain running so iOS does not suspend background app")

        h.box.uptime += 2.0
        h.runtime.tickForTesting()
        await h.settle()
        check(h.runtime.status == .recording, "Expected retry to recover to .recording, got \(h.runtime.status)")
        check(h.route.mode == .phoneBuiltIn, "Expected active phoneBuiltIn mode")
    }

    // 6. P0-2: Permission denied or startup timeout during select(.phone) preserves Watch & CaptureLease.
    static func testPermissionDeniedAndTimeoutRollBackWithoutMutatingLease() async throws {
        let h = try RuntimeHarness(tag: "perm-denied")
        defer { h.cleanup() }

        let initialLease = CaptureLease(holder: .watch, lamport: 3, writer: .watch)
        h.settings.applyMergedLease(initialLease, switchToWatch: true)
        h.route.permissionGranted = false
        var publishCalls = 0
        h.runtime.onPublishCaptureLease = { _, _ in
            publishCalls += 1
            return nil
        }

        await h.runtime.select(.phone)
        await h.settle()

        check(publishCalls == 0, "Denied mic permission must NOT publish a phone lease or stop Watch")
        check(h.settings.device == .watch, "Denied mic permission must keep settings.device == .watch")
        check(h.settings.captureLease == initialLease, "Denied mic permission must keep captureLease unchanged")
        check(!h.runtime.isActive, "iPhone session must not be active")
        if case .failed = h.runtime.status { } else {
            check(false, "Expected .failed status on permissionDenied, got \(h.runtime.status)")
        }
        check(h.runtime.switchNotice?.tone == .warning, "Must show .warning notice (not green .info) when start fails")

        // Startup timeout rollback check.
        let slow = try RuntimeHarness(tag: "startup-timeout", startupTimeout: .milliseconds(60))
        defer { slow.cleanup() }
        slow.settings.applyMergedLease(initialLease, switchToWatch: true)
        var slowPublishes = 0
        slow.runtime.onPublishCaptureLease = { _, _ in slowPublishes += 1; return nil }
        slow.route.onConfigure = { _ in
            try await Task.sleep(for: .seconds(5))
        }
        await slow.runtime.select(.phone)
        await slow.settle()
        check(slowPublishes == 0, "Startup timeout must NOT publish phone lease")
        check(slow.settings.device == .watch, "Startup timeout must preserve .watch")
        check(slow.settings.captureLease == initialLease, "Startup timeout must preserve CaptureLease")
        check(!slow.runtime.isActive, "Startup timeout must roll back session")
        check(slow.runtime.switchNotice?.tone == .warning, "Startup timeout must show warning notice")
    }

    // 7. P0-1a: Cold-start foreground() auto-resume never increments lamport; newer Watch preempts before or after launch.
    static func testColdStartForegroundNeverIncrementsLamportAndYieldsToNewerWatch() async throws {
        // Part A: Restored Watch applicationContext with higher lamport arrives before foreground() -> mic never opens.
        let h1 = try RuntimeHarness(tag: "cold-preempt")
        defer { h1.cleanup() }
        h1.settings.applyMergedLease(CaptureLease(holder: .phone, lamport: 5, writer: .phone), switchToWatch: false)
        h1.settings.select(.phone)

        let newerWatchSnap = try h1.makeWatchSnapshot(
            sessionID: UUID(),
            revision: 2,
            sampledAt: h1.box.now,
            activity: .recording,
            capturedDuration: 20,
            captureLease: CaptureLease(holder: .watch, lamport: 6, writer: .watch)
        )
        h1.runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: newerWatchSnap, observedAt: nil, restored: true))
        await h1.runtime.foreground()
        await h1.settle()

        check(h1.settings.device == .watch, "Restored newer Watch lease must switch settings to .watch before foreground()")
        check(!h1.runtime.isActive, "Cold-start iPhone must NOT open microphone when restored Watch lease is newer")
        check(h1.settings.captureLease == CaptureLease(holder: .watch, lamport: 6, writer: .watch), "Lease must converge to Watch L=6")

        // Part B: Watch was offline during cold start -> foreground() resumes at L=5 WITHOUT incrementing lamport;
        // when Watch reconnects with L=6, 6 > 5 immediately stops iPhone!
        let h2 = try RuntimeHarness(tag: "cold-no-bump")
        defer { h2.cleanup() }
        let persisted = CaptureLease(holder: .phone, lamport: 5, writer: .phone)
        h2.settings.applyMergedLease(persisted, switchToWatch: false)
        h2.settings.select(.phone)
        var published: [CaptureLease] = []
        h2.runtime.onPublishCaptureLease = { lease, _ in
            published.append(lease)
            return nil
        }

        await h2.runtime.foreground()
        await h2.settle()
        check(h2.runtime.status == .recording, "Expected cold-start foreground() auto-resume to .recording")
        check(h2.settings.captureLease == persisted, "foreground() auto-resume MUST NOT increment CaptureLease.lamport")
        check(published == [persisted], "foreground() should republish persisted L=5 lease without incrementing")

        // Now Watch reconnects with L=6 -> Phone immediately yields!
        h2.runtime.handleWatchStatusObservation(WatchStatusObservation(
            snapshot: newerWatchSnap,
            observedAt: h2.box.now,
            restored: false
        ))
        await h2.settle()
        check(h2.settings.device == .watch, "Watch L=6 must immediately preempt cold-resumed Phone L=5")
        check(!h2.runtime.isActive, "Phone must stop recording upon receiving Watch L=6")
    }

    // 8. P0-3: Rapid offline select(.phone) -> select(.watch) / stop() advances lease to (L+1, nil, .phone),
    //    overwriting applicationContext so Watch never receives an orphan stop.
    static func testSwitchBackAndStopPublishNilHolderLeaseForOfflineRecovery() async throws {
        let h = try RuntimeHarness(tag: "offline-toggle-lease")
        defer { h.cleanup() }

        h.settings.applyMergedLease(CaptureLease(holder: .watch, lamport: 5, writer: .watch), switchToWatch: true)
        var published: [(CaptureLease, Bool)] = []
        h.runtime.onPublishCaptureLease = { lease, awaitReply in
            published.append((lease, awaitReply))
            return nil
        }

        await h.runtime.select(.phone)
        await h.settle()
        check(h.settings.captureLease == CaptureLease(holder: .phone, lamport: 6, writer: .phone), "Expected L=6 .phone")
        check(published.last?.0 == CaptureLease(holder: .phone, lamport: 6, writer: .phone) && published.last?.1 == true,
              "Claiming phone must publish L=6 with awaitPeerReply=true")

        await h.runtime.select(.watch)
        await h.settle()
        check(h.settings.captureLease == CaptureLease(holder: nil, lamport: 7, writer: .phone), "Switching back to Watch must write (7, nil, .phone)")
        check(published.last?.0 == CaptureLease(holder: nil, lamport: 7, writer: .phone) && published.last?.1 == false,
              "Release must publish (7, nil, .phone) to overwrite applicationContext")

        await h.runtime.select(.phone)
        await h.settle()
        check(h.settings.captureLease == CaptureLease(holder: .phone, lamport: 8, writer: .phone), "Expected L=8 .phone")

        await h.runtime.stop()
        await h.settle()
        check(h.settings.captureLease == CaptureLease(holder: nil, lamport: 9, writer: .phone), "Stopping phone must write (9, nil, .phone)")
        check(published.last?.0 == CaptureLease(holder: nil, lamport: 9, writer: .phone), "stop() must publish nil-holder lease")
    }

    // 9. Axis 1 P1 #10: Yield deactivates route; end() while yielded does NOT deactivate again;
    //    in-app audio yield NEVER releases CaptureLease!
    static func testYieldDeactivatesAndEndWhileYieldedDoesNotDeactivate() async throws {
        let h = try RuntimeHarness(tag: "yield-deactivate")
        defer { h.cleanup() }

        await h.runtime.select(.phone)
        await h.settle()
        let activeLease = h.settings.captureLease
        check(activeLease.holder == .phone, "Phone should hold CaptureLease")
        check(h.route.deactivateCount == 0, "No deactivate before yield")

        let lease = await h.runtime.acquireAudioSessionLease()
        check(h.route.deactivateCount == 1, "Yield shutdown must deactivate route so lease holder owns clean session")
        check(h.route.mode == nil, "Route mode must be nil while yielded")
        check(h.settings.captureLease == activeLease, "In-app audio yield must NOT release CaptureLease")

        // Switch to Watch while another owner (e.g. Playback / Voiceprint) holds the lease.
        await h.runtime.select(.watch)
        await h.settle()
        check(h.route.deactivateCount == 1, "end() while yielded must NOT deactivate AVAudioSession out from under active lease holder")

        h.runtime.releaseAudioSessionLease(lease)
        check(!h.runtime.isAudioSessionYielded, "Lease should clear cleanly")
    }

    // 10. Declarative CaptureLease: stale Watch snapshot reasserts Phone win; ±10 min clock drift & paused resume
    //     take over immediately; offline equal-Lamport concurrent start awards Watch deterministically.
    static func testDeclarativeCaptureLeaseTakeoverTieBreakClockDriftAndReassert() async throws {
        let h = try RuntimeHarness(tag: "lease-takeover-tiebreak")
        defer { h.cleanup() }

        let oldWatchLease = CaptureLease(holder: .watch, lamport: 5, writer: .watch)
        h.settings.applyMergedLease(oldWatchLease, switchToWatch: true)
        var published: [CaptureLease] = []
        h.runtime.onPublishCaptureLease = { lease, _ in
            published.append(lease)
            return nil
        }

        await h.runtime.select(.phone)
        await h.settle()
        check(h.settings.captureLease == CaptureLease(holder: .phone, lamport: 6, writer: .phone), "Expected L=6 .phone")
        let t0 = h.box.now

        // 1. Stale Watch snapshot (L=5 < 6) never kills Phone, and reasserts Phone's winning L=6 lease.
        let countBeforeStale = published.count
        let staleW1 = try h.makeWatchSnapshot(
            sessionID: UUID(),
            revision: 1,
            sampledAt: t0,
            activity: .recording,
            capturedDuration: 15,
            captureLease: oldWatchLease
        )
        h.runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: staleW1, observedAt: t0, restored: false))
        await h.settle()
        check(h.settings.device == .phone && h.runtime.isActive, "Stale L=5 Watch snapshot must NOT kill L=6 Phone")
        check(published.count > countBeforeStale && published.last == CaptureLease(holder: .phone, lamport: 6, writer: .phone),
              "Receiving stale Watch claim must reassert winning L=6 Phone lease")

        // 2. Offline concurrent start at IDENTICAL lamport (6, .watch, .watch) vs (6, .phone, .phone)
        //    with -10 minute Watch clock drift -> Watch wins tie-break deterministically!
        let concurrentWatch = try h.makeWatchSnapshot(
            sessionID: UUID(),
            revision: 2,
            sampledAt: t0.addingTimeInterval(-600), // Watch clock 10 minutes slow!
            activity: .recording,
            capturedDuration: 3,
            captureLease: CaptureLease(holder: .watch, lamport: 6, writer: .watch)
        )
        h.runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: concurrentWatch, observedAt: t0, restored: false))
        await h.settle()
        check(h.settings.device == .watch && !h.runtime.isActive, "Equal-lamport concurrent tie-break must award Watch regardless of clock drift")
        check(h.runtime.switchNotice?.symbol == CaptureDevice.watch.symbol, "Expected Watch switch notice on tie-break")
        check(h.runtime.switchNotice?.detail?.contains("保留 Apple Watch 录音") == true, "Tie-break notice should explain Watch was preserved")

        // 3. Switch back to Phone (L=7), then Watch resumes a 10-minute paused session (L=8, capturedDuration=600s)
        //    1 second later with +10 minute clock skew -> Watch takes over immediately (zero 3s blind spot!).
        await h.runtime.select(.phone)
        await h.settle()
        check(h.settings.captureLease == CaptureLease(holder: .phone, lamport: 7, writer: .phone), "Expected L=7 .phone")

        let resumedOldWatchSession = try h.makeWatchSnapshot(
            sessionID: UUID(),
            revision: 3,
            sampledAt: t0.addingTimeInterval(600), // Watch clock 10 minutes fast!
            activity: .recording,
            capturedDuration: 600, // 10-minute paused session resumed!
            captureLease: CaptureLease(holder: .watch, lamport: 8, writer: .watch)
        )
        h.runtime.handleWatchStatusObservation(WatchStatusObservation(snapshot: resumedOldWatchSession, observedAt: t0.addingTimeInterval(1), restored: false))
        await h.settle()
        check(h.settings.device == .watch && !h.runtime.isActive, "Resumed 10m Watch session (L=8) must take over within 1s regardless of duration or clock skew")

        // 4. Inline single-RTT tie-break reply from onPublishCaptureLease (L=9 .watch vs L=9 .phone)
        //    must yield Phone immediately on the same turn even without an async WatchConnectivity callback.
        let rttWatchWin = try h.makeWatchSnapshot(
            sessionID: UUID(),
            revision: 4,
            sampledAt: t0.addingTimeInterval(2),
            activity: .recording,
            capturedDuration: 2,
            captureLease: CaptureLease(holder: .watch, lamport: 9, writer: .watch)
        )
        h.runtime.onPublishCaptureLease = { lease, awaitReply in
            published.append(lease)
            return awaitReply ? rttWatchWin : nil
        }
        await h.runtime.select(.phone)
        await h.settle()
        check(h.settings.device == .watch && !h.runtime.isActive, "Inline RTT Watch tie-break reply must yield Phone immediately")
        check(h.settings.captureLease == CaptureLease(holder: .watch, lamport: 9, writer: .watch), "Lease must converge to Watch L=9")
        check(h.runtime.switchNotice?.detail?.contains("保留 Apple Watch 录音") == true, "Inline RTT tie-break must show Watch-preserved notice")
    }

    // 11. Axis 1 P2 #16: AirPods HQ hot-plugged while busy consumes pendingHQUpgrade once idle (implicitly, no toggle)
    static func testHotPlugHQWhileBusyConsumesPendingUpgrade() async throws {
        let h = try RuntimeHarness(tag: "hq-hotplug")
        defer { h.cleanup() }

        var gateCont: CheckedContinuation<Void, Never>?
        var firstConfigure = true
        h.route.onConfigure = { _ in
            if firstConfigure {
                firstConfigure = false
                await withCheckedContinuation { gateCont = $0 }
            }
        }

        let switchTask = Task { await h.runtime.select(.phone) }
        while gateCont == nil { await Task.yield() }

        // AirPods Pro 2 hot-plugs while first configure is still in flight (`pendingOperations == 1`)!
        h.route.simulateRouteChanged(EarphoneRouteSnapshot(
            connectedHeadsetName: "AirPods Pro",
            isBluetoothHighQualityActive: false,
            hasSupportedBluetoothHighQualityInput: true,
            routeDescription: "in[builtInMic] available[builtInMic,AirPodsHQ]"
        ))

        // Finish first configure (built-in fallback); pendingHQUpgrade must automatically trigger a 2nd configure!
        let countBeforeResume = h.route.configuredModes.count
        h.route.onConfigure = { _ in
            h.route.snapshot = EarphoneRouteSnapshot(
                connectedHeadsetName: "AirPods Pro",
                isBluetoothHighQualityActive: true,
                hasSupportedBluetoothHighQualityInput: true,
                activeBluetoothHighQualityInputName: "AirPods Pro",
                routeDescription: "in[AirPodsHQ]"
            )
        }
        gateCont?.resume()
        await switchTask.value
        await h.settle()

        check(h.route.configuredModes.count > countBeforeResume, "Hot-plugged HQ AirPods while busy must trigger pendingHQUpgrade once idle")
        check(h.runtime.isBluetoothHighQualityActive, "Expected HQ active after consuming pendingHQUpgrade")
    }

    // 12. Phone mode: HQ negotiation failure silently falls back to built-in mic without retry loop (even with configure-time route flicker)
    static func testPhoneImplicitHQFallbackDoesNotLoopEvenWithRouteFlicker() async throws {
        let h = try RuntimeHarness(tag: "phone-hq-fallback-noloop")
        defer { h.cleanup() }

        h.route.snapshot = EarphoneRouteSnapshot(
            connectedHeadsetName: "AirPods Pro",
            isBluetoothHighQualityActive: false,
            hasSupportedBluetoothHighQualityInput: true,
            routeDescription: "in[builtInMic] out[bluetoothA2DP] available[builtInMic,AirPodsHQ]"
        )
        // Simulate setActive(false)/setCategory flickering availableInputs for the same headset
        // while HQ negotiation times out and silently falls back to iPhone built-in mic.
        h.route.onConfigure = { _ in
            h.route.simulateRouteChanged(EarphoneRouteSnapshot(
                connectedHeadsetName: "AirPods Pro",
                isBluetoothHighQualityActive: false,
                hasSupportedBluetoothHighQualityInput: false,
                routeDescription: "in[builtInMic] out[bluetoothA2DP] available[builtInMic]"
            ))
            h.route.simulateRouteChanged(EarphoneRouteSnapshot(
                connectedHeadsetName: "AirPods Pro",
                isBluetoothHighQualityActive: false,
                hasSupportedBluetoothHighQualityInput: true,
                routeDescription: "in[builtInMic] out[bluetoothA2DP] available[builtInMic,AirPodsHQ]"
            ))
        }

        await h.runtime.select(.phone)
        await h.settle()

        check(h.runtime.status == .recording, "Expected .recording on built-in mic fallback, got \(h.runtime.status)")
        check(!h.runtime.isBluetoothHighQualityActive, "HQ should remain inactive after fallback")
        check(h.route.configuredModes == [.phoneBuiltIn], "Configure-time availableInputs flicker must NOT loop retries, got \(h.route.configuredModes)")

        // Subsequent polls and identical routeChanges must not churn configure().
        for _ in 0..<5 {
            h.box.uptime += 1.0
            h.runtime.tickForTesting()
            await h.settle()
        }
        check(h.route.configuredModes == [.phoneBuiltIn], "Expected zero retry churn on built-in fallback, got \(h.route.configuredModes)")

        // Switching to a different HQ headset lifts fallback and upgrades cleanly.
        h.route.onConfigure = { _ in
            h.route.snapshot = EarphoneRouteSnapshot(
                connectedHeadsetName: "AirPods 4",
                isBluetoothHighQualityActive: true,
                hasSupportedBluetoothHighQualityInput: true,
                activeBluetoothHighQualityInputName: "AirPods 4",
                routeDescription: "in[AirPodsHQ] out[bluetoothA2DP] hq=1"
            )
        }
        h.route.simulateRouteChanged(EarphoneRouteSnapshot(
            connectedHeadsetName: "AirPods 4",
            isBluetoothHighQualityActive: false,
            hasSupportedBluetoothHighQualityInput: true,
            routeDescription: "in[builtInMic] out[bluetoothA2DP] available[builtInMic,AirPodsHQ]"
        ))
        await h.settle()

        check(h.runtime.isBluetoothHighQualityActive, "New headset must lift hqFallbackActive and upgrade to HQ")
        check(h.route.configuredModes.count == 2, "Expected exactly one upgrade configure for new headset, got \(h.route.configuredModes)")

        // Cold-start select(.phone) with AirPods ALREADY connected and a single configure-time routeChange
        // (without an availableInputs=false flicker) must still treat the headset as pre-existing and avoid a 2nd configure.
        let cold = try RuntimeHarness(tag: "phone-hq-cold-preconnected")
        defer { cold.cleanup() }
        cold.route.snapshot = EarphoneRouteSnapshot(
            connectedHeadsetName: "AirPods Pro",
            isBluetoothHighQualityActive: false,
            hasSupportedBluetoothHighQualityInput: true,
            routeDescription: "in[builtInMic] out[bluetoothA2DP] available[builtInMic,AirPodsHQ]"
        )
        cold.route.onConfigure = { _ in
            cold.route.simulateRouteChanged(EarphoneRouteSnapshot(
                connectedHeadsetName: "AirPods Pro",
                isBluetoothHighQualityActive: false,
                hasSupportedBluetoothHighQualityInput: true,
                routeDescription: "in[builtInMic] out[bluetoothA2DP] available[builtInMic,AirPodsHQ]"
            ))
        }
        await cold.runtime.select(.phone)
        await cold.settle()
        check(cold.route.configuredModes == [.phoneBuiltIn],
              "Pre-connected AirPods at cold start must not trigger spurious 2nd configure, got \(cold.route.configuredModes)")
    }

    // 13. Legacy "earphone" setting auto-migrates to .phone and preserves AirPods HQ across audio lease yield/reclaim
    static func testLegacyEarphoneSettingMigratesToPhoneAndPreservesHQAcrossYield() async throws {
        let suite = "com.momoagent.macchecks.migrate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("earphone", forKey: CaptureDeviceSettings.deviceKey)

        let migrated = CaptureDeviceSettings(defaults: defaults)
        check(migrated.device == .phone, "Legacy 'earphone' preference must migrate to .phone")
        check(defaults.string(forKey: CaptureDeviceSettings.deviceKey) == CaptureDevice.phone.rawValue,
              "Migrated preference must persist 'phone' in UserDefaults")

        let h = try RuntimeHarness(tag: "phone-hq-yield")
        defer { h.cleanup() }
        h.route.onConfigure = { mode in
            if mode == .phoneBuiltIn {
                h.route.snapshot = EarphoneRouteSnapshot(
                    connectedHeadsetName: "AirPods Pro",
                    isBluetoothHighQualityActive: true,
                    hasSupportedBluetoothHighQualityInput: true,
                    activeBluetoothHighQualityInputName: "AirPods Pro",
                    routeDescription: "in[AirPodsHQ] out[bluetoothA2DP] hq=1"
                )
            }
        }
        await h.runtime.select(.phone)
        await h.settle()
        check(h.runtime.isBluetoothHighQualityActive, "Expected HQ active on AirPods Pro")
        check(h.runtime.activeInputDisplayName.contains("AirPods Pro"), "Expected AirPods Pro in active input display name")

        // Yielding audio session drops HQ via routeChange while yielded; reclaiming must restore HQ without false fallback lock.
        let lease = await h.runtime.acquireAudioSessionLease()
        h.route.simulateRouteChanged(EarphoneRouteSnapshot(
            connectedHeadsetName: "AirPods Pro",
            isBluetoothHighQualityActive: false,
            hasSupportedBluetoothHighQualityInput: true,
            routeDescription: "in[builtInMic] out[bluetoothA2DP] available[builtInMic,AirPodsHQ]"
        ))
        h.runtime.releaseAudioSessionLease(lease)
        await h.settle()
        check(h.route.mode == .phoneBuiltIn && h.runtime.isBluetoothHighQualityActive,
              "Reclaiming audio session after yield must restore AirPods HQ")

        // Disconnecting AirPods cleanly falls back to iPhone built-in mic without error.
        h.route.simulateRouteChanged(EarphoneRouteSnapshot(
            connectedHeadsetName: nil,
            isBluetoothHighQualityActive: false,
            hasSupportedBluetoothHighQualityInput: false,
            activeBluetoothHighQualityInputName: nil,
            routeDescription: "in[builtInMic] out[builtInSpeaker]"
        ))
        await h.settle()
        check(h.runtime.status == .recording, "Disconnecting AirPods must continue recording on iPhone built-in mic")
        check(!h.runtime.isBluetoothHighQualityActive, "HQ flag must clear after AirPods disconnect")
    }

    // 14. Axis 1 P1 #13: AVAudioEngineConfigurationChange triggers immediate recovery without poll tick
    static func testEngineConfigChangeTriggersImmediateRecovery() async throws {
        let h = try RuntimeHarness(tag: "engine-config-change")
        defer { h.cleanup() }

        await h.runtime.select(.phone)
        await h.settle()
        check(h.runtime.status == .recording, "Expected .recording")
        let countBefore = h.box.engines.count

        h.box.engines.last?.simulateConfigChangeStop()
        await h.settle()

        check(h.box.engines.count > countBefore, "Engine configuration change must rebuild capture engine immediately without poll tick")
        check(h.runtime.status == .recording, "Expected .recording after config change recovery")
    }

    // 15. Randomized 20-iteration switch / stop / interruption / mediaReset / lease chaos stress test
    static func testRandomizedSwitchStopInterruptionLeaseChaos() async throws {
        let h = try RuntimeHarness(tag: "chaos")
        defer { h.cleanup() }

        h.route.snapshot = EarphoneRouteSnapshot(
            connectedHeadsetName: "AirPods Pro",
            hasSupportedBluetoothHighQualityInput: true,
            routeDescription: "in[builtInMic] available[builtInMic,AirPodsHQ]"
        )

        var activeLeases: [UUID] = []
        for step in 0..<20 {
            h.box.uptime += 1.5
            h.box.now = h.box.now.addingTimeInterval(1.5)
            switch step % 7 {
            case 0:
                await h.runtime.select(.phone)
            case 1:
                h.route.simulateInterruptionBegan()
                h.route.simulateInterruptionEnded(shouldResume: true)
            case 2:
                let lease = await h.runtime.acquireAudioSessionLease()
                activeLeases.append(lease)
            case 3:
                await h.runtime.select(.watch)
            case 4:
                h.route.simulateMediaServicesReset()
            case 5:
                if let lease = activeLeases.popLast() {
                    h.runtime.releaseAudioSessionLease(lease)
                }
            default:
                await h.runtime.stop()
                await h.runtime.start()
            }
            await h.settle()
        }

        for lease in activeLeases {
            h.runtime.releaseAudioSessionLease(lease)
        }
        await h.runtime.select(.watch)
        await h.settle()

        check(!h.runtime.isActive, "No zombie session after chaos loop")
        check(!h.runtime.isAudioSessionYielded, "No leaked audio leases after chaos loop")
        check(h.runtime.status == .off, "Expected clean .off status after chaos loop, got \(h.runtime.status)")
    }
}
