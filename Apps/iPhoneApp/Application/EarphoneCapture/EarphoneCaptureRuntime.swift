import Foundation
import Observation
import MoMoArchive
import MoMoContracts
import MoMoLink
import MoMoRecording

enum EarphoneCaptureStatus: Equatable {
    case off, starting, recording, otherAudioPlaying, headsetUnavailable, interrupted
    case failed(String)
}

struct CaptureDeviceSwitchNotice: Equatable, Identifiable, Sendable {
    enum Tone: Equatable, Sendable { case info, warning }
    let id: UUID
    let symbol: String
    let title: String
    let detail: String?
    let tone: Tone

    init(
        id: UUID = UUID(),
        symbol: String,
        title: String,
        detail: String? = nil,
        tone: Tone = .info
    ) {
        self.id = id
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.tone = tone
    }
}

/// Continuous capture on iPhone (either built-in microphone with A2DP stereo output or Bluetooth
/// earphone microphone). In Bluetooth earphone mode, only earphone audio is saved while other apps
/// trigger A2DP standby; in iPhone mode, built-in mic (or optional iOS 26 full-bandwidth AirPods HQ)
/// records continuously without degrading A2DP playback.
@MainActor @Observable
final class EarphoneCaptureRuntime {
    private static let pollInterval: TimeInterval = 0.25
    private static let latePoll: TimeInterval = 0.5
    /// Pauses shorter than this, such as a track change, do not switch the earphone to HFP.
    private static let quietDelay: TimeInterval = 1
    /// A failed switch retries after 1 s, then backs off up to a minute, so a stuck route is not churned.
    private static let retryDelays: [TimeInterval] = [1, 3, 6, 12, 24, 48, 60]
    /// A switch can fail once while the earphone is still changing profile, for example when playback
    /// starts right after HFP comes up. Only repeated failures are shown as an error.
    private static let failuresBeforeError = 3

    private enum Target: Equatable {
        case active(EarphoneRouteMode)
        case standby(EarphoneCaptureStatus)
    }

    private struct Epoch {
        let sessionID: UUID
        let id: UUID
        let worker: Task<Int64, any Error>
    }

    let settings: CaptureDeviceSettings
    private(set) var status: EarphoneCaptureStatus = .off
    private(set) var headsetName: String?
    private(set) var isBluetoothHighQualityActive = false
    private(set) var activeBluetoothHighQualityInputName: String?
    /// Saved audio duration in the current recording session.
    private(set) var savedSeconds: TimeInterval = 0
    private(set) var deliveryFailure: String?
    private(set) var switchNotice: CaptureDeviceSwitchNotice?
    private(set) var watchActiveWarning: String?
    var isActive: Bool { sessionID != nil }
    var activeInputDisplayName: String {
        switch settings.device {
        case .phone:
            if isBluetoothHighQualityActive, let name = activeBluetoothHighQualityInputName {
                return String(localized: "\(name)（高音质麦）")
            }
            return String(localized: "iPhone 麦克风")
        case .earphone:
            let base = headsetName ?? String(localized: "蓝牙耳机")
            return isBluetoothHighQualityActive ? String(localized: "\(base)（高音质麦）") : base
        case .watch:
            return String(localized: "Apple Watch")
        }
    }
    var supportsBluetoothHighQualityAPI: Bool { route.supportsBluetoothHighQualityAPI }

    @ObservationIgnored var onWillClaimAudioSession: (@MainActor () async -> Void)?
    @ObservationIgnored var onDelivered: (@MainActor ([UUID]) async -> Void)?
    @ObservationIgnored var onRequestWatchStop: (@MainActor (_ takeoverDevice: CaptureDevice) async -> WatchStopRequestResult)?
    @ObservationIgnored var onCancelPendingWatchStop: (@MainActor () -> Void)?
    @ObservationIgnored var currentPreexistingWatchSessionID: (@MainActor () -> UUID?)?
    @ObservationIgnored var beginBackgroundGrant: (() -> (@Sendable () -> Void)?)?
    @ObservationIgnored var onYieldShutdownForTesting: (@MainActor () async -> Void)?

    @ObservationIgnored private let store: RecordingStore
    @ObservationIgnored private let delivery: EarphoneLocalDelivery
    @ObservationIgnored private let route: any CaptureRouteControlling
    @ObservationIgnored private let makeEngine: @MainActor () -> any CaptureEngineRunning
    @ObservationIgnored private let nowUptime: () -> TimeInterval
    @ObservationIgnored private let nowDate: () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let schedulePoll: Bool
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let sourceBuild: String
    @ObservationIgnored private let encoderDirectory: URL
    @ObservationIgnored private var prepared = false
    @ObservationIgnored private var sessionID: UUID?
    @ObservationIgnored private var localSessionStartedAt: Date?
    @ObservationIgnored private var preexistingWatchSessionID: UUID?
    @ObservationIgnored private var stoppingWatchSessionID: UUID?
    @ObservationIgnored private var lastStopRequestedAt: Date?
    @ObservationIgnored private var selectionGeneration: UInt64 = 0
    @ObservationIgnored private var activeTransitionGeneration: UInt64?
    @ObservationIgnored private var beginSequence: UInt64 = 0
    @ObservationIgnored private var activeBegin: (id: UInt64, generation: UInt64)?
    @ObservationIgnored private var hadSupportedHQInput = false
    @ObservationIgnored private var pendingHQUpgrade = false
    @ObservationIgnored private var suppressedHeadsetRetryForA2DPOnly = false
    @ObservationIgnored private var target: Target?
    @ObservationIgnored private var engine: (any CaptureEngineRunning)?
    @ObservationIgnored private var keepAliveDrain: Task<Void, Never>?
    @ObservationIgnored private var epoch: Epoch?
    @ObservationIgnored private var epochFrames: Int64 = 0
    @ObservationIgnored private var sealedSeconds: TimeInterval = 0
    @ObservationIgnored private var poll: Timer?
    @ObservationIgnored private var retryAfter: TimeInterval = 0
    @ObservationIgnored private var consecutiveFailures = 0
    @ObservationIgnored private let log: EarphoneCaptureLog
    @ObservationIgnored private var lastOtherAudio: TimeInterval = -.infinity
    @ObservationIgnored private var otherAudioSeen = false
    @ObservationIgnored private var lastPoll: TimeInterval?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var pendingOperations = 0
    @ObservationIgnored private var audioSessionLeases: Set<UUID> = []
    @ObservationIgnored private var activeYieldOperation: Task<Void, Never>?
    @ObservationIgnored private var recoveringFromInterruption = false
    @ObservationIgnored private var hqFallbackActive = false
    @ObservationIgnored private var switchNoticeDismissTask: Task<Void, Never>?
    private static let legacyYieldLeaseID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    var isAudioSessionYielded: Bool { !audioSessionLeases.isEmpty }
    var activeAudioSessionLeaseCount: Int { audioSessionLeases.count }
    @ObservationIgnored private var delivering = false
    @ObservationIgnored private var deliveryRequested = false

    init(
        store: RecordingStore,
        archive: ArchiveStore,
        deviceID: UUID,
        sourceBuild: String,
        directory: URL,
        settings: CaptureDeviceSettings,
        route: any CaptureRouteControlling,
        makeEngine: @escaping @MainActor () -> any CaptureEngineRunning = { AudioCaptureEngine() },
        nowUptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        nowDate: @escaping () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        schedulePoll: Bool = true
    ) {
        self.store = store
        self.deviceID = deviceID
        self.sourceBuild = sourceBuild
        self.settings = settings
        self.route = route
        self.makeEngine = makeEngine
        self.nowUptime = nowUptime
        self.nowDate = nowDate
        self.sleep = sleep
        self.schedulePoll = schedulePoll
        encoderDirectory = directory.appendingPathComponent("Encoding", isDirectory: true)
        log = EarphoneCaptureLog(directory: directory)
        delivery = EarphoneLocalDelivery(
            store: store,
            archive: archive,
            deviceID: deviceID,
            stagingURL: directory.appendingPathComponent("Staging", isDirectory: true),
            encoderDirectory: encoderDirectory
        )
        route.onEvent = { [weak self] event in self?.handle(event) }
        route.onHint = { [weak self] in self?.evaluate(trigger: "hint") }
        route.onRouteChanged = { [weak self] in self?.handleRouteChanged() }
    }

    // MARK: Lifecycle

    /// iOS only lets an app start recording in the foreground, so automatic start happens here.
    func foreground() async {
        await prepare()
        refreshRouteMetadata()
        guard activeTransitionGeneration == nil, settings.device.capturesOnPhone, !settings.earphoneStoppedByUser else { return }
        if sessionID == nil {
            await start()
        } else {
            // An interruption is not guaranteed to deliver its end; returning to the app retries.
            if route.gate.interruptionActive {
                route.resetInterruption()
                recoveringFromInterruption = true
                target = nil
            }
            evaluate(trigger: "foreground")
        }
        requestDelivery()
    }

    func start() async {
        guard sessionID == nil, settings.device.capturesOnPhone, activeTransitionGeneration == nil else { return }
        selectionGeneration &+= 1
        let generation = selectionGeneration
        activeTransitionGeneration = generation
        defer {
            if activeTransitionGeneration == generation {
                activeTransitionGeneration = nil
            }
        }
        settings.setEarphoneStoppedByUser(false)
        _ = await startLocalCapture(for: settings.device, generation: generation, postWatchStopNotice: true)
    }

    /// Shared preflight + Watch-stop + `begin()` path for `start()`, `foreground()`, and `select(_:)`.
    /// Always checks microphone permission before stopping Watch so a denied permission never kills
    /// an active Watch session and leaves both devices stopped.
    @discardableResult
    private func startLocalCapture(
        for device: CaptureDevice,
        generation: UInt64,
        postWatchStopNotice: Bool
    ) async -> WatchStopRequestResult? {
        guard device.capturesOnPhone else { return nil }
        await prepare()
        guard canCommitBegin(expectedGeneration: generation) else { return nil }
        status = .starting
        do {
            try await route.requestPermission()
        } catch {
            guard canCommitBegin(expectedGeneration: generation) else {
                if sessionID == nil { status = .off }
                return nil
            }
            status = .failed(Self.describe(error))
            return nil
        }
        guard canCommitBegin(expectedGeneration: generation) else {
            if sessionID == nil { status = .off }
            return nil
        }

        let priorWatchSessionID = currentPreexistingWatchSessionID?()
        var watchStop = WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil)
        if let onRequestWatchStop {
            lastStopRequestedAt = nowDate()
            watchStop = await onRequestWatchStop(device)
            guard canCommitBegin(expectedGeneration: generation) else {
                if sessionID == nil { status = .off }
                return nil
            }
            applyWatchStopResult(watchStop, targetDevice: device, postNoticeIfRelevant: postWatchStopNotice)
        }
        preexistingWatchSessionID = watchStop.targetSessionID ?? priorWatchSessionID
        await begin(expectedGeneration: generation, permissionAlreadyVerified: true)
        return watchStop
    }

    func stop() async {
        selectionGeneration &+= 1
        activeTransitionGeneration = nil
        settings.setEarphoneStoppedByUser(true)
        onCancelPendingWatchStop?()
        stoppingWatchSessionID = nil
        preexistingWatchSessionID = nil
        if sessionID == nil {
            activeBegin = nil
            status = .off
        }
        await end()
    }

    func select(_ device: CaptureDevice) async {
        let previous = settings.device
        guard previous != device else { return }
        selectionGeneration &+= 1
        let generation = selectionGeneration
        activeTransitionGeneration = generation
        defer {
            if activeTransitionGeneration == generation {
                activeTransitionGeneration = nil
            }
        }
        let wasLocalActive = isActive
        settings.select(device)
        if wasLocalActive {
            await end()
            guard selectionGeneration == generation else { return }
        }
        if device.capturesOnPhone {
            settings.setEarphoneStoppedByUser(false)
            let watchStop = await startLocalCapture(for: device, generation: generation, postWatchStopNotice: false)
            guard selectionGeneration == generation else { return }
            if case .failed(let message) = status {
                postNotice(CaptureDeviceSwitchNotice(
                    symbol: device.symbol,
                    title: device == .phone
                        ? String(localized: "iPhone 录音启动失败")
                        : String(localized: "蓝牙耳机录音启动失败"),
                    detail: message,
                    tone: .warning
                ))
            } else if let watchStop {
                postSwitchNotice(from: previous, to: device, wasLocalActive: wasLocalActive, watchOutcome: watchStop.outcome)
            }
        } else {
            onCancelPendingWatchStop?()
            if !wasLocalActive {
                activeBegin = nil
                status = .off
            }
            watchActiveWarning = nil
            stoppingWatchSessionID = nil
            preexistingWatchSessionID = nil
            postSwitchNotice(from: previous, to: .watch, wasLocalActive: wasLocalActive, watchOutcome: .notNeeded)
        }
    }

    func setPreferBluetoothHighQualityRecording(_ enabled: Bool) {
        guard settings.preferBluetoothHighQualityRecording != enabled else { return }
        settings.setPreferBluetoothHighQualityRecording(enabled)
        hqFallbackActive = false
        pendingHQUpgrade = false
        if isActive {
            evaluate(trigger: "hqPreferenceChanged")
        }
        let symbol = settings.device.symbol
        if enabled {
            postNotice(CaptureDeviceSwitchNotice(
                symbol: symbol,
                title: String(localized: "已开启 AirPods 高音质录音"),
                detail: settings.device == .phone
                    ? String(localized: "连接支持的 AirPods 时优先用耳机麦，否则自动回退 iPhone 麦克风。")
                    : String(localized: "连接支持的 AirPods 时优先用高音质模式，不支持时自动回退标准蓝牙麦。"),
                tone: .info
            ))
        } else {
            postNotice(CaptureDeviceSwitchNotice(
                symbol: symbol,
                title: String(localized: "已关闭 AirPods 高音质录音"),
                detail: settings.device == .phone
                    ? String(localized: "当前固定使用 iPhone 麦克风，蓝牙耳机听歌保持高音质。")
                    : String(localized: "当前使用标准蓝牙耳机麦克风模式。"),
                tone: .info
            ))
        }
    }

    func dismissSwitchNotice() {
        switchNoticeDismissTask?.cancel()
        switchNoticeDismissTask = nil
        switchNotice = nil
    }

    /// Coordinates Watch ↔ Phone strong mutual exclusion when fresh Watch status arrives.
    func handleWatchStatusObservation(_ observation: WatchStatusObservation?) {
        let decision = WatchTakeoverPolicy.evaluate(
            snapshot: observation?.snapshot,
            restored: observation?.restored ?? false,
            observedAt: observation?.observedAt,
            localCapturesOnPhone: settings.device.capturesOnPhone,
            isLocalActive: isActive,
            inTransition: activeTransitionGeneration != nil,
            localSessionStartedAt: localSessionStartedAt,
            preexistingWatchSessionID: preexistingWatchSessionID,
            stoppingWatchSessionID: stoppingWatchSessionID,
            lastStopRequestedAt: lastStopRequestedAt
        )
        switch decision {
        case .ignore:
            return
        case .watchStopped:
            let hadPendingStop = stoppingWatchSessionID != nil || watchActiveWarning != nil
            watchActiveWarning = nil
            stoppingWatchSessionID = nil
            preexistingWatchSessionID = nil
            if hadPendingStop, settings.device.capturesOnPhone, switchNotice?.tone == .warning {
                postNotice(CaptureDeviceSwitchNotice(
                    symbol: settings.device.symbol,
                    title: settings.device == .phone
                        ? String(localized: "已切换到 iPhone 录音")
                        : String(localized: "已切换到蓝牙耳机录音"),
                    detail: String(localized: "Apple Watch 录音已自动停止。"),
                    tone: .info
                ))
            }
        case .takeoverToWatch:
            let previous = settings.device
            let sessionToStop = sessionID
            selectionGeneration &+= 1
            let generation = selectionGeneration
            settings.select(.watch)
            onCancelPendingWatchStop?()
            watchActiveWarning = nil
            stoppingWatchSessionID = nil
            preexistingWatchSessionID = nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.end(expectedSessionID: sessionToStop)
                guard self.selectionGeneration == generation else { return }
                self.postNotice(CaptureDeviceSwitchNotice(
                    symbol: CaptureDevice.watch.symbol,
                    title: String(localized: "已切换到 Apple Watch 录音"),
                    detail: previous == .phone
                        ? String(localized: "检测到手表开始录音，已自动停止 iPhone 录音。")
                        : String(localized: "检测到手表开始录音，已自动停止蓝牙耳机录音。"),
                    tone: .info
                ))
            }
        case .warnConcurrent:
            if watchActiveWarning == nil {
                watchActiveWarning = String(localized: "检测到 Apple Watch 正在录音，同时开启会产生重复转录。")
            }
        }
    }

    private func watchStopNoticeDetail(for outcome: WatchStopOutcome) -> (detail: String, tone: CaptureDeviceSwitchNotice.Tone)? {
        switch outcome {
        case .notNeeded:
            return nil
        case .stoppedWatch:
            return (String(localized: "已自动停止 Apple Watch 录音。"), .info)
        case .queuedForOfflineWatch:
            return (String(localized: "手表暂不在线，已发送停录指令，重连后自动停止。"), .warning)
        case .watchUnsupportedOrUnconfirmed:
            return (String(localized: "手表正在录音但暂未确认远程停止，请在手表手动停止。"), .warning)
        }
    }

    private func applyWatchStopResult(_ result: WatchStopRequestResult, targetDevice: CaptureDevice, postNoticeIfRelevant: Bool) {
        switch result.outcome {
        case .notNeeded:
            watchActiveWarning = nil
            stoppingWatchSessionID = nil
        case .stoppedWatch:
            watchActiveWarning = nil
            stoppingWatchSessionID = result.targetSessionID
        case .queuedForOfflineWatch:
            stoppingWatchSessionID = result.targetSessionID
            watchActiveWarning = String(localized: "Apple Watch 暂不在线，已发送停录指令，重连后将自动停止；如需避免重复转录，也可在手表手动停止。")
        case .watchUnsupportedOrUnconfirmed:
            stoppingWatchSessionID = result.targetSessionID
            watchActiveWarning = String(localized: "Apple Watch 正在录音但暂未确认远程停止，请在手表上手动停止以免重复转录。")
        }
        if postNoticeIfRelevant, let summary = watchStopNoticeDetail(for: result.outcome) {
            postNotice(CaptureDeviceSwitchNotice(
                symbol: targetDevice.symbol,
                title: targetDevice == .phone
                    ? String(localized: "iPhone 已开始录音")
                    : String(localized: "蓝牙耳机已开始录音"),
                detail: summary.detail,
                tone: summary.tone
            ))
        }
    }

    private func postSwitchNotice(
        from previous: CaptureDevice,
        to next: CaptureDevice,
        wasLocalActive: Bool,
        watchOutcome: WatchStopOutcome
    ) {
        let title: String
        let detail: String
        var tone: CaptureDeviceSwitchNotice.Tone = .info
        switch next {
        case .phone:
            title = String(localized: "已切换到 iPhone 录音")
            if let watchSummary = watchStopNoticeDetail(for: watchOutcome) {
                detail = watchSummary.detail
                tone = watchSummary.tone
            } else if previous == .earphone && wasLocalActive {
                detail = String(localized: "已停止蓝牙耳机录音，改用 iPhone 麦克风录制。")
            } else if settings.preferBluetoothHighQualityRecording && route.supportsBluetoothHighQualityAPI {
                detail = String(localized: "已开启 AirPods 高音质优先，不支持时自动回退 iPhone 麦克风。")
            } else {
                detail = String(localized: "使用 iPhone 麦克风录制，蓝牙耳机听歌保持高音质。")
            }
        case .earphone:
            title = String(localized: "已切换到蓝牙耳机录音")
            if let watchSummary = watchStopNoticeDetail(for: watchOutcome) {
                detail = watchSummary.detail
                tone = watchSummary.tone
            } else if previous == .phone && wasLocalActive {
                detail = String(localized: "已停止 iPhone 麦克风录音，改用蓝牙耳机录制。")
            } else {
                detail = String(localized: "连接蓝牙耳机后自动开始录制。")
            }
        case .watch:
            title = String(localized: "已切换到 Apple Watch 录音")
            if previous == .phone && wasLocalActive {
                detail = String(localized: "已停止 iPhone 录音，请在手表开始录音。")
            } else if previous == .earphone && wasLocalActive {
                detail = String(localized: "已停止蓝牙耳机录音，请在手表开始录音。")
            } else {
                detail = String(localized: "请在 Apple Watch 上开始录音。")
            }
        }
        postNotice(CaptureDeviceSwitchNotice(symbol: next.symbol, title: title, detail: detail, tone: tone))
    }

    private func postNotice(_ notice: CaptureDeviceSwitchNotice) {
        switchNoticeDismissTask?.cancel()
        switchNotice = notice
        let id = notice.id
        let timeout: Duration = notice.tone == .warning ? .seconds(9) : .seconds(5)
        let sleepFn = sleep
        switchNoticeDismissTask = Task { @MainActor [weak self] in
            try? await sleepFn(timeout)
            guard !Task.isCancelled, let self, self.switchNotice?.id == id else { return }
            self.switchNotice = nil
            self.switchNoticeDismissTask = nil
        }
    }

    private func refreshRouteMetadata() {
        let snap = route.snapshot
        headsetName = snap.connectedHeadsetName
        isBluetoothHighQualityActive = snap.isBluetoothHighQualityActive
        activeBluetoothHighQualityInputName = snap.activeBluetoothHighQualityInputName
        hadSupportedHQInput = snap.hasSupportedBluetoothHighQualityInput
    }

    private func handleRouteChanged() {
        let previousHeadset = headsetName
        let previousSupportedHQ = hadSupportedHQInput
        let snap = route.snapshot
        headsetName = snap.connectedHeadsetName
        isBluetoothHighQualityActive = snap.isBluetoothHighQualityActive
        activeBluetoothHighQualityInputName = snap.activeBluetoothHighQualityInputName
        hadSupportedHQInput = snap.hasSupportedBluetoothHighQualityInput
        // Only lift A2DP-only probe suppression when the connected device actually changes or
        // a headset input port appears; internal `.standby` category switches also fire routeChange.
        if headsetName != previousHeadset || snap.hasHeadsetInputPort {
            suppressedHeadsetRetryForA2DPOnly = false
        }
        let hqInputNewlyAvailable = !previousSupportedHQ && hadSupportedHQInput
        if headsetName != previousHeadset || hqInputNewlyAvailable {
            hqFallbackActive = false
        }
        if !hadSupportedHQInput {
            pendingHQUpgrade = false
        } else if settings.device == .phone, settings.preferBluetoothHighQualityRecording,
                  hqInputNewlyAvailable, !isBluetoothHighQualityActive, !hqFallbackActive {
            pendingHQUpgrade = true
        }
        evaluate(trigger: "routeChange")
    }

    /// A process exit leaves epochs open and PCM/draft files in `Encoding/`; recover spool chunks
    /// BEFORE closing interrupted epochs so `sealedThroughFrame` reflects every salvaged sample.
    private func prepare() async {
        guard !prepared else { return }
        do {
            _ = try await store.recover()
            _ = try await CaptureSpool.recover(directory: encoderDirectory, store: store)
            _ = try await store.recoverInterruptedEpochs()
            try await delivery.bindReceiver()
            prepared = true
        } catch {
            status = .failed(String(localized: "本机录音记录恢复失败：\(error.localizedDescription)"))
            return
        }
        requestDelivery()
    }

    private func canCommitBegin(expectedGeneration: UInt64) -> Bool {
        selectionGeneration == expectedGeneration
            && sessionID == nil
            && settings.device.capturesOnPhone
            && !settings.earphoneStoppedByUser
    }

    private func begin(expectedGeneration: UInt64, permissionAlreadyVerified: Bool = false) async {
        guard prepared, canCommitBegin(expectedGeneration: expectedGeneration),
              activeBegin?.generation != expectedGeneration else { return }
        beginSequence &+= 1
        let beginID = beginSequence
        activeBegin = (id: beginID, generation: expectedGeneration)
        defer {
            if activeBegin?.id == beginID { activeBegin = nil }
        }
        let resetIfStillOwned = { [self] in
            if activeBegin?.id == beginID, sessionID == nil { status = .off }
        }
        status = .starting
        await onWillClaimAudioSession?()
        guard canCommitBegin(expectedGeneration: expectedGeneration) else { resetIfStillOwned(); return }
        do {
            if !permissionAlreadyVerified {
                try await route.requestPermission()
                guard canCommitBegin(expectedGeneration: expectedGeneration) else { resetIfStillOwned(); return }
            }
            let id = UUID()
            try await store.saveIntent(.recording, sessionID: id)
            guard canCommitBegin(expectedGeneration: expectedGeneration) else {
                try? await store.saveIntent(.stopped, sessionID: id)
                resetIfStillOwned()
                return
            }
            sessionID = id
            localSessionStartedAt = nowDate()
        } catch {
            guard canCommitBegin(expectedGeneration: expectedGeneration) else { resetIfStillOwned(); return }
            status = .failed(Self.describe(error))
            return
        }
        if activeTransitionGeneration == expectedGeneration {
            activeTransitionGeneration = nil
        }
        // Clear any stale interruption observed while capture was off so first start never deadlocks.
        route.resetInterruption()
        sealedSeconds = 0; savedSeconds = 0; target = nil; retryAfter = 0; consecutiveFailures = 0
        lastPoll = nil; otherAudioSeen = false; recoveringFromInterruption = false
        hqFallbackActive = false; pendingHQUpgrade = false; suppressedHeadsetRetryForA2DPOnly = false
        log.record("start", ["device": settings.device.rawValue, "hq": "\(settings.preferBluetoothHighQualityRecording)", "route": route.snapshot.routeDescription])
        poll?.invalidate()
        if schedulePoll {
            let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.evaluate() }
            }
            RunLoop.main.add(timer, forMode: .common)
            poll = timer
        }
        evaluate(trigger: "start")
    }

    #if DEBUG
    func seedActiveSessionForTesting(sessionID: UUID = UUID(), startedAt: Date = Date()) {
        self.sessionID = sessionID
        self.localSessionStartedAt = startedAt
        self.lastStopRequestedAt = nil
        self.preexistingWatchSessionID = nil
        self.status = .recording
    }

    func tickForTesting() {
        evaluate(trigger: "poll")
    }

    func waitForPendingOperationsForTesting() async {
        while let op = operation {
            await op.value
            if operation == nil || pendingOperations == 0 { break }
        }
    }
    #endif

    private func end(expectedSessionID: UUID? = nil) async {
        guard let sessionID, expectedSessionID == nil || sessionID == expectedSessionID else { return }
        poll?.invalidate(); poll = nil
        log.record("stop", ["device": settings.device.rawValue])
        await perform(waiting: { [self] in
            guard self.sessionID == sessionID else { return }
            await finishEpoch(reason: .stopped)
            stopEngine()
            target = nil
            self.sessionID = nil
            self.localSessionStartedAt = nil
            self.isBluetoothHighQualityActive = false
            self.activeBluetoothHighQualityInputName = nil
            status = .off
            do {
                try await store.saveIntent(.stopped, sessionID: sessionID)
                // If another in-app owner (playback / voiceprint) holds an audio-session lease,
                // do not rip AVAudioSession out from under it.
                if !isAudioSessionYielded {
                    try await route.deactivate()
                }
            } catch { status = .failed(String(localized: "停止录音时出错：\(error.localizedDescription)")) }
        })
        requestDelivery()
    }

    // MARK: In-app audio

    /// Acquires a unique audio-session yield lease (or caller-pinned `id` for idempotent re-entry).
    /// Any concurrent caller awaits the in-flight capture pause/engine shutdown + route deactivation
    /// before returning so playback or voiceprint enrollment never races a stopping session.
    @discardableResult
    func acquireAudioSessionLease(id leaseID: UUID = UUID()) async -> UUID {
        let wasYielded = !audioSessionLeases.isEmpty
        audioSessionLeases.insert(leaseID)
        await awaitYieldShutdown(wasAlreadyYielded: wasYielded)
        return leaseID
    }

    /// Releases a previously acquired lease and reclaims capture only once all leases clear.
    func releaseAudioSessionLease(_ leaseID: UUID) {
        guard audioSessionLeases.remove(leaseID) != nil else { return }
        guard audioSessionLeases.isEmpty else { return }
        evaluate(trigger: "reclaim")
    }

    /// Recording playback and chat dictation reconfigure the shared session; capture steps aside until they end.
    func yieldAudioSession() async {
        _ = await acquireAudioSessionLease(id: Self.legacyYieldLeaseID)
    }

    func reclaimAudioSession() {
        releaseAudioSessionLease(Self.legacyYieldLeaseID)
    }

    private func awaitYieldShutdown(wasAlreadyYielded: Bool) async {
        if let activeYieldOperation {
            await activeYieldOperation.value
            return
        }
        guard !wasAlreadyYielded, sessionID != nil || onYieldShutdownForTesting != nil else { return }
        let testHook = onYieldShutdownForTesting
        let shutdown = Task { @MainActor [self] in
            if let testHook {
                await testHook()
                return
            }
            await perform(waiting: { [self] in
                await finishEpoch(reason: .paused)
                stopEngine()
                target = nil
                try? await route.deactivate()
            })
        }
        activeYieldOperation = shutdown
        await shutdown.value
        if activeYieldOperation == shutdown {
            activeYieldOperation = nil
        }
        if audioSessionLeases.isEmpty {
            evaluate(trigger: "reclaim")
        }
    }

    // MARK: Switching

    /// Polled while recording. Decides the target; switches run one at a time through `perform`.
    private func evaluate(trigger: String = "poll") {
        guard sessionID != nil, activeTransitionGeneration == nil, settings.device.capturesOnPhone else { return }
        let now = nowUptime()
        if trigger == "poll" {
            if let lastPoll, now - lastPoll > Self.latePoll {
                log.record("poll.late", ["gapMs": "\(Int((now - lastPoll) * 1000))"])
            }
            lastPoll = now
        }
        let snap = route.snapshot
        let isPhoneMode = settings.device == .phone
        let preferHQ = settings.preferBluetoothHighQualityRecording
        if !isPhoneMode {
            let otherAudio = snap.otherAudioPlaying
            if otherAudio { lastOtherAudio = now }
            if otherAudio != otherAudioSeen {
                otherAudioSeen = otherAudio
                log.record(otherAudio ? "otherAudio.started" : "otherAudio.stopped",
                           ["trigger": trigger, "busy": "\(pendingOperations > 0 || isAudioSessionYielded)"])
            }
        }
        guard !isAudioSessionYielded, pendingOperations == 0 else { return }
        if route.gate.interruptionActive {
            status = .interrupted
            return
        }
        refreshRouteMetadata()
        if target != nil, engine?.isRunning != true {
            // A route or configuration change stopped the engine without ending the stream.
            log.record("engine.stopped", ["route": snap.routeDescription])
            perform { [self] in
                await finishEpoch(reason: .interrupted)
                stopEngine()
                target = nil
            }
            schedulePostOperationEvaluate(trigger: "engineStopped")
            return
        }
        guard now >= retryAfter else { return }
        if isPhoneMode, preferHQ, pendingHQUpgrade, !isBluetoothHighQualityActive, !hqFallbackActive {
            pendingHQUpgrade = false
            perform { [self] in
                await apply(.active(.phoneBuiltIn(preferBluetoothHighQuality: true)))
            }
            return
        }
        let desired: Target
        if isPhoneMode {
            desired = .active(.phoneBuiltIn(preferBluetoothHighQuality: preferHQ))
        } else {
            let bypassOtherAudioForHQ = preferHQ && (snap.isBluetoothHighQualityActive || (snap.hasSupportedBluetoothHighQualityInput && !hqFallbackActive))
            if !bypassOtherAudioForHQ && now - lastOtherAudio < Self.quietDelay {
                desired = .standby(.otherAudioPlaying)
            } else if headsetName == nil || (suppressedHeadsetRetryForA2DPOnly && !snap.hasHeadsetInputPort) {
                desired = .standby(.headsetUnavailable)
            } else {
                desired = .active(.headset(preferBluetoothHighQuality: preferHQ))
            }
        }
        guard desired != target else { return }
        perform { [self] in await apply(desired) }
    }

    private func apply(_ desired: Target) async {
        guard sessionID != nil else { return }
        if case .standby(let reason) = desired, case .standby = target, route.mode == .standby {
            target = desired; status = reason
            return
        }
        let began = nowUptime()
        let shouldRetryOccupied = recoveringFromInterruption
        recoveringFromInterruption = false
        log.record("switch.begin", ["to": "\(desired)", "route": route.snapshot.routeDescription])
        // Input stops now; the encoder seals its last chunk while the route switches. Other audio
        // plays at call quality until A2DP returns, so the switch must not wait for the seal.
        let ending = endEpoch(reason: .paused)
        stopEngine()
        target = nil
        let standbyStatus: EarphoneCaptureStatus
        let shouldContinueConfigure: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.sessionID != nil
                && self.settings.device.capturesOnPhone
                && !self.settings.earphoneStoppedByUser
                && !self.isAudioSessionYielded
        }
        switch desired {
        case .active(let mode):
            await ending?.value
            pendingHQUpgrade = false
            do {
                try await route.configure(
                    mode,
                    retryIfOccupied: shouldRetryOccupied,
                    shouldContinue: shouldContinueConfigure
                )
                try await launchEpoch()
                refreshRouteMetadata()
                switch mode {
                case .phoneBuiltIn(let preferHQ):
                    // If AirPods HQ hot-plugged while configure() was in flight, keep `pendingHQUpgrade`
                    // alive and do not lock `hqFallbackActive = true` before trying the newly arrived port.
                    hqFallbackActive = preferHQ && !pendingHQUpgrade && route.snapshot.hasSupportedBluetoothHighQualityInput && !isBluetoothHighQualityActive
                case .headset(let preferHQ):
                    hqFallbackActive = preferHQ && !isBluetoothHighQualityActive
                case .standby:
                    break
                }
                suppressedHeadsetRetryForA2DPOnly = false
                target = desired; status = .recording
                consecutiveFailures = 0
                switched(to: desired, since: began)
                if pendingHQUpgrade {
                    schedulePostOperationEvaluate(trigger: "pendingHQUpgrade")
                }
                return
            } catch {
                stopEngine()
                refreshRouteMetadata()
                if error is CancellationError || route.gate.interruptionActive {
                    if route.gate.interruptionActive { status = .interrupted }
                    return
                }
                scheduleRetry(after: error, to: desired)
                switch mode {
                case .phoneBuiltIn:
                    standbyStatus = route.isMicrophoneOccupied(error)
                        ? .interrupted
                        : failureStatus(error, pending: .starting)
                case .headset:
                    if error as? EarphoneRouteError == .headsetUnavailable {
                        if !route.snapshot.hasHeadsetInputPort {
                            suppressedHeadsetRetryForA2DPOnly = true
                        }
                        standbyStatus = .headsetUnavailable
                    } else {
                        standbyStatus = failureStatus(error, pending: .starting)
                    }
                case .standby:
                    standbyStatus = failureStatus(error, pending: .starting)
                }
            }
        case .standby(let reason):
            standbyStatus = reason
        }
        // Standby, or a failed active switch (headset OR phone): keep an unsaved input alive
        // so iOS does not suspend the background app before retryAfter elapses.
        do {
            try await route.configure(
                .standby,
                retryIfOccupied: shouldRetryOccupied,
                shouldContinue: shouldContinueConfigure
            )
            try startKeepAlive()
            refreshRouteMetadata()
            target = .standby(standbyStatus)
            status = standbyStatus
            switched(to: .standby(standbyStatus), since: began)
            // Every switch still finishes its epoch before the next operation runs.
            await ending?.value
        } catch {
            await ending?.value
            stopEngine()
            if error is CancellationError || route.gate.interruptionActive {
                if route.gate.interruptionActive { status = .interrupted }
                return
            }
            scheduleRetry(after: error, to: .standby(standbyStatus))
            status = failureStatus(error, pending: standbyStatus)
        }
    }

    /// Keeps showing the state being switched to until the failure has repeated.
    private func failureStatus(_ error: any Error, pending: EarphoneCaptureStatus) -> EarphoneCaptureStatus {
        consecutiveFailures < Self.failuresBeforeError ? pending : .failed(Self.describe(error))
    }

    private func switched(to target: Target, since began: TimeInterval) {
        let elapsed = Int((nowUptime() - began) * 1000)
        log.record("switch.done", ["to": "\(target)", "ms": "\(elapsed)", "route": route.snapshot.routeDescription])
    }

    private func scheduleRetry(after error: any Error, to target: Target) {
        let delay = Self.retryDelays[min(consecutiveFailures, Self.retryDelays.count - 1)]
        consecutiveFailures += 1
        retryAfter = nowUptime() + delay
        log.record("switch.failed", ["to": "\(target)", "error": EarphoneCaptureLog.describe(error),
                                     "retryIn": "\(Int(delay))", "route": route.snapshot.routeDescription])
    }

    private func handle(_ event: EarphoneRouteEvent) {
        guard sessionID != nil else { return }
        log.record("audio.event", ["kind": "\(event)"])
        let shouldRecoverImmediately: Bool
        switch event {
        case .interruptionBegan:
            status = .interrupted
            shouldRecoverImmediately = false
        case .interruptionEnded:
            recoveringFromInterruption = true
            retryAfter = 0
            consecutiveFailures = 0
            shouldRecoverImmediately = true
        case .mediaServicesReset:
            recoveringFromInterruption = true
            retryAfter = 0
            consecutiveFailures = 0
            hqFallbackActive = false
            pendingHQUpgrade = false
            shouldRecoverImmediately = true
        }
        perform { [self] in
            await finishEpoch(reason: .interrupted)
            stopEngine()
            target = nil
        }
        if shouldRecoverImmediately {
            schedulePostOperationEvaluate(trigger: "\(event)")
        }
    }

    private func schedulePostOperationEvaluate(trigger: String) {
        let queued = operation
        Task { @MainActor [weak self] in
            await queued?.value
            self?.evaluate(trigger: trigger)
        }
    }

    /// Serializes every session and engine change; the poll skips while one is pending.
    private func perform(_ body: @escaping @MainActor () async -> Void) {
        let previous = operation
        pendingOperations += 1
        let releaseGrant = sessionID != nil ? beginBackgroundGrant?() : nil
        operation = Task { @MainActor [weak self] in
            defer { releaseGrant?() }
            await previous?.value
            await body()
            self?.pendingOperations -= 1
        }
    }

    private func perform(waiting body: @escaping @MainActor () async -> Void) async {
        perform(body)
        await operation?.value
    }

    // MARK: Capture

    private func launchEpoch() async throws {
        guard let sessionID else { throw CancellationError() }
        let epochID = UUID()
        try await store.beginEpoch(sessionID: sessionID, epochID: epochID, sourceDeviceID: deviceID)
        let engine = makeEngine()
        engine.onConfigurationChange = { [weak self] in
            self?.evaluate(trigger: "engineConfigChange")
        }
        let gate = route.gate
        let input: AudioCaptureInput
        do { input = try engine.start(inputAllowed: { gate.allowsInput() }) }
        catch {
            try await store.recordEpochInterruption(sessionID: sessionID, epochID: epochID,
                                                    sourceDeviceID: deviceID, reason: .failed)
            throw error
        }
        self.engine = engine
        epochFrames = 0
        let directory = encoderDirectory.appendingPathComponent(sessionID.uuidString).appendingPathComponent(epochID.uuidString)
        let store = store, device = deviceID, build = sourceBuild
        let worker = Task.detached(priority: .userInitiated) { [weak self] in
            try await CaptureEncoder.run(input: input, directory: directory, sessionID: sessionID,
                                         epochID: epochID, sourceDeviceID: device, sourceBuild: build,
                                         sourceKind: .phone, store: store) { [weak self] progress in
                // Never make the encoder wait for the main actor.
                Task { @MainActor [weak self] in self?.received(progress, epochID: epochID) }
            }
        }
        epoch = Epoch(sessionID: sessionID, id: epochID, worker: worker)
        Task { @MainActor [weak self] in
            let result = await worker.result
            self?.workerFinished(result, epochID: epochID)
        }
    }

    private func received(_ progress: CaptureProgress, epochID: UUID) {
        guard epoch?.id == epochID else { return }
        epochFrames = max(epochFrames, progress.frames)
        savedSeconds = sealedSeconds + Double(epochFrames) / AACSegmentWriter.sampleRate
        if progress.sealedChunkID != nil { requestDelivery() }
    }

    /// The stream ended on its own: the route changed, a call took the session, or encoding failed.
    private func workerFinished(_ result: Result<Int64, any Error>, epochID: UUID) {
        guard let epoch, epoch.id == epochID else { return }
        perform { [self] in
            guard self.epoch?.id == epochID else { return }
            self.epoch = nil
            stopEngine()
            target = nil
            await recordEnd(of: epoch, result: result, reason: .interrupted, observedFrames: epochFrames)
        }
        schedulePostOperationEvaluate(trigger: "workerFinished")
    }

    private func finishEpoch(reason: CaptureEndReason) async {
        await endEpoch(reason: reason)?.value
    }

    /// Stops input at once; the returned task seals the last chunk and records the epoch end.
    private func endEpoch(reason: CaptureEndReason) -> Task<Void, Never>? {
        guard let epoch else { return nil }
        self.epoch = nil
        engine?.stop()
        let frames = epochFrames
        return Task { @MainActor [self] in
            let result = await epoch.worker.result
            await recordEnd(of: epoch, result: result, reason: reason, observedFrames: frames)
        }
    }

    private func recordEnd(of epoch: Epoch, result: Result<Int64, any Error>, reason: CaptureEndReason,
                           observedFrames: Int64) async {
        do {
            switch result {
            case .success(let frames):
                try await store.recordEpochEnded(CaptureEpochEnded(sessionID: epoch.sessionID, epochID: epoch.id,
                    sourceDeviceID: deviceID, endFrame: frames, reason: reason))
            case .failure(let error):
                if case RecordingError.deletedSession(let id) = error, id == epoch.sessionID { break }
                let captureError = error as? AudioCaptureError
                let routeEnded = captureError == .unexpectedInputRoute || captureError == .discontinuousInput
                try await store.recordEpochInterruption(sessionID: epoch.sessionID, epochID: epoch.id,
                    sourceDeviceID: deviceID, lastObservedFrame: observedFrames, reason: routeEnded ? .interrupted : .failed)
                log.record("epoch.ended", ["error": EarphoneCaptureLog.describe(error), "frames": "\(observedFrames)"])
                if !routeEnded {
                    status = .failed(Self.describe(error))
                    let retryTarget: Target = .active(settings.device == .phone
                        ? .phoneBuiltIn(preferBluetoothHighQuality: settings.preferBluetoothHighQualityRecording)
                        : .headset(preferBluetoothHighQuality: settings.preferBluetoothHighQualityRecording))
                    scheduleRetry(after: error, to: retryTarget)
                }
            }
            sealedSeconds = try await store.sealedDuration(sessionID: epoch.sessionID)
            savedSeconds = sealedSeconds
        } catch RecordingError.deletedSession(let id) where id == epoch.sessionID {
        } catch { status = .failed(String(localized: "本机录音结束记录未保存：\(error.localizedDescription)")) }
        requestDelivery()
    }

    private func startKeepAlive() throws {
        let engine = makeEngine()
        engine.onConfigurationChange = { [weak self] in
            self?.evaluate(trigger: "engineConfigChange")
        }
        let input = try engine.start(inputAllowed: { true })
        self.engine = engine
        // Samples are discarded by design. If the engine stops, the poll/config-change sees it and switches again.
        keepAliveDrain = Task.detached {
            do { for try await _ in input.blocks {} } catch {}
        }
    }

    private func stopEngine() {
        engine?.onConfigurationChange = nil
        engine?.stop()
        engine = nil
        keepAliveDrain = nil
    }

    // MARK: Delivery

    func requestDelivery() {
        deliveryRequested = true
        guard prepared, !delivering else { return }
        delivering = true
        let releaseGrant = beginBackgroundGrant?()
        Task { @MainActor in
            defer {
                delivering = false
                releaseGrant?()
            }
            while deliveryRequested {
                deliveryRequested = false
                do {
                    let result = try await delivery.deliver(capturingSessionID: sessionID)
                    deliveryFailure = nil
                    if let deleted = result.deletionAwaitingStop { restartSession(afterDeleting: deleted) }
                    if result.changed { await onDelivered?(result.chunkIDs) }
                } catch {
                    // The ledger keeps everything; the next sealed chunk or foreground retries.
                    deliveryFailure = String(localized: "本机录音尚未存入资料库：\(error.localizedDescription)")
                    log.record("delivery.failed", ["error": EarphoneCaptureLog.describe(error)])
                    return
                }
            }
        }
    }

    /// Deleting the session being recorded stops it first, then recording continues in a new session.
    private func restartSession(afterDeleting deleted: UUID) {
        perform { [self] in
            guard sessionID == deleted else { return }
            await finishEpoch(reason: .stopped)
            stopEngine()
            target = nil
            let next = UUID()
            do {
                try await store.saveIntent(.recording, sessionID: next)
                sessionID = next
                localSessionStartedAt = nowDate()
                sealedSeconds = 0; savedSeconds = 0
            } catch {
                sessionID = nil
                localSessionStartedAt = nil
                poll?.invalidate(); poll = nil
                status = .failed(Self.describe(error))
            }
            requestDelivery()
        }
        schedulePostOperationEvaluate(trigger: "restartSession")
    }

    private static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
