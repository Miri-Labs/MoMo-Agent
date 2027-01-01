import Foundation
import Testing
import MoMoArchive
import MoMoRecording
@testable import MoMoAgent

@Suite("Phone Onboarding Flow & State")
struct OnboardingFlowTests {
    private func makeTempAgentDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-onboarding-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("SetupStep preserves backward compatibility with legacy onboarding.json values")
    func setupStepBackwardCompatibility() throws {
        let cases: [(String, PhoneRemoteAgent.SetupStep)] = [
            ("\"welcome\"", .welcome),
            ("\"connect\"", .connect),
            ("\"voice\"", .voice),
            ("\"device\"", .device),
            ("\"completed\"", .completed),
            ("\"deferred\"", .deferred),
        ]
        for (rawJSON, expected) in cases {
            let decoded = try JSONDecoder().decode(PhoneRemoteAgent.SetupStep.self, from: Data(rawJSON.utf8))
            #expect(decoded == expected)
        }
    }

    @Test("PhoneRemoteAgent.isOnboardingIncomplete and mid-onboarding crash recovery handle all persisted steps")
    @MainActor
    func setupStepLifecycleAndCrashRecovery() throws {
        let root = try makeTempAgentDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        func makeAgent(sub: String, persistedStep: String?) throws -> PhoneRemoteAgent {
            let dir = root.appendingPathComponent(sub, isDirectory: true)
            let remoteDir = dir.appendingPathComponent("remote", isDirectory: true)
            try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
            if let persistedStep {
                try Data(persistedStep.utf8).write(to: remoteDir.appendingPathComponent("onboarding.json"))
            }
            let deviceID = UUID()
            let archive = try ArchiveStore(rootURL: dir.appendingPathComponent("archive", isDirectory: true), receiverDeviceID: deviceID)
            return try PhoneRemoteAgent(directory: remoteDir, archive: archive, deviceID: deviceID)
        }

        // Fresh install starts at .welcome and requires onboarding.
        let fresh = try makeAgent(sub: "fresh", persistedStep: nil)
        #expect(fresh.setupStep == .welcome)
        #expect(fresh.isOnboardingIncomplete == true)

        // Killing mid-connect resumes at .connect without replaying Welcome.
        let midConnect = try makeAgent(sub: "mid-connect", persistedStep: "\"connect\"")
        #expect(midConnect.setupStep == .connect)
        #expect(midConnect.isOnboardingIncomplete == true)

        // Orphaned .voice / .device without an active store recovers cleanly back to .connect.
        let orphanedVoice = try makeAgent(sub: "orphan-voice", persistedStep: "\"voice\"")
        #expect(orphanedVoice.setupStep == .connect)
        #expect(orphanedVoice.isOnboardingIncomplete == true)

        let orphanedDevice = try makeAgent(sub: "orphan-device", persistedStep: "\"device\"")
        #expect(orphanedDevice.setupStep == .connect)
        #expect(orphanedDevice.isOnboardingIncomplete == true)

        // Existing completed or legacy deferred users bypass onboarding completely.
        let completed = try makeAgent(sub: "completed", persistedStep: "\"completed\"")
        #expect(completed.setupStep == .completed)
        #expect(completed.isOnboardingIncomplete == false)

        let deferred = try makeAgent(sub: "deferred", persistedStep: "\"deferred\"")
        #expect(deferred.setupStep == .deferred)
        #expect(deferred.isOnboardingIncomplete == false)

        // Advancing steps persists and updates isOnboardingIncomplete accurately.
        fresh.advanceSetup(.connect)
        #expect(fresh.isOnboardingIncomplete == true)
        fresh.advanceSetup(.voice)
        #expect(fresh.isOnboardingIncomplete == true)
        fresh.advanceSetup(.device)
        #expect(fresh.isOnboardingIncomplete == true)
        fresh.advanceSetup(.completed)
        #expect(fresh.isOnboardingIncomplete == false)
    }

    @Test("Reconnect mode requires a new completionGeneration while onboarding accepts existing store")
    @MainActor
    func connectStageResolutionForOnboardingAndReconnect() {
        // Reconnect must NOT treat the pre-existing store as freshly paired.
        #expect(PhoneConnectionFlow.isConnectedForFlow(
            mode: .reconnect, hasStore: true, hasPendingPairing: false, completionGeneration: 2, initialGeneration: 2
        ) == false)
        #expect(PhoneConnectionFlow.isConnectedForFlow(
            mode: .reconnect, hasStore: true, hasPendingPairing: false, completionGeneration: 2, initialGeneration: nil
        ) == false)
        #expect(PhoneConnectionFlow.isConnectedForFlow(
            mode: .reconnect, hasStore: true, hasPendingPairing: false, completionGeneration: 3, initialGeneration: 2
        ) == true)

        // Onboarding treats an existing store with no pending pairing as connected.
        #expect(PhoneConnectionFlow.isConnectedForFlow(
            mode: .onboarding, hasStore: true, hasPendingPairing: false, completionGeneration: 0, initialGeneration: 0
        ) == true)
        #expect(PhoneConnectionFlow.isConnectedForFlow(
            mode: .onboarding, hasStore: true, hasPendingPairing: true, completionGeneration: 1, initialGeneration: 0
        ) == false)

        // Stage machine transitions across Tailscale login, QR scan, receipt verification, and failure retry.
        #expect(PhoneConnectionFlow.resolveConnectStage(
            isConnectedForFlow: false, hasPendingPairing: false, receiptState: nil, hasPairingFailure: false, isLoginBusy: false, canScan: false
        ) == .connectLogin)
        #expect(PhoneConnectionFlow.resolveConnectStage(
            isConnectedForFlow: false, hasPendingPairing: false, receiptState: nil, hasPairingFailure: false, isLoginBusy: true, canScan: false
        ) == .connectLogging)
        #expect(PhoneConnectionFlow.resolveConnectStage(
            isConnectedForFlow: false, hasPendingPairing: false, receiptState: nil, hasPairingFailure: false, isLoginBusy: false, canScan: true
        ) == .connectScan)
        #expect(PhoneConnectionFlow.resolveConnectStage(
            isConnectedForFlow: false, hasPendingPairing: true, receiptState: nil, hasPairingFailure: false, isLoginBusy: false, canScan: true
        ) == .connectContact)
        #expect(PhoneConnectionFlow.resolveConnectStage(
            isConnectedForFlow: false, hasPendingPairing: true, receiptState: "pending", hasPairingFailure: false, isLoginBusy: false, canScan: true
        ) == .connectCode)
        #expect(PhoneConnectionFlow.resolveConnectStage(
            isConnectedForFlow: false, hasPendingPairing: true, receiptState: "approved", hasPairingFailure: false, isLoginBusy: false, canScan: true
        ) == .connectVerify)
        #expect(PhoneConnectionFlow.resolveConnectStage(
            isConnectedForFlow: false, hasPendingPairing: true, receiptState: "approved", hasPairingFailure: true, isLoginBusy: false, canScan: true
        ) == .connectCode)
        #expect(PhoneConnectionFlow.resolveConnectStage(
            isConnectedForFlow: true, hasPendingPairing: false, receiptState: nil, hasPairingFailure: false, isLoginBusy: false, canScan: true
        ) == .connectReady)
    }

    @Test("Home badge guide defaults to false for existing users and toggles cleanly")
    @MainActor
    func homeBadgeGuidePersistence() throws {
        let suiteName = "OnboardingFlowTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PhoneOnboardingState.isHomeBadgeGuidePending(defaults: defaults) == false)
        PhoneOnboardingState.setHomeBadgeGuidePending(true, defaults: defaults)
        #expect(PhoneOnboardingState.isHomeBadgeGuidePending(defaults: defaults) == true)
        PhoneOnboardingState.setHomeBadgeGuidePending(false, defaults: defaults)
        #expect(PhoneOnboardingState.isHomeBadgeGuidePending(defaults: defaults) == false)
    }

    @Test("Pairing code formats 6 digits cleanly into two 3-digit groups")
    @MainActor
    func pairingCodeFormatting() {
        #expect(PhoneConnectionFlow.formattedPairingCode("482916") == "482 916")
        #expect(PhoneConnectionFlow.formattedPairingCode("482 916") == "482 916")
        #expect(PhoneConnectionFlow.formattedPairingCode(" 4 8 2 9 1 6 ") == "482 916")
        #expect(PhoneConnectionFlow.formattedPairingCode("1234") == "1234")
        #expect(PhoneConnectionFlow.formattedPairingCode("") == "")
    }

    @Test("Onboarding visual stages enforce compact-height anchor adaptation and dial exclusivity")
    func visualStageGeometryInvariants() {
        #expect(OnboardingVisualStage.welcome.momoAnchorYRatio(compactHeight: false) == 0.35)
        #expect(OnboardingVisualStage.welcome.momoAnchorYRatio(compactHeight: true) == 0.31)
        #expect(OnboardingVisualStage.connectCode.momoScale(compactHeight: false) == 0.64)
        #expect(OnboardingVisualStage.connectCode.momoScale(compactHeight: true) == 0.58)
        #expect(OnboardingVisualStage.voiceListen.isVoiceDialActive == true)
        #expect(OnboardingVisualStage.voiceDone.isVoiceDialActive == true)
        #expect(OnboardingVisualStage.welcome.isVoiceDialActive == false)
        #expect(OnboardingVisualStage.connectReady.isSearchingMac == false)
        #expect(OnboardingVisualStage.connectLogin.isSearchingMac == true)
    }

    @Test("Device selection in onboarding persists Watch or ready-to-start iPhone without Bluetooth earphones")
    @MainActor
    func deviceSelectionOptionsAndPersistence() throws {
        #expect(CaptureDevice.allCases == [.watch, .phone])

        let suiteName = "OnboardingDeviceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = CaptureDeviceSettings(defaults: defaults)
        #expect(settings.device == .watch)

        settings.select(.phone)
        settings.setEarphoneStoppedByUser(true)
        let reloaded = CaptureDeviceSettings(defaults: defaults)
        #expect(reloaded.device == .phone)
        #expect(reloaded.earphoneStoppedByUser == true)
    }

    private final class StubVoiceprintRecorder: VoiceprintRecorderHandle {
        var isRecording = true
        var currentTime: TimeInterval = 0
        var power: Float = -10
        private(set) var stopCount = 0

        func updateMeters() {}
        func averagePower(forChannel channelNumber: Int) -> Float { power }
        func stop() {
            stopCount += 1
            isRecording = false
        }
    }

    @Test("Voice stop-to-enroll transitions atomically .voiceListen -> .voiceUploading -> .voiceDone and blocks re-entrant start/stop")
    @MainActor
    func voiceStopToUploadAtomicTransitionNoBounce() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-voice-test-\(UUID().uuidString).m4a")
        try Data("fake-aac-payload".utf8).write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let stubRecorder = StubVoiceprintRecorder()
        let leaseID = UUID()
        var events: [String] = []
        var deactivateEntered = false
        var resumeDeactivate: CheckedContinuation<Void, Never>?
        var enrollEntered = false
        var resumeEnroll: CheckedContinuation<Void, Never>?

        var hooks = VoiceprintCaptureController.Hooks()
        hooks.requestPermission = { true }
        hooks.activate = { events.append("activate") }
        hooks.deactivate = {
            events.append("deactivate.begin")
            deactivateEntered = true
            await withCheckedContinuation { resumeDeactivate = $0 }
            events.append("deactivate.end")
        }
        hooks.startRecorder = { _ in
            VoiceprintCaptureController.ActiveRecording(recorder: stubRecorder, url: tempURL)
        }
        hooks.sleep = { _ in try await Task.sleep(for: .seconds(60)) }

        let controller = VoiceprintCaptureController(hooks: hooks)
        var done = false
        var observedStages: [OnboardingVisualStage] = []
        func recordStage() {
            let next = PhoneConnectionFlow.resolveVoiceStage(voiceDone: done, phase: controller.phase)
            if observedStages.last != next { observedStages.append(next) }
        }

        let maybeStart = controller.start(
            prefix: "test",
            acquireLease: { events.append("acquireLease"); return leaseID },
            releaseLease: { id in
                #expect(id == leaseID)
                events.append("releaseLease")
            }
        )
        let startTask = try #require(maybeStart)
        // Synchronously in .starting immediately after start(); double-tap start must be rejected.
        #expect(controller.phase == .starting)
        #expect(controller.start(prefix: "duplicate") == nil)

        await startTask.value
        #expect(controller.phase == .recording)
        recordStage()
        #expect(observedStages == [.voiceListen])

        // Calling stopAndEnroll transitions synchronously to .uploading before any await.
        let maybeEnroll = controller.stopAndEnroll(
            enroll: { data in
                #expect(data == Data("fake-aac-payload".utf8))
                events.append("enroll.begin")
                enrollEntered = true
                await withCheckedContinuation { resumeEnroll = $0 }
                events.append("enroll.end")
                return "enrolled-ok"
            },
            onSuccess: { result in
                #expect(result == "enrolled-ok")
                done = true
                recordStage()
            }
        )
        let enrollTask = try #require(maybeEnroll)

        // Immediately after synchronous call (zero micro-window): recorder stopped, stage already .voiceUploading.
        #expect(stubRecorder.stopCount == 1)
        #expect(controller.phase == .uploading)
        recordStage()
        #expect(observedStages == [.voiceListen, .voiceUploading])

        while !deactivateEntered { await Task.yield() }

        // During AVAudioSession deactivation suspension, re-entrant start AND duplicate stop are both blocked.
        #expect(controller.phase == .uploading)
        #expect(controller.start(prefix: "reentrant") == nil)
        #expect(controller.stopAndEnroll(enroll: { _ in "dup" }, onSuccess: { _ in }) == nil)

        resumeDeactivate?.resume()
        while !enrollEntered { await Task.yield() }
        #expect(events == ["acquireLease", "activate", "deactivate.begin", "deactivate.end", "releaseLease", "enroll.begin"])
        #expect(controller.phase == .uploading)

        resumeEnroll?.resume()
        await enrollTask.value
        recordStage()

        #expect(done == true)
        #expect(controller.phase == .idle)
        #expect(controller.error == nil)
        #expect(observedStages == [.voiceListen, .voiceUploading, .voiceDone])
        #expect(FileManager.default.fileExists(atPath: tempURL.path) == false)
    }

    @Test("Voice capture handles interruption during activate/deactivate/enroll without leaking leases or clobbering a subsequent run")
    @MainActor
    func voiceCaptureInterruptionAndRecoveryRaces() async throws {
        // 1. Interruption while suspended in activate() must unwind cleanly (deactivate + releaseLease) and allow restart.
        do {
            let lease1 = UUID()
            var released: [UUID] = []
            var activateEntered = false
            var resumeActivate: CheckedContinuation<Void, Never>?
            var deactivateCount = 0

            var hooks = VoiceprintCaptureController.Hooks()
            hooks.requestPermission = { true }
            hooks.activate = {
                activateEntered = true
                await withCheckedContinuation { resumeActivate = $0 }
            }
            hooks.deactivate = { deactivateCount += 1 }
            hooks.startRecorder = { _ in
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("momo-voice-unused-\(UUID().uuidString).m4a")
                try Data("x".utf8).write(to: url)
                return VoiceprintCaptureController.ActiveRecording(recorder: StubVoiceprintRecorder(), url: url)
            }

            let controller = VoiceprintCaptureController(hooks: hooks)
            let maybeStart = controller.start(
                prefix: "test",
                acquireLease: { lease1 },
                releaseLease: { released.append($0) }
            )
            let startTask = try #require(maybeStart)
            while !activateEntered { await Task.yield() }

            controller.interrupt(message: String(localized: "录音已中断，请重试。"))
            // While activate() is still unwinding, a new start cannot race deactivate().
            #expect(controller.phase == .starting)
            #expect(controller.start(prefix: "race") == nil)

            resumeActivate?.resume()
            await startTask.value
            #expect(controller.phase == .idle)
            #expect(deactivateCount == 1)
            #expect(released == [lease1])
            #expect(controller.error == String(localized: "录音已中断，请重试。"))
        }

        // 2. Interruption during deactivate() skips enroll, releases lease, deletes temp file, and lets a second run succeed.
        do {
            let url1 = FileManager.default.temporaryDirectory.appendingPathComponent("momo-voice-int1-\(UUID().uuidString).m4a")
            let url2 = FileManager.default.temporaryDirectory.appendingPathComponent("momo-voice-int2-\(UUID().uuidString).m4a")
            try Data("first".utf8).write(to: url1)
            try Data("second".utf8).write(to: url2)
            defer {
                try? FileManager.default.removeItem(at: url1)
                try? FileManager.default.removeItem(at: url2)
            }

            var nextURLs = [url1, url2]
            let lease1 = UUID()
            let lease2 = UUID()
            var nextLeases = [lease1, lease2]
            var released: [UUID] = []
            var deactivateCalls = 0
            var firstDeactivateEntered = false
            var resumeFirstDeactivate: CheckedContinuation<Void, Never>?

            var hooks = VoiceprintCaptureController.Hooks()
            hooks.requestPermission = { true }
            hooks.activate = {}
            hooks.deactivate = {
                deactivateCalls += 1
                if deactivateCalls == 1 {
                    firstDeactivateEntered = true
                    await withCheckedContinuation { resumeFirstDeactivate = $0 }
                }
            }
            hooks.startRecorder = { _ in
                VoiceprintCaptureController.ActiveRecording(recorder: StubVoiceprintRecorder(), url: nextURLs.removeFirst())
            }
            hooks.sleep = { _ in try await Task.sleep(for: .seconds(60)) }

            let controller = VoiceprintCaptureController(hooks: hooks)
            let maybeStart1 = controller.start(
                prefix: "run1",
                acquireLease: { nextLeases.removeFirst() },
                releaseLease: { released.append($0) }
            )
            let start1 = try #require(maybeStart1)
            await start1.value

            var firstEnrollCalled = false
            let maybeEnroll1 = controller.stopAndEnroll(
                enroll: { _ in firstEnrollCalled = true; return "first" },
                onSuccess: { _ in Issue.record("Interrupted enroll must not succeed") }
            )
            let enroll1 = try #require(maybeEnroll1)
            while !firstDeactivateEntered { await Task.yield() }

            controller.interrupt(message: nil)
            #expect(controller.phase == .uploading)
            resumeFirstDeactivate?.resume()
            await enroll1.value

            #expect(controller.phase == .idle)
            #expect(firstEnrollCalled == false)
            #expect(released == [lease1])
            #expect(FileManager.default.fileExists(atPath: url1.path) == false)

            // Subsequent run starts and enrolls cleanly without any stale defer interference.
            let maybeStart2 = controller.start(
                prefix: "run2",
                acquireLease: { nextLeases.removeFirst() },
                releaseLease: { released.append($0) }
            )
            let start2 = try #require(maybeStart2)
            await start2.value
            var secondPayload: Data?
            let maybeEnroll2 = controller.stopAndEnroll(
                enroll: { data in secondPayload = data; return "ok2" },
                onSuccess: { #expect($0 == "ok2") }
            )
            let enroll2 = try #require(maybeEnroll2)
            await enroll2.value

            #expect(controller.phase == .idle)
            #expect(secondPayload == Data("second".utf8))
            #expect(released == [lease1, lease2])
            #expect(FileManager.default.fileExists(atPath: url2.path) == false)
        }
    }

    @Test("Voice stop-to-enroll recovers cleanly on disconnected client, empty audio, and upload error")
    @MainActor
    func voiceStopToUploadFailurePaths() async throws {
        struct SampleError: LocalizedError {
            var errorDescription: String? { "upload failed" }
        }

        func runFailureCase(payload: Data, enroll: ((Data) async throws -> Void)?) async throws -> (VoiceprintCaptureController, URL) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("momo-voice-fail-\(UUID().uuidString).m4a")
            try payload.write(to: url)
            var hooks = VoiceprintCaptureController.Hooks()
            hooks.requestPermission = { true }
            hooks.activate = {}
            hooks.deactivate = {}
            hooks.startRecorder = { _ in
                VoiceprintCaptureController.ActiveRecording(recorder: StubVoiceprintRecorder(), url: url)
            }
            hooks.sleep = { _ in try await Task.sleep(for: .seconds(60)) }

            let controller = VoiceprintCaptureController(hooks: hooks)
            let maybeStart = controller.start(prefix: "fail")
            let startTask = try #require(maybeStart)
            await startTask.value
            let maybeEnroll = controller.stopAndEnroll(enroll: enroll) { _ in
                Issue.record("Failure path must not invoke onSuccess")
            }
            let enrollTask = try #require(maybeEnroll)
            await enrollTask.value
            return (controller, url)
        }

        let (c1, u1) = try await runFailureCase(payload: Data("audio".utf8), enroll: nil)
        #expect(c1.phase == .idle)
        #expect(c1.error == String(localized: "未连接到 Mac。"))
        #expect(FileManager.default.fileExists(atPath: u1.path) == false)

        let (c2, u2) = try await runFailureCase(payload: Data(), enroll: { _ in () })
        #expect(c2.phase == .idle)
        #expect(c2.error == String(localized: "未录到声音，请重试。"))
        #expect(FileManager.default.fileExists(atPath: u2.path) == false)

        let (c3, u3) = try await runFailureCase(payload: Data("audio".utf8), enroll: { _ in throw SampleError() })
        #expect(c3.phase == .idle)
        #expect(c3.error == "upload failed")
        #expect(FileManager.default.fileExists(atPath: u3.path) == false)
    }

    @Test("Onboarding device completion routes active, starting, and switched iPhone capture through EarphoneCaptureRuntime")
    @MainActor
    func applyDeviceSelectionRespectsEarphoneRuntimeLifecycle() async throws {
        let root = try makeTempAgentDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        func makeRuntime(tag: String) throws -> (EarphoneCaptureRuntime, () -> Void) {
            let dir = root.appendingPathComponent(tag, isDirectory: true)
            let deviceID = UUID()
            let store = try RecordingStore(rootURL: dir.appendingPathComponent("Ledger", isDirectory: true))
            let archive = try ArchiveStore(rootURL: dir.appendingPathComponent("Archive", isDirectory: true), receiverDeviceID: deviceID)
            let suiteName = "OnboardingFlowTests.\(tag).\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            let settings = CaptureDeviceSettings(defaults: defaults)
            let runtime = EarphoneCaptureRuntime(
                store: store,
                archive: archive,
                deviceID: deviceID,
                sourceBuild: "test",
                directory: dir.appendingPathComponent("Runtime", isDirectory: true),
                settings: settings
            )
            return (runtime, { defaults.removePersistentDomain(forName: suiteName) })
        }

        // 1. Fresh user keeping default .watch is a clean no-op (no switch notice or lease publish).
        do {
            let (runtime, cleanup) = try makeRuntime(tag: "default-watch")
            defer { cleanup() }
            let task = PhoneConnectionFlow.applyDeviceSelection(selectedDevice: .watch, earphone: runtime)
            #expect(task == nil)
            #expect(runtime.settings.device == .watch)
            #expect(runtime.switchNotice == nil)
        }

        // 2. Inactive runtime choosing .phone sets stoppedByUser=true (ready without auto-starting).
        do {
            let (runtime, cleanup) = try makeRuntime(tag: "inactive-phone")
            defer { cleanup() }
            let task = PhoneConnectionFlow.applyDeviceSelection(selectedDevice: .phone, earphone: runtime)
            #expect(task == nil)
            #expect(runtime.isActive == false)
            #expect(runtime.settings.device == .phone)
            #expect(runtime.settings.earphoneStoppedByUser == true)
        }

        // 3. Active runtime (legacy `.deferred` user recording on iPhone) keeping .phone preserves active state.
        do {
            let (runtime, cleanup) = try makeRuntime(tag: "active-keep-phone")
            defer { cleanup() }
            runtime.settings.select(.phone)
            runtime.seedActiveSessionForTesting()
            #expect(runtime.isActive == true)
            #expect(runtime.settings.earphoneStoppedByUser == false)

            let task = PhoneConnectionFlow.applyDeviceSelection(selectedDevice: .phone, earphone: runtime)
            #expect(task == nil)
            #expect(runtime.isActive == true)
            #expect(runtime.settings.device == .phone)
            #expect(runtime.settings.earphoneStoppedByUser == false)
        }

        // 4. Starting runtime (`isActive == false`, `status == .starting`) keeping .phone must NOT abort auto-resume.
        do {
            let (runtime, cleanup) = try makeRuntime(tag: "starting-keep-phone")
            defer { cleanup() }
            runtime.settings.select(.phone)
            var claimGate: CheckedContinuation<Void, Never>?
            runtime.onWillClaimAudioSession = {
                await withCheckedContinuation { claimGate = $0 }
            }
            let startTask = Task { @MainActor in await runtime.start() }
            while claimGate == nil { await Task.yield() }
            #expect(runtime.isActive == false)
            #expect(runtime.status == .starting)

            let task = PhoneConnectionFlow.applyDeviceSelection(selectedDevice: .phone, earphone: runtime)
            #expect(task == nil)
            #expect(runtime.settings.earphoneStoppedByUser == false)

            await runtime.stop()
            claimGate?.resume()
            await startTask.value
        }

        // 5. Active runtime switching to .watch stops iPhone capture cleanly via EarphoneCaptureRuntime.select(.watch).
        do {
            let (runtime, cleanup) = try makeRuntime(tag: "active-switch-watch")
            defer { cleanup() }
            runtime.settings.select(.phone)
            runtime.seedActiveSessionForTesting()
            var publishedWatchRelease = false
            runtime.onPublishCaptureLease = { lease, _ in
                if lease.holder == nil { publishedWatchRelease = true }
                return nil
            }
            #expect(runtime.isActive == true)

            let task = try #require(PhoneConnectionFlow.applyDeviceSelection(selectedDevice: .watch, earphone: runtime))
            await task.value
            #expect(runtime.isActive == false)
            #expect(runtime.settings.device == .watch)
            #expect(publishedWatchRelease == true)
        }

        // 6. Inactive runtime configured on .phone switching to .watch still routes through select(.watch) to release lease.
        do {
            let (runtime, cleanup) = try makeRuntime(tag: "inactive-phone-switch-watch")
            defer { cleanup() }
            runtime.settings.select(.phone)
            var publishedWatchRelease = false
            runtime.onPublishCaptureLease = { lease, _ in
                if lease.holder == nil { publishedWatchRelease = true }
                return nil
            }

            let task = try #require(PhoneConnectionFlow.applyDeviceSelection(selectedDevice: .watch, earphone: runtime))
            await task.value
            #expect(runtime.settings.device == .watch)
            #expect(publishedWatchRelease == true)
        }
    }

    @Test("Connection options sheet defers Tailscale login and rescan until after sheet dismiss")
    @MainActor
    func connMenuDismissActionDeferral() {
        #expect(PhoneConnectionFlow.resolveConnMenuDismissAction(
            pending: .loginTailscale, isDismissed: false, mode: .onboarding, tailnetState: "NeedsLogin"
        ) == .loginTailscale)
        #expect(PhoneConnectionFlow.resolveConnMenuDismissAction(
            pending: .loginTailscale, isDismissed: false, mode: .onboarding, tailnetState: "Running"
        ) == nil)
        #expect(PhoneConnectionFlow.resolveConnMenuDismissAction(
            pending: .loginTailscale, isDismissed: true, mode: .onboarding, tailnetState: "NeedsLogin"
        ) == nil)
        #expect(PhoneConnectionFlow.resolveConnMenuDismissAction(
            pending: .loginTailscale, isDismissed: false, mode: .preview, tailnetState: "NeedsLogin"
        ) == nil)
        #expect(PhoneConnectionFlow.resolveConnMenuDismissAction(
            pending: .rescanPairing, isDismissed: false, mode: .reconnect, tailnetState: "Running"
        ) == .rescanPairing)
        #expect(PhoneConnectionFlow.resolveConnMenuDismissAction(
            pending: nil, isDismissed: false, mode: .onboarding, tailnetState: "NeedsLogin"
        ) == nil)
    }
}
