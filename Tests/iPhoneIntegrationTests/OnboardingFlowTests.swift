import Foundation
import Testing
import MoMoArchive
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
}
