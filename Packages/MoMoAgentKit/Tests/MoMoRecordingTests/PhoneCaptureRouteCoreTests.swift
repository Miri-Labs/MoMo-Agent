import Foundation
import Testing
import MoMoContracts
@testable import MoMoRecording

struct PhoneCaptureRouteCoreTests {
    // MARK: - Axis 1 P0 #2, #3, #4: EarphoneInputGate Concurrency, Reset & Revision Fencing

    @Test func mediaServicesResetClearsInterruptedDeadlockAndQueuesEvent() {
        let gate = EarphoneInputGate()
        let builtIn = [EarphoneInputGate.InputPortSnapshot(portKind: .builtInMic, highQualityRecordingEnabled: false)]
        gate.setExpected(.phoneBuiltIn, matched: true)
        #expect(gate.allowsInput())

        gate.interruptionBegan()
        #expect(gate.interruptionActive)
        #expect(!gate.allowsInput())

        // mediaserverd crashes during an active interruption (interruptionEnded never arrives).
        gate.mediaServicesReset()
        #expect(!gate.interruptionActive, "mediaServicesReset must clear interruptionActive to avoid permanent deadlock")
        #expect(!gate.allowsInput())
        #expect(gate.expectedInput == .none)
        #expect(gate.takeEvents() == [.interruptionBegan, .mediaServicesReset])

        // Reconfiguration succeeds cleanly after reset.
        let obs = gate.beginObservation()
        #expect(gate.confirmExpected(.phoneBuiltIn, observation: obs, matched: EarphoneInputGate.matches(builtIn, expected: .phoneBuiltIn)))
        #expect(gate.allowsInput())
    }

    @Test func overlappingInterruptionsPreserveCausalOrderAndLockedGateState() {
        let gate = EarphoneInputGate()
        gate.setExpected(.phoneBuiltIn, matched: true)

        // Rapid CallKit / Siri / VoIP sequence: began -> ended -> began before MainActor drains.
        gate.interruptionBegan()
        gate.interruptionEnded(shouldResume: true)
        gate.interruptionBegan()

        #expect(gate.interruptionActive, "Second interruptionBegan must keep gate closed")
        #expect(!gate.allowsInput())
        #expect(gate.takeEvents() == [
            .interruptionBegan,
            .interruptionEnded(shouldResume: true),
            .interruptionBegan
        ])
        #expect(gate.takeEvents().isEmpty)
    }

    @Test func routeObservationRevisionFenceRejectsStaleConfigureConfirmation() {
        let gate = EarphoneInputGate()
        let hqPort = [EarphoneInputGate.InputPortSnapshot(portKind: .bluetoothHFP, highQualityRecordingEnabled: true)]
        let degradedPort = [EarphoneInputGate.InputPortSnapshot(portKind: .bluetoothHFP, highQualityRecordingEnabled: false)]

        // configureOnce samples revision `obs` and sees AirPods HQ matched.
        let obs = gate.beginObservation()
        let matched = EarphoneInputGate.matches(hqPort, expected: .phoneBuiltInOrBluetoothHQ)
        #expect(matched)

        // Before configureOnce commits, route drops to degraded HFP and routeChangeNotification commits it.
        let routeObs = gate.beginObservation()
        #expect(gate.commitRouteObservation(routeObs, ports: degradedPort))

        // Stale confirmExpected must be rejected by the revision fence!
        #expect(!gate.confirmExpected(.phoneBuiltInOrBluetoothHQ, observation: obs, matched: true))
        #expect(!gate.allowsInput())
    }

    @Test func concurrentInputGateStressTestMaintainsLockAndEventIntegrity() {
        let gate = EarphoneInputGate()
        let builtIn = [EarphoneInputGate.InputPortSnapshot(portKind: .builtInMic, highQualityRecordingEnabled: false)]
        let degraded = [EarphoneInputGate.InputPortSnapshot(portKind: .bluetoothHFP, highQualityRecordingEnabled: false)]

        DispatchQueue.concurrentPerform(iterations: 200) { idx in
            switch idx % 5 {
            case 0:
                gate.interruptionBegan()
            case 1:
                gate.interruptionEnded(shouldResume: true)
            case 2:
                gate.mediaServicesReset()
            case 3:
                let obs = gate.beginObservation()
                _ = gate.commitRouteObservation(obs, ports: idx % 2 == 0 ? builtIn : degraded)
            default:
                _ = gate.allowsInput()
                _ = gate.interruptionActive
            }
        }
        let events = gate.takeEvents()
        #expect(events.count == 120) // 40 began + 40 ended + 40 reset
        #expect(gate.takeEvents().isEmpty)
    }

    // MARK: - Axis 1 P0 #5: 48 kHz Large Tap Buffer Slicing (>8,192 frames)

    @available(macOS 15, iOS 18, watchOS 10, *)
    @Test func large48kHzTapBuffersSliceContiguouslyAndEncodeIntoAACSegment() throws {
        let sampleRate: Double = 48_000
        let totalFrames = 19_200 // 400ms at 48 kHz (typical iOS background audio tap buffer)
        var left = (0..<totalFrames).map { Float(sin(2.0 * .pi * 440.0 * Double($0) / sampleRate) * 0.25) }
        var right = (0..<totalFrames).map { Float(sin(2.0 * .pi * 440.0 * Double($0) / sampleRate) * 0.25) }

        let blocks: [CapturedAudioBlock] = left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                var ptrs: [UnsafeMutablePointer<Float>] = [lBuf.baseAddress!, rBuf.baseAddress!]
                return ptrs.withUnsafeMutableBufferPointer { channelPtrs in
                    sliceCaptureSamples(
                        channelPtrs.baseAddress!,
                        channelCount: 2,
                        frames: totalFrames,
                        sampleRate: sampleRate,
                        baseSampleTime: 100_000,
                        baseUptime: 500.0,
                        nowUptime: 500.5,
                        meter: false
                    )
                }
            }
        }

        #expect(blocks.count == 3)
        #expect(blocks.map(\.mono.count) == [8_192, 8_192, 2_816])
        #expect(blocks.map(\.sampleTime) == [100_000, 108_192, 116_384])
        #expect(blocks.allSatisfy { $0.normalizedLevel == 0 })
        #expect(abs(blocks[1].uptime - (500.0 + 8_192.0 / 48_000.0)) < 1e-9)

        // Feed 3 seconds of 19,200-frame 48 kHz buffers directly into real AACSegmentWriter.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoMoTapSlice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = try AACSegmentWriter(
            directory: dir,
            sessionID: UUID(),
            epochID: UUID(),
            sourceDeviceID: UUID(),
            sourceBuild: "test",
            sourceKind: .phone,
            inputSampleRate: sampleRate,
            targetSeconds: 60,
            wallClockAnchor: Date(timeIntervalSince1970: 1_800_000_000),
            timezoneOffset: 28_800
        )
        for _ in 0..<5 {
            for block in blocks {
                _ = try writer.append(block.mono)
            }
        }
        let chunks = try writer.finish()
        #expect(chunks.count == 1)
        #expect(chunks[0].envelope.manifest.sourceKind == .phone)
        #expect(chunks[0].envelope.manifest.byteCount > 0)
    }

    // MARK: - Occupied Microphone Retry Deterministic Policy

    @MainActor
    @Test func occupiedMicrophoneRetryHonorsAttemptsNonOccupiedAndCancellation() async throws {
        struct OccupiedErr: Error {}
        struct FatalErr: Error {}

        var attempts = 0
        var sleepCount = 0
        try await OccupiedMicrophoneRetry.run(
            maxAttempts: 4,
            retryDelay: .milliseconds(250),
            sleep: { _ in await MainActor.run { sleepCount += 1 } },
            isOccupied: { $0 is OccupiedErr },
            shouldContinue: { true },
            operation: {
                attempts += 1
                if attempts < 4 { throw OccupiedErr() }
            }
        )
        #expect(attempts == 4)
        #expect(sleepCount == 3)

        // Non-occupied error fails on attempt 1 without sleeping.
        var fatalAttempts = 0
        do {
            try await OccupiedMicrophoneRetry.run(
                maxAttempts: 4,
                sleep: { _ in Issue.record("Should not sleep on non-occupied error") },
                isOccupied: { $0 is OccupiedErr },
                shouldContinue: { true },
                operation: {
                    fatalAttempts += 1
                    throw FatalErr()
                }
            )
            Issue.record("Expected FatalErr")
        } catch is FatalErr {
            #expect(fatalAttempts == 1)
        }

        // Flipping shouldContinue false during sleep aborts with CancellationError.
        var keepGoing = true
        var abortAttempts = 0
        do {
            try await OccupiedMicrophoneRetry.run(
                maxAttempts: 4,
                sleep: { _ in await MainActor.run { keepGoing = false } },
                isOccupied: { $0 is OccupiedErr },
                shouldContinue: { keepGoing },
                operation: {
                    abortAttempts += 1
                    throw OccupiedErr()
                }
            )
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            #expect(abortAttempts == 1)
        }
    }

    // MARK: - PhoneAudioSessionLifecycle & System-Alert Interruption Preference

    @Test func phoneAudioSessionLifecycleAppliesOrderToleranceFallbackAndRollback() throws {
        struct AlertPrefError: Error {}
        struct UnsupportedHQError: Error {}
        struct OccupiedMicError: Error {}

        #expect(EarphoneRouteMode.phoneBuiltIn.prefersNoInterruptionsFromSystemAlerts)
        #expect(!EarphoneRouteMode.standby.prefersNoInterruptionsFromSystemAlerts)
        #expect(EarphoneRouteMode.phoneBuiltIn.expectedInput(highQualityEnabled: true) == .phoneBuiltInOrBluetoothHQ)
        #expect(EarphoneRouteMode.phoneBuiltIn.expectedInput(highQualityEnabled: false) == .phoneBuiltIn)
        #expect(EarphoneRouteMode.standby.expectedInput(highQualityEnabled: true) == .none)

        var trace: [String] = []
        func runActivate(
            mode: EarphoneRouteMode = .phoneBuiltIn,
            supportsHQ: Bool = true,
            isAborted: () -> Bool = { false },
            onCategory: (Bool) throws -> Void = { _ in },
            onNoAlerts: (Bool) throws -> Void = { _ in },
            onActive: () throws -> Void = {}
        ) throws -> (expected: EarphoneInputGate.ExpectedInput, highQualityEnabled: Bool) {
            trace.removeAll()
            return try PhoneAudioSessionLifecycle.activate(
                mode: mode,
                supportsHighQualityAPI: supportsHQ,
                isAborted: isAborted,
                isOccupied: { $0 is OccupiedMicError },
                setCategory: { enableHQ in
                    trace.append("cat(hq:\(enableHQ))")
                    try onCategory(enableHQ)
                },
                setPrefersNoInterruptions: { prefers in
                    trace.append("noAlerts(\(prefers))")
                    try onNoAlerts(prefers)
                },
                setActive: {
                    trace.append("active(true)")
                    try onActive()
                }
            )
        }

        // 1. iOS 26 active capture: category(HQ) -> prefersNoAlerts(true) -> setActive(true).
        let hq = try runActivate()
        #expect(hq.expected == .phoneBuiltInOrBluetoothHQ && hq.highQualityEnabled)
        #expect(trace == ["cat(hq:true)", "noAlerts(true)", "active(true)"])

        // 2. Pre-iOS 26 / plain A2DP still enables prefersNoAlerts(true).
        let plain = try runActivate(supportsHQ: false)
        #expect(plain.expected == .phoneBuiltIn && !plain.highQualityEnabled)
        #expect(trace == ["cat(hq:false)", "noAlerts(true)", "active(true)"])

        // 3. setPrefersNoInterruptions failure is best-effort: never blocks capture or downgrades HQ.
        let tolerant = try runActivate(onNoAlerts: { _ in throw AlertPrefError() })
        #expect(tolerant.expected == .phoneBuiltInOrBluetoothHQ && tolerant.highQualityEnabled)
        #expect(trace == ["cat(hq:true)", "noAlerts(true)", "active(true)"])

        // 4. HQ category failure falls back to A2DP + built-in mic while keeping prefersNoAlerts(true).
        let fallback = try runActivate(onCategory: { if $0 { throw UnsupportedHQError() } })
        #expect(fallback.expected == .phoneBuiltIn && !fallback.highQualityEnabled)
        #expect(trace == ["cat(hq:true)", "cat(hq:false)", "noAlerts(true)", "active(true)"])

        // 5. Occupied mic error skips HQ downgrade and rolls back prefersNoAlerts(false).
        #expect(throws: OccupiedMicError.self) {
            _ = try runActivate(onActive: { throw OccupiedMicError() })
        }
        #expect(trace == ["cat(hq:true)", "noAlerts(true)", "active(true)", "noAlerts(false)"])

        // 6. Abort during setCategory skips setPrefersNoInterruptions entirely (no redundant flip-flop).
        var abortedInCategory = false
        #expect(throws: CancellationError.self) {
            _ = try runActivate(
                isAborted: { abortedInCategory },
                onCategory: { _ in abortedInCategory = true }
            )
        }
        #expect(trace == ["cat(hq:true)"])

        // 7. Abort after setPrefersNoInterruptions(true) rolls back to false before throwing CancellationError.
        var abortedAfterPref = false
        #expect(throws: CancellationError.self) {
            _ = try runActivate(
                isAborted: { abortedAfterPref },
                onNoAlerts: { if $0 { abortedAfterPref = true } }
            )
        }
        #expect(trace == ["cat(hq:true)", "noAlerts(true)", "noAlerts(false)"])

        // 8. Fallback failure after HQ setActive(true) error still rolls back prefersNoAlerts(false) once.
        #expect(throws: UnsupportedHQError.self) {
            _ = try runActivate(onActive: { throw UnsupportedHQError() })
        }
        #expect(trace == [
            "cat(hq:true)", "noAlerts(true)", "active(true)",
            "cat(hq:false)", "noAlerts(true)", "active(true)",
            "noAlerts(false)"
        ])

        // 9. Standby keep-alive resets prefersNoAlerts(false) and never enables HQ.
        let standby = try runActivate(mode: .standby)
        #expect(standby.expected == .none && !standby.highQualityEnabled)
        #expect(trace == ["cat(hq:false)", "noAlerts(false)", "active(true)"])
    }

    @Test func phoneAudioSessionLifecycleDeactivateResetsAlertPreferenceBeforeDeactivating() throws {
        struct PrefError: Error {}
        struct InputError: Error {}

        var trace: [String] = []
        try PhoneAudioSessionLifecycle.deactivate(
            setPrefersNoInterruptions: { trace.append("noAlerts(\($0))") },
            clearPreferredInput: { trace.append("clearInput") },
            setInactive: { trace.append("active(false)") }
        )
        #expect(trace == ["noAlerts(false)", "clearInput", "active(false)"])

        // Even if resetting alert preference and clearing input throw, setInactive still runs.
        trace.removeAll()
        try PhoneAudioSessionLifecycle.deactivate(
            setPrefersNoInterruptions: {
                trace.append("noAlerts(\($0)):throw")
                throw PrefError()
            },
            clearPreferredInput: {
                trace.append("clearInput:throw")
                throw InputError()
            },
            setInactive: { trace.append("active(false)") }
        )
        #expect(trace == ["noAlerts(false):throw", "clearInput:throw", "active(false)"])

        // Reconfiguration path omits clearPreferredInput while still resetting alert preference.
        trace.removeAll()
        try PhoneAudioSessionLifecycle.deactivate(
            setPrefersNoInterruptions: { trace.append("noAlerts(\($0))") },
            setInactive: { trace.append("active(false)") }
        )
        #expect(trace == ["noAlerts(false)", "active(false)"])
    }
}
