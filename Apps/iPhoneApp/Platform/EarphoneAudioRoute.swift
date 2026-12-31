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

/// Owns the shared `AVAudioSession` while phone or earphone capture runs. Every switch deactivates
/// the session first: in the background iOS refuses a category change on an active session (`'!int'`),
/// and an HFP-capable category keeps output on HFP even when the built-in microphone is preferred.
@MainActor
final class EarphoneAudioRoute: CaptureRouteControlling {
    nonisolated private static let operationQueue = DispatchQueue(label: "com.momoagent.ios.earphone-route")
    nonisolated private static let headsetLinkTimeout: TimeInterval = 2
    nonisolated private static let hqNegotiationTimeout: TimeInterval = 1
    nonisolated private static let builtInLinkTimeout: TimeInterval = 0.5
    let gate = EarphoneInputGate()
    var onEvent: (@MainActor (EarphoneRouteEvent) -> Void)?
    var onHint: (@MainActor () -> Void)?
    var onRouteChanged: (@MainActor () -> Void)?
    private(set) var mode: EarphoneRouteMode?
    private let observerBag = RouteObserverBag()
    private var deliveringEvents = false
    private var closed = false
    /// Tracks real activation state serialized on `operationQueue` so a failed or cancelled
    /// mid-configuration session is never left active without rollback.
    nonisolated private let sessionActiveLock = NSLock()
    nonisolated(unsafe) private var sessionIsActive = false

    nonisolated static var supportsBluetoothHighQualityAPI: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    var supportsBluetoothHighQualityAPI: Bool { Self.supportsBluetoothHighQualityAPI }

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
        observerBag.add(center.addObserver(forName: AVAudioSession.silenceSecondaryAudioHintNotification, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onHint?() }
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
        let session = AVAudioSession.sharedInstance()
        let available = session.availableInputs ?? []
        let hasHeadsetInput = available.contains { $0.portType == .bluetoothHFP || Self.supportsBluetoothHighQualityPort($0) }
        return EarphoneRouteSnapshot(
            otherAudioPlaying: otherAudioPlaying,
            connectedHeadsetName: connectedHeadsetName,
            hasHeadsetInputPort: hasHeadsetInput,
            isBluetoothHighQualityActive: isBluetoothHighQualityActive,
            hasSupportedBluetoothHighQualityInput: hasSupportedBluetoothHighQualityInput,
            activeBluetoothHighQualityInputName: activeBluetoothHighQualityInputName,
            routeDescription: routeDescription
        )
    }

    /// Any other app's audio, including video, podcasts and navigation prompts.
    var otherAudioPlaying: Bool {
        let session = AVAudioSession.sharedInstance()
        return session.isOtherAudioPlaying || session.secondaryAudioShouldBeSilencedHint
    }

    /// In standby or phone mode only A2DP output may be visible, so a connected headset is recognized by output too.
    var connectedHeadsetName: String? {
        let session = AVAudioSession.sharedInstance()
        let bluetooth: Set<AVAudioSession.Port> = [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE]
        if let input = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP || Self.supportsBluetoothHighQualityPort($0) }) {
            return input.portName
        }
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
        var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker]
        switch mode {
        case .phoneBuiltIn(let preferHQ):
            options.insert(.allowBluetoothA2DP)
            if preferHQ, enableIOS26HighQuality {
                if #available(iOS 26.0, *) {
                    options.insert(.bluetoothHighQualityRecording)
                }
            }
        case .headset(let preferHQ):
            options.insert(.allowBluetoothHFP)
            if preferHQ, enableIOS26HighQuality {
                if #available(iOS 26.0, *) {
                    options.insert(.bluetoothHighQualityRecording)
                }
            }
        case .standby:
            options.insert(.allowBluetoothA2DP)
        }
        return options
    }

    nonisolated static func expectedInput(for mode: EarphoneRouteMode, enableIOS26HighQuality: Bool = true) -> EarphoneInputGate.ExpectedInput {
        switch mode {
        case .phoneBuiltIn(let preferHQ):
            if preferHQ, enableIOS26HighQuality, #available(iOS 26.0, *) { return .phoneBuiltInOrBluetoothHQ }
            return .phoneBuiltIn
        case .headset:
            return .headset
        case .standby:
            return .none
        }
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
        preferHighQuality: Bool,
        hasHQPort: Bool,
        selectHQ: () throws -> Bool,
        selectBuiltIn: () throws -> Bool
    ) throws -> Bool {
        if preferHighQuality && hasHQPort {
            let hqMatched = (try? selectHQ()) ?? false
            if hqMatched { return true }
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
                            try? session.setActive(false, options: .notifyOthersOnDeactivation)
                            setSessionActiveFlag(false)
                        }
                        guard !isAborted() else { throw CancellationError() }
                        let expected = try Self.applyCategoryWithHQFallback(on: session, for: next)
                        guard !isAborted() else { throw CancellationError() }
                        try session.setActive(true)
                        activatedNow = true
                        setSessionActiveFlag(true)
                        guard !isAborted() else { throw CancellationError() }

                        switch next {
                        case .headset(let preferHQ):
                            let deadline = ProcessInfo.processInfo.systemUptime + Self.headsetLinkTimeout
                            var preferred = Self.findHeadsetInput(in: session, preferHighQuality: preferHQ)
                            if preferred == nil {
                                _ = Self.waitUntil(deadline: deadline, isCancelled: isAborted) {
                                    preferred = Self.findHeadsetInput(in: session, preferHighQuality: preferHQ)
                                    return preferred != nil
                                }
                            }
                            guard !isAborted() else { throw CancellationError() }
                            guard let preferred else { throw EarphoneRouteError.headsetUnavailable }
                            try session.setPreferredInput(preferred)
                            if preferHQ && Self.supportsBluetoothHighQualityPort(preferred) {
                                let hqDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + Self.hqNegotiationTimeout)
                                _ = Self.waitUntil(deadline: hqDeadline, isCancelled: isAborted) {
                                    let ports = Self.currentInputSnapshots()
                                    return !ports.isEmpty && ports.allSatisfy(\.highQualityRecordingEnabled)
                                }
                            }
                            var matched = false
                            var observation = gate.beginObservation()
                            _ = Self.waitUntil(deadline: deadline, isCancelled: isAborted) {
                                observation = gate.beginObservation()
                                matched = EarphoneInputGate.matches(Self.currentInputSnapshots(), expected: expected)
                                return matched
                            }
                            guard !isAborted() else { throw CancellationError() }
                            if !gate.confirmExpected(expected, observation: observation, matched: matched) {
                                throw EarphoneRouteError.headsetUnavailable
                            }
                        case .phoneBuiltIn(let preferHQ):
                            let builtIn = session.availableInputs?.first { $0.portType == .builtInMic }
                            let hqPort = (preferHQ && expected == .phoneBuiltInOrBluetoothHQ)
                                ? session.availableInputs?.first(where: Self.supportsBluetoothHighQualityPort)
                                : nil
                            var finalObservation = gate.beginObservation()
                            let matched = try Self.negotiatePhoneBuiltInInput(
                                preferHighQuality: preferHQ && expected == .phoneBuiltInOrBluetoothHQ,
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
                            try? session.setPreferredInput(nil)
                            try? session.setActive(false, options: .notifyOthersOnDeactivation)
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

    nonisolated private static func applyCategoryWithHQFallback(
        on session: AVAudioSession,
        for mode: EarphoneRouteMode
    ) throws -> EarphoneInputGate.ExpectedInput {
        let wantsHQ: Bool = switch mode {
        case .phoneBuiltIn(let preferHQ), .headset(let preferHQ): preferHQ
        case .standby: false
        }
        let options = Self.categoryOptions(for: mode, enableIOS26HighQuality: true)
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: options)
            return Self.expectedInput(for: mode, enableIOS26HighQuality: true)
        } catch {
            guard wantsHQ, supportsBluetoothHighQualityAPI, !microphoneIsOccupied(error) else {
                throw error
            }
            let fallbackOptions = Self.categoryOptions(for: mode, enableIOS26HighQuality: false)
            try session.setCategory(.playAndRecord, mode: .default, options: fallbackOptions)
            return Self.expectedInput(for: mode, enableIOS26HighQuality: false)
        }
    }

    func deactivate() async throws {
        mode = nil
        gate.setExpected(.none, matched: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Self.operationQueue.async { @Sendable [self] in
                do {
                    let session = AVAudioSession.sharedInstance()
                    try? session.setPreferredInput(nil)
                    try session.setActive(false, options: .notifyOthersOnDeactivation)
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
        return "in[\(inputs)] out[\(outputs)] available[\(available)]\(hq)"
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

    nonisolated private static func findHeadsetInput(in session: AVAudioSession, preferHighQuality: Bool) -> AVAudioSessionPortDescription? {
        let inputs = session.availableInputs ?? []
        if preferHighQuality, let hq = inputs.first(where: Self.supportsBluetoothHighQualityPort) {
            return hq
        }
        return inputs.first { $0.portType == .bluetoothHFP || Self.supportsBluetoothHighQualityPort($0) }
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
