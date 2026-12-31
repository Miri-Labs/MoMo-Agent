import AVFAudio
import Foundation
import MoMoArchive
import MoMoRecording

/// Thread-safe holder for NotificationCenter tokens so `EarphoneAudioRoute.deinit` can clean up
/// observers safely without `@MainActor` isolation constraints.
private final class RouteObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func add(_ token: NSObjectProtocol) {
        lock.withLock { tokens.append(token) }
    }

    func removeAll() {
        let removed = lock.withLock {
            let copy = tokens
            tokens.removeAll()
            return copy
        }
        for token in removed {
            NotificationCenter.default.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

private final class AtomicCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

/// Owns the shared `AVAudioSession` while iPhone capture runs. Every switch deactivates the session
/// first: in the background iOS refuses a category change on an active session (`'!int'`).
@MainActor
final class EarphoneAudioRoute: CaptureRouteControlling {
    nonisolated private static let operationQueue = DispatchQueue(label: "com.momoagent.ios.earphone-route")
    nonisolated private static let hqNegotiationTimeout: TimeInterval = 1
    nonisolated private static let builtInLinkTimeout: TimeInterval = 0.5
    let gate = EarphoneInputGate()
    var onEvent: (@MainActor (EarphoneRouteEvent) -> Void)?
    var onRouteChanged: (@MainActor () -> Void)?
    private(set) var mode: EarphoneRouteMode?
    private let observerBag = RouteObserverBag()
    private var deliveringEvents = false
    private var closed = false
    /// Tracks real activation state serialized on `operationQueue` so a failed or cancelled
    /// mid-configuration session is never left active without rollback.
    nonisolated private let sessionActiveLock = NSLock()
    nonisolated(unsafe) private var sessionIsActive = false

    private nonisolated static var supportsBluetoothHighQualityAPI: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    init() {
        let center = NotificationCenter.default
        let gate = gate
        observerBag.add(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
            Self.operationQueue.async { @Sendable [weak self] in
                let observation = gate.beginObservation()
                let ports = Self.currentInputSnapshots()
                _ = gate.commitRouteObservation(observation, ports: ports)
                Task { @MainActor [weak self] in self?.onRouteChanged?() }
            }
        })
        observerBag.add(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if type == .began {
                gate.interruptionBegan()
            } else {
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                gate.interruptionEnded(shouldResume: shouldResume)
            }
            Task { @MainActor [weak self] in self?.deliverPendingEvents() }
        })
        observerBag.add(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            gate.mediaServicesReset()
            Task { @MainActor [weak self] in self?.deliverPendingEvents() }
        })
    }

    private func deliverPendingEvents() {
        guard !closed, !deliveringEvents else { return }
        deliveringEvents = true
        defer { deliveringEvents = false }
        while !closed {
            let events = gate.takeEvents()
            guard !events.isEmpty else { return }
            for event in events {
                guard !closed else { return }
                // An interruption or reset leaves the session inactive; the next switch must reactivate it.
                mode = nil
                if case .mediaServicesReset = event {
                    setSessionActiveFlag(false)
                }
                onEvent?(event)
            }
        }
    }

    nonisolated private func setSessionActiveFlag(_ active: Bool) {
        sessionActiveLock.withLock { sessionIsActive = active }
    }

    nonisolated private func isSessionActiveFlag() -> Bool {
        sessionActiveLock.withLock { sessionIsActive }
    }

    var snapshot: EarphoneRouteSnapshot {
        EarphoneRouteSnapshot(
            connectedHeadsetName: connectedHeadsetName,
            isBluetoothHighQualityActive: isBluetoothHighQualityActive,
            hasSupportedBluetoothHighQualityInput: hasSupportedBluetoothHighQualityInput,
            activeBluetoothHighQualityInputName: activeBluetoothHighQualityInputName,
            routeDescription: routeDescription
        )
    }

    /// Connected Bluetooth headset name (detected via HQ input or Bluetooth A2DP/LE output).
    var connectedHeadsetName: String? {
        let session = AVAudioSession.sharedInstance()
        if let input = session.availableInputs?.first(where: Self.supportsBluetoothHighQualityPort) {
            return input.portName
        }
        let bluetooth: Set<AVAudioSession.Port> = [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE]
        return session.currentRoute.outputs.first { bluetooth.contains($0.portType) }?.portName
    }

    /// True when the active input port is running iOS 26 full-bandwidth Bluetooth recording.
    var isBluetoothHighQualityActive: Bool {
        AVAudioSession.sharedInstance().currentRoute.inputs.contains(where: Self.isBluetoothHighQualityPort)
    }

    /// True when any available input port advertises iOS 26 Bluetooth high-quality recording support.
    var hasSupportedBluetoothHighQualityInput: Bool {
        AVAudioSession.sharedInstance().availableInputs?.contains(where: Self.supportsBluetoothHighQualityPort) == true
    }

    /// Human-readable active Bluetooth HQ microphone name, or `nil` when using the iPhone built-in mic.
    var activeBluetoothHighQualityInputName: String? {
        AVAudioSession.sharedInstance().currentRoute.inputs
            .first(where: Self.isBluetoothHighQualityPort)?.portName
    }

    /// A new user-visible attempt; a later interruption still closes the gate again.
    func resetInterruption() { gate.resetInterruption() }

    func requestPermission() async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw EarphoneRouteError.permissionDenied }
    }

    func isMicrophoneOccupied(_ error: any Error) -> Bool {
        Self.microphoneIsOccupied(error)
    }

    nonisolated static func categoryOptions(for mode: EarphoneRouteMode, enableIOS26HighQuality: Bool = true) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]
        if mode == .phoneBuiltIn, enableIOS26HighQuality, #available(iOS 26.0, *) {
            options.insert(.bluetoothHighQualityRecording)
        }
        return options
    }

    nonisolated static func expectedInput(for mode: EarphoneRouteMode, enableIOS26HighQuality: Bool = true) -> EarphoneInputGate.ExpectedInput {
        mode.expectedInput(highQualityEnabled: enableIOS26HighQuality && supportsBluetoothHighQualityAPI)
    }

    nonisolated static func microphoneIsOccupied(_ error: any Error) -> Bool {
        let native = error as NSError
        guard native.domain == NSOSStatusErrorDomain,
              let rawValue = AVAudioSession.ErrorCode.RawValue(exactly: native.code) else { return false }
        switch AVAudioSession.ErrorCode(rawValue: rawValue) {
        case .insufficientPriority,
             .cannotInterruptOthers,
             .siriIsRecording,
             .isBusy,
             .cannotStartRecording,
             .resourceNotAvailable:
            return true
        default:
            return false
        }
    }

    static func runOccupiedRetry(
        maxAttempts: Int = 4,
        retryDelay: Duration = .milliseconds(250),
        shouldContinue: @MainActor () -> Bool,
        operation: @MainActor () async throws -> Void
    ) async throws {
        try await OccupiedMicrophoneRetry.run(
            maxAttempts: maxAttempts,
            retryDelay: retryDelay,
            isOccupied: Self.microphoneIsOccupied,
            shouldContinue: shouldContinue,
            operation: operation
        )
    }

    nonisolated static func negotiatePhoneBuiltInInput(
        hasHQPort: Bool,
        selectHQ: () throws -> Bool,
        selectBuiltIn: () throws -> Bool
    ) throws -> Bool {
        if hasHQPort {
            if (try? selectHQ()) == true { return true }
        }
        return try selectBuiltIn()
    }

    /// Blocking session calls run on a serial queue. A failed or cancelled switch rolls back any
    /// partial activation and leaves `mode` nil so subsequent switches never collide with an active
    /// background session (`'!int'`).
    func configure(
        _ next: EarphoneRouteMode,
        retryIfOccupied: Bool = false,
        shouldContinue: (@MainActor () -> Bool)? = nil
    ) async throws {
        mode = nil
        let checkContinue: @MainActor () -> Bool = { [gate] in
            !gate.interruptionActive && (shouldContinue?() ?? true)
        }
        do {
            try await OccupiedMicrophoneRetry.run(
                maxAttempts: retryIfOccupied ? 4 : 1,
                isOccupied: Self.microphoneIsOccupied,
                shouldContinue: checkContinue,
                operation: { [self] in
                    try await configureOnce(next)
                }
            )
            mode = next
        } catch {
            if isSessionActiveFlag() {
                try? await deactivate()
            }
            throw error
        }
    }

    private func configureOnce(_ next: EarphoneRouteMode) async throws {
        let gate = gate
        let cancelFlag = AtomicCancellationFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                Self.operationQueue.async { @Sendable [self] in
                    var activatedNow = false
                    let isAborted: () -> Bool = { cancelFlag.isCancelled || gate.interruptionActive }
                    do {
                        gate.setExpected(.none, matched: false)
                        let session = AVAudioSession.sharedInstance()
                        if isSessionActiveFlag() {
                            try? Self.deactivateSession(on: session, clearPreferredInput: false)
                            setSessionActiveFlag(false)
                        }
                        guard !isAborted() else { throw CancellationError() }
                        let category = try Self.activateSessionWithHQFallback(on: session, for: next, isAborted: isAborted)
                        let expected = category.expected
                        activatedNow = true
                        setSessionActiveFlag(true)
                        guard !isAborted() else { throw CancellationError() }

                        switch next {
                        case .phoneBuiltIn:
                            let builtIn = session.availableInputs?.first { $0.portType == .builtInMic }
                            let hqPort = category.highQualityEnabled
                                ? session.availableInputs?.first(where: Self.supportsBluetoothHighQualityPort)
                                : nil
                            var finalObservation = gate.beginObservation()
                            let matched = try Self.negotiatePhoneBuiltInInput(
                                hasHQPort: hqPort != nil,
                                selectHQ: {
                                    guard let hqPort else { return false }
                                    try session.setPreferredInput(hqPort)
                                    return Self.waitUntil(
                                        deadline: ProcessInfo.processInfo.systemUptime + Self.hqNegotiationTimeout,
                                        isCancelled: isAborted
                                    ) {
                                        finalObservation = gate.beginObservation()
                                        let ports = Self.currentInputSnapshots()
                                        return !ports.isEmpty && ports.allSatisfy(\.highQualityRecordingEnabled)
                                    }
                                },
                                selectBuiltIn: {
                                    guard !isAborted() else { throw CancellationError() }
                                    try session.setPreferredInput(builtIn)
                                    return Self.waitUntil(
                                        deadline: ProcessInfo.processInfo.systemUptime + Self.builtInLinkTimeout,
                                        isCancelled: isAborted
                                    ) {
                                        finalObservation = gate.beginObservation()
                                        return EarphoneInputGate.matches(Self.currentInputSnapshots(), expected: expected)
                                    }
                                }
                            )
                            guard !isAborted() else { throw CancellationError() }
                            if !gate.confirmExpected(expected, observation: finalObservation, matched: matched) {
                                throw EarphoneRouteError.builtInMicrophoneUnavailable
                            }
                        case .standby:
                            let builtIn = session.availableInputs?.first { $0.portType == .builtInMic }
                            if let builtIn {
                                try session.setPreferredInput(builtIn)
                            }
                            gate.setExpected(.none, matched: false)
                        }
                        continuation.resume()
                    } catch {
                        gate.setExpected(.none, matched: false)
                        if activatedNow {
                            let session = AVAudioSession.sharedInstance()
                            try? Self.deactivateSession(on: session, clearPreferredInput: true)
                            setSessionActiveFlag(false)
                        }
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    nonisolated private static func activateSessionWithHQFallback(
        on session: AVAudioSession,
        for mode: EarphoneRouteMode,
        isAborted: () -> Bool
    ) throws -> (expected: EarphoneInputGate.ExpectedInput, highQualityEnabled: Bool) {
        try PhoneAudioSessionLifecycle.activate(
            mode: mode,
            supportsHighQualityAPI: supportsBluetoothHighQualityAPI,
            isAborted: isAborted,
            isOccupied: microphoneIsOccupied,
            setCategory: { enableHQ in
                try session.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: categoryOptions(for: mode, enableIOS26HighQuality: enableHQ)
                )
            },
            setPrefersNoInterruptions: { try session.setPrefersNoInterruptionsFromSystemAlerts($0) },
            setActive: { try session.setActive(true) }
        )
    }

    nonisolated private static func deactivateSession(
        on session: AVAudioSession,
        clearPreferredInput: Bool
    ) throws {
        try PhoneAudioSessionLifecycle.deactivate(
            setPrefersNoInterruptions: { try session.setPrefersNoInterruptionsFromSystemAlerts($0) },
            clearPreferredInput: clearPreferredInput ? { try session.setPreferredInput(nil) } : nil,
            setInactive: { try session.setActive(false, options: .notifyOthersOnDeactivation) }
        )
    }

    func deactivate() async throws {
        mode = nil
        gate.setExpected(.none, matched: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Self.operationQueue.async { @Sendable [self] in
                do {
                    try Self.deactivateSession(on: AVAudioSession.sharedInstance(), clearPreferredInput: true)
                    setSessionActiveFlag(false)
                    continuation.resume()
                } catch {
                    setSessionActiveFlag(false)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Port types only, for the diagnostic log; device names stay out of it.
    var routeDescription: String {
        let session = AVAudioSession.sharedInstance()
        let inputs = session.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ",")
        let outputs = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
        let available = (session.availableInputs ?? []).map(\.portType.rawValue).joined(separator: ",")
        let hq = isBluetoothHighQualityActive ? " hq=1" : ""
        let noAlerts = session.prefersNoInterruptionsFromSystemAlerts ? " noAlerts=1" : ""
        return "in[\(inputs)] out[\(outputs)] available[\(available)]\(hq)\(noAlerts)"
    }

    nonisolated private static func waitUntil(
        deadline: TimeInterval,
        isCancelled: () -> Bool = { false },
        condition: () -> Bool
    ) -> Bool {
        if isCancelled() { return false }
        if condition() { return true }
        while ProcessInfo.processInfo.systemUptime < deadline {
            if isCancelled() { return false }
            Thread.sleep(forTimeInterval: 0.05)
            if isCancelled() { return false }
            if condition() { return true }
        }
        return !isCancelled() && condition()
    }

    nonisolated private static func portKind(for portType: AVAudioSession.Port) -> EarphoneInputPortKind {
        switch portType {
        case .builtInMic: .builtInMic
        case .bluetoothHFP: .bluetoothHFP
        case .bluetoothA2DP: .bluetoothA2DP
        case .bluetoothLE: .bluetoothLE
        default: .other
        }
    }

    nonisolated private static func currentInputSnapshots() -> [EarphoneInputGate.InputPortSnapshot] {
        AVAudioSession.sharedInstance().currentRoute.inputs.map { port in
            EarphoneInputGate.InputPortSnapshot(
                portKind: Self.portKind(for: port.portType),
                highQualityRecordingEnabled: Self.isBluetoothHighQualityPort(port)
            )
        }
    }

    nonisolated static func isBluetoothHighQualityPort(_ port: AVAudioSessionPortDescription) -> Bool {
        if #available(iOS 26.0, *) {
            return port.bluetoothMicrophoneExtension?.highQualityRecording.isEnabled == true
        }
        return false
    }

    nonisolated static func supportsBluetoothHighQualityPort(_ port: AVAudioSessionPortDescription) -> Bool {
        if #available(iOS 26.0, *) {
            return port.bluetoothMicrophoneExtension?.highQualityRecording.isSupported == true
        }
        return false
    }

    func close() {
        closed = true
        observerBag.removeAll()
        _ = gate.takeEvents()
    }
}

extension EarphoneCaptureRuntime {
    convenience init(
        store: RecordingStore,
        archive: ArchiveStore,
        deviceID: UUID,
        sourceBuild: String,
        directory: URL,
        settings: CaptureDeviceSettings
    ) {
        self.init(
            store: store,
            archive: archive,
            deviceID: deviceID,
            sourceBuild: sourceBuild,
            directory: directory,
            settings: settings,
            route: EarphoneAudioRoute()
        )
    }
}
