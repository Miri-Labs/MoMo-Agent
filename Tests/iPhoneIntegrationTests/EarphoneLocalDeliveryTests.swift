import AVFAudio
import XCTest
import MoMoArchive
import MoMoContracts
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
        let builtIn = [EarphoneInputGate.InputPortSnapshot(portType: .builtInMic, highQualityRecordingEnabled: false)]
        let hfp = [EarphoneInputGate.InputPortSnapshot(portType: .bluetoothHFP, highQualityRecordingEnabled: false)]
        let btHQ = [EarphoneInputGate.InputPortSnapshot(portType: .bluetoothHFP, highQualityRecordingEnabled: true)]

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
        let store = try RecordingStore(rootURL: root.appendingPathComponent("RuntimeLedger"))
        let archive = try ArchiveStore(rootURL: root.appendingPathComponent("RuntimeArchive"), receiverDeviceID: deviceID)
        let suiteName = "com.momoagent.tests.runtime-switch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = CaptureDeviceSettings(defaults: defaults)
        let runtime = EarphoneCaptureRuntime(
            store: store,
            archive: archive,
            deviceID: deviceID,
            sourceBuild: "test",
            directory: root.appendingPathComponent("RuntimeDir"),
            settings: settings
        )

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
        let stoppedSnapshot = try StatusSnapshot(
            sourceDeviceID: UUID(),
            sourceBuild: "200",
            sourceStoreInstanceID: UUID(),
            revision: 2,
            sampledAt: Date(),
            payload: .watch(try WatchCaptureStatus(
                receiverLibraryInstanceID: archive.libraryInstanceID,
                sessionID: watchSession,
                epochID: nil,
                activity: .stopped,
                capturedDuration: 10,
                sealedDuration: 10,
                pendingChunkCount: 0,
                pendingBytes: 0
            ))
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
        await Task.yield()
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
