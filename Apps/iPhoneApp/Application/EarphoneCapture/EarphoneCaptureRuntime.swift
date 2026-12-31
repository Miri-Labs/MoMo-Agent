import Foundation
import Observation
import MoMoArchive
import MoMoContracts
import MoMoLink
import MoMoRecording

enum EarphoneCaptureStatus: Equatable {
    case off, starting, recording, interrupted
    case failed(String)
}

struct CaptureDeviceSwitchNotice: Equatable, Identifiable, Sendable {
    enum Tone: Equatable, Sendable { case info, warning }
    var id = UUID()
    let symbol: String
    let title: String
    var detail: String? = nil
    var tone: Tone = .info
}

/// Continuous capture on iPhone. Automatically prefers iOS 26 full-bandwidth AirPods HQ mic when
/// a supported headset is connected and falls back silently to the built-in mic without degrading
/// A2DP playback.
@MainActor @Observable
final class EarphoneCaptureRuntime {
    private static let pollInterval: TimeInterval = 0.25
    private static let latePoll: TimeInterval = 0.5
    /// A failed switch retries after 1 s, then backs off up to a minute, so a stuck route is not churned.
    private static let retryDelays: [TimeInterval] = [1, 3, 6, 12, 24, 48, 60]
    /// Transient route errors recover automatically; only repeated failures are surfaced.
    private static let failuresBeforeError = 3

    private enum RouteState: Equatable {
        case recording
        case standbyKeepAlive
    }

    private struct Epoch {
        let sessionID: UUID
        let id: UUID
        let worker: Task<Int64, any Error>
    }

    let settings: CaptureDeviceSettings
    private(set) var status: EarphoneCaptureStatus = .off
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
        case .watch:
            return String(localized: "Apple Watch")
        }
    }

    @ObservationIgnored var onWillClaimAudioSession: (@MainActor () async -> Void)?
    @ObservationIgnored var onDelivered: (@MainActor ([UUID]) async -> Void)?
    @ObservationIgnored var onPublishCaptureLease: (@MainActor (_ lease: CaptureLease, _ awaitPeerReply: Bool) async -> StatusSnapshot?)?
    @ObservationIgnored var currentWatchObservation: (@MainActor () -> WatchStatusObservation?)?
    @ObservationIgnored var beginBackgroundGrant: (() -> (@Sendable () -> Void)?)?
    @ObservationIgnored var onYieldShutdownForTesting: (@MainActor () async -> Void)?

    @ObservationIgnored private let store: RecordingStore
    @ObservationIgnored private let delivery: EarphoneLocalDelivery
    @ObservationIgnored private let route: any CaptureRouteControlling
    @ObservationIgnored private let makeEngine: @MainActor () -> any CaptureEngineRunning
    @ObservationIgnored private let nowUptime: () -> TimeInterval
    @ObservationIgnored private let nowDate: () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let startupTimeout: Duration
    @ObservationIgnored private let schedulePoll: Bool
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let sourceBuild: String
    @ObservationIgnored private let encoderDirectory: URL
    @ObservationIgnored private var prepared = false
    @ObservationIgnored private var sessionID: UUID?
    @ObservationIgnored private var selectionGeneration: UInt64 = 0
    @ObservationIgnored private var activeTransitionGeneration: UInt64?
    @ObservationIgnored private var beginSequence: UInt64 = 0
    @ObservationIgnored private var activeBegin: (id: UInt64, generation: UInt64)?
    @ObservationIgnored private var connectedHeadsetName: String?
    @ObservationIgnored private var hadSupportedHQInput = false
    @ObservationIgnored private var pendingHQUpgrade = false
    @ObservationIgnored private var routeState: RouteState?
    @ObservationIgnored private var engine: (any CaptureEngineRunning)?
    @ObservationIgnored private var keepAliveDrain: Task<Void, Never>?
    @ObservationIgnored private var epoch: Epoch?
    @ObservationIgnored private var epochFrames: Int64 = 0
    @ObservationIgnored private var sealedSeconds: TimeInterval = 0
    @ObservationIgnored private var poll: Timer?
    @ObservationIgnored private var retryAfter: TimeInterval = 0
    @ObservationIgnored private var consecutiveFailures = 0
    @ObservationIgnored private let log: EarphoneCaptureLog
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
        startupTimeout: Duration = .seconds(3),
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
        self.startupTimeout = startupTimeout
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
        route.onRouteChanged = { [weak self] in self?.handleRouteChanged() }
    }

    // MARK: Lifecycle

    /// iOS only lets an app start recording in the foreground, so automatic start happens here.
    /// Cold-start auto-resume never increments `CaptureLease.lamport`, so a newer Watch claim always wins.
    func foreground() async {
        await prepare()
        refreshRouteMetadata()
        guard activeTransitionGeneration == nil, settings.device.capturesOnPhone, !settings.earphoneStoppedByUser else { return }
        if sessionID == nil {
            await autoResumeCapture()
        } else {
            // An interruption is not guaranteed to deliver its end; returning to the app retries.
            if route.gate.interruptionActive {
                route.resetInterruption()
                recoveringFromInterruption = true
                routeState = nil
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
        defer { if activeTransitionGeneration == generation { activeTransitionGeneration = nil } }
        let priorWatch = currentWatchObservation?()
        guard await makeBeforeBreakStartPhone(generation: generation) else { return }
        guard selectionGeneration == generation else { return }
        let lease = settings.commitPhoneCaptureClaim()
        await finishPhoneClaim(lease: lease, generation: generation, priorWatch: priorWatch, isDeviceSwitch: false)
    }

    func stop() async {
        selectionGeneration &+= 1
        activeTransitionGeneration = nil
        let lease = settings.commitPhoneStopped()
        watchActiveWarning = nil
        if sessionID == nil { activeBegin = nil; status = .off }
        await end()
        _ = await onPublishCaptureLease?(lease, false)
    }

    func select(_ device: CaptureDevice) async {
        guard settings.device != device else { return }
        selectionGeneration &+= 1
        let generation = selectionGeneration
        activeTransitionGeneration = generation
        defer { if activeTransitionGeneration == generation { activeTransitionGeneration = nil } }
        let wasLocalActive = isActive
        if device.capturesOnPhone {
            // Make-before-Break: confirm local iPhone capture is actually running BEFORE mutating
            // settings.device or advancing CaptureLease so Watch is never killed on a failed start.
            let priorWatch = currentWatchObservation?()
            guard await makeBeforeBreakStartPhone(generation: generation) else {
                guard selectionGeneration == generation else { return }
                let detail = if case .failed(let message) = status {
                    String(localized: "已保持 Apple Watch 录音。\(message)")
                } else {
                    String(localized: "已保持 Apple Watch 录音。")
                }
                postNotice(CaptureDeviceSwitchNotice(
                    symbol: device.symbol, title: String(localized: "iPhone 录音启动失败"),
                    detail: detail, tone: .warning
                ))
                return
            }
            guard selectionGeneration == generation else { return }
            let lease = settings.commitPhoneCaptureClaim()
            await finishPhoneClaim(lease: lease, generation: generation, priorWatch: priorWatch, isDeviceSwitch: true)
        } else {
            if wasLocalActive {
                await end()
                guard selectionGeneration == generation else { return }
            }
            let lease = settings.commitReleaseToWatch()
            if !wasLocalActive { activeBegin = nil; status = .off }
            watchActiveWarning = nil
            if activeTransitionGeneration == generation { activeTransitionGeneration = nil }
            _ = await onPublishCaptureLease?(lease, false)
            guard selectionGeneration == generation else { return }
            postNotice(CaptureDeviceSwitchNotice(
                symbol: CaptureDevice.watch.symbol,
                title: String(localized: "已切换到 Apple Watch 录音"),
                detail: wasLocalActive
                    ? String(localized: "已停止 iPhone 录音，请在手表开始录音。")
                    : String(localized: "请在 Apple Watch 上开始录音。")
            ))
        }
    }

    private func finishPhoneClaim(
        lease: CaptureLease,
        generation: UInt64,
        priorWatch: WatchStatusObservation?,
        isDeviceSwitch: Bool
    ) async {
        if activeTransitionGeneration == generation { activeTransitionGeneration = nil }
        if pendingHQUpgrade { schedulePostOperationEvaluate(trigger: "pendingHQUpgrade") }
        let reply = await onPublishCaptureLease?(lease, true)
        guard selectionGeneration == generation, settings.device.capturesOnPhone else { return }
        if let reply {
            // Reconcile interactive reply immediately (idempotent with async WatchConnectivity callback)
            // so a concurrent Watch tie-break win yields Phone on the exact same turn.
            handleWatchStatusObservation(WatchStatusObservation(snapshot: reply, observedAt: nowDate(), restored: false))
            guard selectionGeneration == generation, settings.device.capturesOnPhone else { return }
        }
        let priorRecentlyActive = CaptureLease.isWatchRecentlyActive(
            snapshot: priorWatch?.snapshot, restored: priorWatch?.restored ?? false,
            observedAt: priorWatch?.observedAt, now: nowDate()
        )
        let replyReport: WatchCaptureStatus? = if case .watch(let value) = reply?.payload { value } else { nil }
        let priorReport: WatchCaptureStatus? = if case .watch(let value) = priorWatch?.snapshot.payload { value } else { nil }
        var detail: String?
        var tone: CaptureDeviceSwitchNotice.Tone = .info
        if let replyReport, replyReport.activity == .idle || replyReport.activity == .stopped {
            watchActiveWarning = nil
            if priorRecentlyActive { detail = String(localized: "已自动停止 Apple Watch 录音。") }
        } else if priorRecentlyActive {
            tone = .warning
            if priorReport?.captureLease == nil, replyReport == nil {
                watchActiveWarning = String(localized: "检测到旧版 Apple Watch 正在录音，请更新手表 App 或在手表手动停止。")
                detail = String(localized: "检测到旧版手表正在录音，请更新手表 App 或在手表手动停止。")
            } else {
                watchActiveWarning = String(localized: "Apple Watch 暂不在线，重连后将自动停止手表录音；如需立即停止也可在手表手动操作。")
                detail = String(localized: "手表暂不在线，重连后将自动停止。")
            }
        } else {
            watchActiveWarning = nil
        }
        if isDeviceSwitch {
            postNotice(CaptureDeviceSwitchNotice(
                symbol: CaptureDevice.phone.symbol,
                title: String(localized: "已切换到 iPhone 录音"),
                detail: detail ?? String(localized: "使用 iPhone 麦克风录制，蓝牙耳机听歌保持高音质。"),
                tone: tone
            ))
        } else if let detail {
            postNotice(CaptureDeviceSwitchNotice(
                symbol: CaptureDevice.phone.symbol,
                title: String(localized: "iPhone 已开始录音"),
                detail: detail,
                tone: tone
            ))
        }
    }

    func dismissSwitchNotice() {
        switchNoticeDismissTask?.cancel()
        switchNoticeDismissTask = nil
        switchNotice = nil
    }

    /// Reconciles incoming Watch snapshots (live or restored applicationContext) using the shared
    /// clock-free `CaptureLease` CRDT.
    func handleWatchStatusObservation(_ observation: WatchStatusObservation?) {
        guard let observation, case .watch(let report) = observation.snapshot.payload else { return }
        let localLease = settings.captureLease
        let isLocalCapturing = isActive || activeTransitionGeneration != nil
        let outcome = CaptureLease.reconcile(
            local: localLease, remote: report.captureLease,
            localRole: .phone, isLocalCapturing: isLocalCapturing
        )
        if outcome.didChange {
            settings.applyMergedLease(outcome.merged, switchToWatch: false)
        }
        // During an in-flight `select(.phone)` before commit, ignore the unchanged pre-existing Watch
        // lease we are switching away from; only yield if a newer Watch claim arrived mid-transition.
        if outcome.shouldYieldToPeer,
           isLocalCapturing || settings.device.capturesOnPhone,
           activeTransitionGeneration == nil || outcome.didChange {
            let wasTieBreak = report.captureLease?.lamport == localLease.lamport && localLease.holder == .phone
            let sessionToStop = sessionID
            selectionGeneration &+= 1
            activeTransitionGeneration = nil
            settings.applyMergedLease(outcome.merged, switchToWatch: true)
            watchActiveWarning = nil
            if isLocalCapturing {
                let generation = selectionGeneration
                if sessionToStop == nil { activeBegin = nil; status = .off }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.end(expectedSessionID: sessionToStop)
                    guard self.selectionGeneration == generation else { return }
                    self.postNotice(CaptureDeviceSwitchNotice(
                        symbol: CaptureDevice.watch.symbol,
                        title: String(localized: "已切换到 Apple Watch 录音"),
                        detail: wasTieBreak
                            ? String(localized: "检测到手表同时在录，已保留 Apple Watch 录音。")
                            : String(localized: "检测到手表开始录音，已自动停止 iPhone 录音。")
                    ))
                }
            }
            return
        }
        if outcome.shouldSuppressAutoResume {
            settings.select(.watch)
            watchActiveWarning = nil
            return
        }
        if outcome.shouldReassertLocalWin, settings.device.capturesOnPhone {
            let winningLease = outcome.merged
            Task { @MainActor [weak self] in _ = await self?.onPublishCaptureLease?(winningLease, false) }
        }
        guard !observation.restored, observation.observedAt != nil else { return }
        if report.activity == .idle || report.activity == .stopped {
            let hadWarning = watchActiveWarning != nil
            watchActiveWarning = nil
            if hadWarning, settings.device.capturesOnPhone, switchNotice?.tone == .warning {
                postNotice(CaptureDeviceSwitchNotice(
                    symbol: settings.device.symbol,
                    title: String(localized: "已切换到 iPhone 录音"),
                    detail: String(localized: "Apple Watch 录音已自动停止。")
                ))
            }
        } else if report.captureLease == nil, report.activity.isCaptureActive, settings.device.capturesOnPhone {
            watchActiveWarning = String(localized: "检测到旧版 Apple Watch 正在录音，请更新手表 App 或在手表手动停止。")
        }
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

    @discardableResult
    private func refreshRouteMetadata(from snapshot: EarphoneRouteSnapshot? = nil) -> EarphoneRouteSnapshot {
        let snap = snapshot ?? route.snapshot
        connectedHeadsetName = snap.connectedHeadsetName
        isBluetoothHighQualityActive = snap.isBluetoothHighQualityActive
        activeBluetoothHighQualityInputName = snap.activeBluetoothHighQualityInputName
        hadSupportedHQInput = snap.hasSupportedBluetoothHighQualityInput
        return snap
    }

    private func handleRouteChanged() {
        let previousHeadset = connectedHeadsetName
        let previousSupportedHQ = hadSupportedHQInput
        let previousHQActive = isBluetoothHighQualityActive
        _ = refreshRouteMetadata()
        let headsetChanged = connectedHeadsetName != previousHeadset
        // Only treat `hqInputNewlyAvailable` as a fresh upgrade opportunity when idle; during an
        // in-flight configure(), `setActive(false)` / category switches can momentarily flicker
        // `availableInputs` for the same headset and must not trigger an infinite retry loop.
        let hqUpgradeTrigger = headsetChanged || (pendingOperations == 0 && !previousSupportedHQ && hadSupportedHQInput)
        let isIdleActiveRecording = routeState == .recording
            && pendingOperations == 0 && !isAudioSessionYielded && !route.gate.interruptionActive
        if hqUpgradeTrigger {
            hqFallbackActive = false
        } else if isIdleActiveRecording && previousHQActive && !isBluetoothHighQualityActive {
            hqFallbackActive = true
        }
        if !hadSupportedHQInput {
            pendingHQUpgrade = false
        } else if sessionID != nil,
                  settings.device.capturesOnPhone || activeTransitionGeneration != nil,
                  hqUpgradeTrigger,
                  !isBluetoothHighQualityActive, !hqFallbackActive {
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

    private func openLocalSession(generation: UInt64, requirePhoneSetting: Bool) async -> UUID? {
        await prepare()
        let canCommit = { [self] in
            selectionGeneration == generation && sessionID == nil
                && (!requirePhoneSetting || (settings.device.capturesOnPhone && !settings.earphoneStoppedByUser))
        }
        guard prepared, canCommit(), activeBegin?.generation != generation else { return nil }
        beginSequence &+= 1
        let beginID = beginSequence
        activeBegin = (id: beginID, generation: generation)
        defer { if activeBegin?.id == beginID { activeBegin = nil } }
        let resetIfOwned = { [self] in if activeBegin?.id == beginID, sessionID == nil { status = .off } }
        status = .starting
        await onWillClaimAudioSession?()
        guard canCommit() else { resetIfOwned(); return nil }
        do {
            try await route.requestPermission()
            guard canCommit() else { resetIfOwned(); return nil }
            let id = UUID()
            try await store.saveIntent(.recording, sessionID: id)
            guard canCommit() else {
                try? await store.saveIntent(.stopped, sessionID: id)
                resetIfOwned()
                return nil
            }
            sessionID = id
            route.resetInterruption()
            sealedSeconds = 0; savedSeconds = 0; routeState = nil; retryAfter = 0; consecutiveFailures = 0
            lastPoll = nil; recoveringFromInterruption = false; hqFallbackActive = false; pendingHQUpgrade = false
            log.record("start", ["device": CaptureDevice.phone.rawValue, "route": refreshRouteMetadata().routeDescription])
            return id
        } catch {
            guard canCommit() else { resetIfOwned(); return nil }
            status = .failed(Self.describe(error))
            return nil
        }
    }

    private func activatePhoneRecording(
        retryIfOccupied: Bool,
        shouldContinue: @escaping @MainActor () -> Bool
    ) async throws {
        try await route.configure(.phoneBuiltIn, retryIfOccupied: retryIfOccupied, shouldContinue: shouldContinue)
        try Task.checkCancellation()
        guard shouldContinue() else { throw CancellationError() }
        let snap = refreshRouteMetadata()
        if isBluetoothHighQualityActive {
            pendingHQUpgrade = false
            hqFallbackActive = false
        } else {
            // If AirPods HQ hot-plugged while configure() was in flight, keep `pendingHQUpgrade`
            // alive and do not lock `hqFallbackActive = true` before trying the newly arrived port.
            hqFallbackActive = !pendingHQUpgrade && snap.hasSupportedBluetoothHighQualityInput
        }
        consecutiveFailures = 0
        try await launchEpoch()
        try Task.checkCancellation()
        guard shouldContinue() else { throw CancellationError() }
        routeState = .recording
        status = .recording
    }

    private func teardownSession(id: UUID) async throws {
        await finishEpoch(reason: .stopped)
        stopEngine()
        routeState = nil
        sessionID = nil
        isBluetoothHighQualityActive = false
        activeBluetoothHighQualityInputName = nil
        try await store.saveIntent(.stopped, sessionID: id)
        // If another in-app owner (playback / voiceprint) holds an audio-session lease,
        // do not rip AVAudioSession out from under it.
        if !isAudioSessionYielded { try await route.deactivate() }
    }

    /// Make-before-Break local startup: verifies permission, configures `.phoneBuiltIn`, and launches
    /// an active recording epoch before committing `settings.device` or advancing `CaptureLease`.
    private func makeBeforeBreakStartPhone(generation: UInt64) async -> Bool {
        guard let id = await openLocalSession(generation: generation, requirePhoneSetting: false) else { return false }
        var startError: (any Error)?
        var timedOut = false
        await perform(waiting: { [self] in
            let isStillValid: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.selectionGeneration == generation && self.sessionID == id && !self.isAudioSessionYielded && !Task.isCancelled
            }
            guard isStillValid() else { startError = CancellationError(); return }
            let startTask = Task { @MainActor [self] in
                try await self.activatePhoneRecording(retryIfOccupied: false, shouldContinue: isStillValid)
            }
            let timeout = self.startupTimeout
            let timeoutTask = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                timedOut = true
                startTask.cancel()
            }
            defer { timeoutTask.cancel() }
            do {
                try await startTask.value
            } catch {
                startError = error
                try? await self.teardownSession(id: id)
            }
        })
        if let startError {
            guard selectionGeneration == generation else {
                if sessionID == nil { status = .off }
                return false
            }
            status = .failed(timedOut ? String(localized: "iPhone 麦克风启动超时，请稍后重试。") : Self.describe(startError))
            return false
        }
        guard selectionGeneration == generation, sessionID == id, routeState == .recording else {
            await end(expectedSessionID: id)
            return false
        }
        startPollTimerIfNeeded()
        return true
    }

    /// Cold-start / foreground auto-resume when already on `.phone`. Never advances `CaptureLease.lamport`.
    private func autoResumeCapture() async {
        guard prepared, sessionID == nil, settings.device.capturesOnPhone,
              !settings.earphoneStoppedByUser, activeTransitionGeneration == nil else { return }
        selectionGeneration &+= 1
        let generation = selectionGeneration
        activeTransitionGeneration = generation
        defer { if activeTransitionGeneration == generation { activeTransitionGeneration = nil } }
        guard await openLocalSession(generation: generation, requirePhoneSetting: true) != nil else { return }
        if activeTransitionGeneration == generation { activeTransitionGeneration = nil }
        startPollTimerIfNeeded()
        evaluate(trigger: "start")
        if settings.captureLease.holder == .phone {
            let persistedLease = settings.captureLease
            Task { @MainActor [weak self] in _ = await self?.onPublishCaptureLease?(persistedLease, false) }
        }
    }

    private func startPollTimerIfNeeded() {
        poll?.invalidate()
        guard schedulePoll else { return }
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }

    #if DEBUG
    func seedActiveSessionForTesting(sessionID: UUID = UUID()) {
        self.sessionID = sessionID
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
            status = .off
            do { try await teardownSession(id: sessionID) }
            catch { status = .failed(String(localized: "停止录音时出错：\(error.localizedDescription)")) }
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
                routeState = nil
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
        guard !isAudioSessionYielded, pendingOperations == 0 else { return }
        if route.gate.interruptionActive {
            status = .interrupted
            return
        }
        refreshRouteMetadata(from: snap)
        if routeState != nil, engine?.isRunning != true {
            // A route or configuration change stopped the engine without ending the stream.
            log.record("engine.stopped", ["route": snap.routeDescription])
            perform { [self] in
                await finishEpoch(reason: .interrupted)
                stopEngine()
                routeState = nil
            }
            schedulePostOperationEvaluate(trigger: "engineStopped")
            return
        }
        guard now >= retryAfter else { return }
        if pendingHQUpgrade, !isBluetoothHighQualityActive, !hqFallbackActive {
            pendingHQUpgrade = false
            perform { [self] in await applyActiveCapture() }
            return
        }
        guard routeState != .recording else { return }
        perform { [self] in await applyActiveCapture() }
    }

    private func applyActiveCapture() async {
        guard sessionID != nil else { return }
        let began = nowUptime()
        let shouldRetryOccupied = recoveringFromInterruption
        recoveringFromInterruption = false
        log.record("switch.begin", ["to": "recording", "route": route.snapshot.routeDescription])
        await finishEpoch(reason: .paused)
        stopEngine()
        routeState = nil
        pendingHQUpgrade = false
        let shouldContinueConfigure: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.sessionID != nil
                && self.settings.device.capturesOnPhone
                && !self.settings.earphoneStoppedByUser
                && !self.isAudioSessionYielded
        }
        let standbyStatus: EarphoneCaptureStatus
        do {
            try await activatePhoneRecording(retryIfOccupied: shouldRetryOccupied, shouldContinue: shouldContinueConfigure)
            switched(to: "recording", since: began)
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
            scheduleRetry(after: error, to: "recording")
            standbyStatus = route.isMicrophoneOccupied(error)
                ? .interrupted
                : failureStatus(error, pending: .starting)
        }
        // Failed active switch: keep an unsaved standby input alive so iOS does not suspend the
        // background app before retryAfter elapses.
        do {
            try await route.configure(
                .standby,
                retryIfOccupied: shouldRetryOccupied,
                shouldContinue: shouldContinueConfigure
            )
            try startKeepAlive()
            refreshRouteMetadata()
            routeState = .standbyKeepAlive
            status = standbyStatus
            switched(to: "standby(\(standbyStatus))", since: began)
        } catch {
            stopEngine()
            if error is CancellationError || route.gate.interruptionActive {
                if route.gate.interruptionActive { status = .interrupted }
                return
            }
            scheduleRetry(after: error, to: "standby")
            status = failureStatus(error, pending: standbyStatus)
        }
    }

    /// Keeps showing the state being switched to until the failure has repeated.
    private func failureStatus(_ error: any Error, pending: EarphoneCaptureStatus) -> EarphoneCaptureStatus {
        consecutiveFailures < Self.failuresBeforeError ? pending : .failed(Self.describe(error))
    }

    private func switched(to target: String, since began: TimeInterval) {
        let elapsed = Int((nowUptime() - began) * 1000)
        log.record("switch.done", ["to": target, "ms": "\(elapsed)", "route": route.snapshot.routeDescription])
    }

    private func scheduleRetry(after error: any Error, to target: String) {
        let delay = Self.retryDelays[min(consecutiveFailures, Self.retryDelays.count - 1)]
        consecutiveFailures += 1
        retryAfter = nowUptime() + delay
        log.record("switch.failed", ["to": target, "error": EarphoneCaptureLog.describe(error),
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
            routeState = nil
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
            routeState = nil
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
                    scheduleRetry(after: error, to: "recording")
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
            routeState = nil
            let next = UUID()
            do {
                try await store.saveIntent(.recording, sessionID: next)
                sessionID = next
                sealedSeconds = 0; savedSeconds = 0
            } catch {
                sessionID = nil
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
