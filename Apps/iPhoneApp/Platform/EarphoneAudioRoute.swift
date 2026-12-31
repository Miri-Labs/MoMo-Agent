import AVFAudio
import Foundation

enum EarphoneRouteMode: Equatable, Sendable {
    /// iPhone built-in microphone with A2DP stereo output (zero Bluetooth degradation).
    /// When `preferBluetoothHighQuality` is true on iOS 26+, adds `.bluetoothHighQualityRecording`
    /// without `.allowBluetoothHFP` so H2 AirPods capture full-bandwidth audio while other headsets
    /// stay on A2DP output and seamlessly fall back to the built-in mic.
    case phoneBuiltIn(preferBluetoothHighQuality: Bool)
    /// Bluetooth headset microphone capture (HFP, or full-bandwidth HQ on iOS 26+ when preferred and supported).
    case headset(preferBluetoothHighQuality: Bool)
    /// A2DP standby: other apps keep hi-fi output; the built-in microphone only keeps the session alive.
    case standby
}

enum EarphoneRouteError: LocalizedError, Equatable {
    case permissionDenied, headsetUnavailable, builtInMicrophoneUnavailable

    var errorDescription: String? {
        switch self {
        case .permissionDenied: String(localized: "请允许 MoMo Agent 使用麦克风，才能开始录音。")
        case .headsetUnavailable: String(localized: "没有可用的蓝牙耳机麦克风。")
        case .builtInMicrophoneUnavailable: String(localized: "iPhone 麦克风暂不可用，请稍后重试。")
        }
    }
}

enum EarphoneRouteEvent: Equatable, Sendable {
    case interruptionBegan, interruptionEnded(shouldResume: Bool), mediaServicesReset
}

/// The audio tap reads this fixed-size gate, never AVAudioSession. Route notifications update it
/// synchronously, so unexpected microphone samples can never reach a segment.
final class EarphoneInputGate: @unchecked Sendable {
    enum ExpectedInput: Equatable, Sendable {
        case none
        case headset
        case phoneBuiltIn
        case phoneBuiltInOrBluetoothHQ
    }

    struct InputPortSnapshot: Equatable, Sendable {
        let portType: AVAudioSession.Port
        let highQualityRecordingEnabled: Bool
    }

    private let lock = NSLock()
    private var expected: ExpectedInput = .none
    private var routeMatched = false
    private var interrupted = false

    func allowsInput() -> Bool { lock.withLock { expected != .none && routeMatched && !interrupted } }
    var interruptionActive: Bool { lock.withLock { interrupted } }
    var expectedInput: ExpectedInput { lock.withLock { expected } }

    static func matches(_ ports: [InputPortSnapshot], expected: ExpectedInput) -> Bool {
        guard !ports.isEmpty else { return false }
        switch expected {
        case .none:
            return false
        case .headset:
            return ports.allSatisfy { $0.portType == .bluetoothHFP || $0.highQualityRecordingEnabled }
        case .phoneBuiltIn:
            return ports.allSatisfy { $0.portType == .builtInMic }
        case .phoneBuiltInOrBluetoothHQ:
            return ports.allSatisfy { $0.portType == .builtInMic || $0.highQualityRecordingEnabled }
        }
    }

    func setExpected(_ next: ExpectedInput, matched: Bool) {
        lock.withLock {
            expected = next
            routeMatched = matched
        }
    }

    func updateRoute(with ports: [InputPortSnapshot]) {
        lock.withLock {
            routeMatched = Self.matches(ports, expected: expected)
        }
    }

    func setInterrupted(_ value: Bool) { lock.withLock { interrupted = value } }
}

/// Owns the shared AVAudioSession while phone or earphone capture runs. Every switch deactivates the
/// session first: in the background iOS refuses a category change on an active session ('!int'), and
/// an HFP-capable category keeps output on HFP even when the built-in microphone is preferred.
@MainActor
final class EarphoneAudioRoute {
    private static let operationQueue = DispatchQueue(label: "com.momoagent.ios.earphone-route")
    nonisolated private static let headsetLinkTimeout: TimeInterval = 2
    nonisolated private static let hqNegotiationTimeout: TimeInterval = 1
    nonisolated private static let builtInLinkTimeout: TimeInterval = 0.5
    let gate = EarphoneInputGate()
    var onEvent: (@MainActor (EarphoneRouteEvent) -> Void)?
    var onHint: (@MainActor () -> Void)?
    var onRouteChanged: (@MainActor () -> Void)?
    private(set) var mode: EarphoneRouteMode?
    private var observers: [NSObjectProtocol] = []

    static var supportsBluetoothHighQualityAPI: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    init() {
        let center = NotificationCenter.default
        let gate = gate
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
            gate.updateRoute(with: Self.currentInputSnapshots())
            Task { @MainActor [weak self] in self?.onRouteChanged?() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let event: EarphoneRouteEvent = type == .began ? .interruptionBegan
                : .interruptionEnded(shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
            if type == .began { gate.setInterrupted(true) }
            Task { @MainActor [weak self] in
                if case .interruptionEnded = event { gate.setInterrupted(false) }
                self?.handle(event)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            gate.setExpected(.none, matched: false)
            Task { @MainActor [weak self] in self?.handle(.mediaServicesReset) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.silenceSecondaryAudioHintNotification, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onHint?() }
        })
    }

    private func handle(_ event: EarphoneRouteEvent) {
        // An interruption or reset leaves the session inactive; the next switch must reactivate it.
        mode = nil
        onEvent?(event)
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
    func resetInterruption() { gate.setInterrupted(false) }

    func requestPermission() async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw EarphoneRouteError.permissionDenied }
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

    nonisolated static func expectedInput(for mode: EarphoneRouteMode) -> EarphoneInputGate.ExpectedInput {
        switch mode {
        case .phoneBuiltIn(let preferHQ):
            if preferHQ, #available(iOS 26.0, *) { return .phoneBuiltInOrBluetoothHQ }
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
        let limit = max(1, maxAttempts)
        for attempt in 0..<limit {
            try Task.checkCancellation()
            guard shouldContinue() else { throw CancellationError() }
            do {
                try await operation()
                try Task.checkCancellation()
                guard shouldContinue() else { throw CancellationError() }
                return
            } catch {
                try Task.checkCancellation()
                guard shouldContinue() else { throw CancellationError() }
                if attempt + 1 < limit, microphoneIsOccupied(error) {
                    try await Task.sleep(for: retryDelay)
                    try Task.checkCancellation()
                    guard shouldContinue() else { throw CancellationError() }
                    continue
                }
                throw error
            }
        }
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

    /// Blocking session calls run on a serial queue. A failed switch leaves `mode` nil so the caller
    /// knows the session must be configured again. When `retryIfOccupied` is true (e.g. immediately
    /// after an interruption ends), retries up to 4 times at 250 ms intervals if another app briefly
    /// still holds the microphone.
    func configure(
        _ next: EarphoneRouteMode,
        retryIfOccupied: Bool = false,
        shouldContinue: (@MainActor () -> Bool)? = nil
    ) async throws {
        var wasActive = mode != nil
        mode = nil
        try await Self.runOccupiedRetry(
            maxAttempts: retryIfOccupied ? 4 : 1,
            shouldContinue: { [gate] in
                !gate.interruptionActive && (shouldContinue?() ?? true)
            },
            operation: { [self] in
                do {
                    try await configureOnce(next, wasActive: wasActive)
                } catch {
                    wasActive = false
                    throw error
                }
            }
        )
        mode = next
    }

    private func configureOnce(_ next: EarphoneRouteMode, wasActive: Bool) async throws {
        let gate = gate
        let expected = Self.expectedInput(for: next)
        let options = Self.categoryOptions(for: next)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Self.operationQueue.async { @Sendable in
                do {
                    gate.setExpected(.none, matched: false)
                    let session = AVAudioSession.sharedInstance()
                    if wasActive { try session.setActive(false, options: .notifyOthersOnDeactivation) }
                    try session.setCategory(.playAndRecord, mode: .default, options: options)
                    try session.setActive(true)
                    switch next {
                    case .headset(let preferHQ):
                        let deadline = ProcessInfo.processInfo.systemUptime + Self.headsetLinkTimeout
                        var preferred = Self.findHeadsetInput(in: session, preferHighQuality: preferHQ)
                        if preferred == nil {
                            _ = Self.waitUntil(deadline: deadline) {
                                preferred = Self.findHeadsetInput(in: session, preferHighQuality: preferHQ)
                                return preferred != nil
                            }
                        }
                        guard let preferred else { throw EarphoneRouteError.headsetUnavailable }
                        try session.setPreferredInput(preferred)
                        let matched = Self.waitUntil(deadline: deadline) {
                            EarphoneInputGate.matches(Self.currentInputSnapshots(), expected: expected)
                        }
                        gate.setExpected(expected, matched: matched)
                        if !gate.allowsInput() { throw EarphoneRouteError.headsetUnavailable }
                    case .phoneBuiltIn(let preferHQ):
                        let builtIn = session.availableInputs?.first { $0.portType == .builtInMic }
                        let hqPort = preferHQ ? session.availableInputs?.first(where: Self.supportsBluetoothHighQualityPort) : nil
                        let matched = try Self.negotiatePhoneBuiltInInput(
                            preferHighQuality: preferHQ,
                            hasHQPort: hqPort != nil,
                            selectHQ: {
                                guard let hqPort else { return false }
                                try session.setPreferredInput(hqPort)
                                return Self.waitUntil(deadline: ProcessInfo.processInfo.systemUptime + Self.hqNegotiationTimeout) {
                                    let ports = Self.currentInputSnapshots()
                                    return !ports.isEmpty && ports.allSatisfy(\.highQualityRecordingEnabled)
                                }
                            },
                            selectBuiltIn: {
                                try session.setPreferredInput(builtIn)
                                return Self.waitUntil(deadline: ProcessInfo.processInfo.systemUptime + Self.builtInLinkTimeout) {
                                    EarphoneInputGate.matches(Self.currentInputSnapshots(), expected: expected)
                                }
                            }
                        )
                        gate.setExpected(expected, matched: matched)
                        if !gate.allowsInput() { throw EarphoneRouteError.builtInMicrophoneUnavailable }
                    case .standby:
                        let builtIn = session.availableInputs?.first { $0.portType == .builtInMic }
                        try session.setPreferredInput(builtIn)
                        gate.setExpected(.none, matched: false)
                    }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func deactivate() async throws {
        mode = nil
        gate.setExpected(.none, matched: false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Self.operationQueue.async { @Sendable in
                do {
                    try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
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

    nonisolated private static func waitUntil(deadline: TimeInterval, condition: () -> Bool) -> Bool {
        if condition() { return true }
        while ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.05)
            if condition() { return true }
        }
        return condition()
    }

    nonisolated private static func findHeadsetInput(in session: AVAudioSession, preferHighQuality: Bool) -> AVAudioSessionPortDescription? {
        let inputs = session.availableInputs ?? []
        if preferHighQuality, let hq = inputs.first(where: Self.supportsBluetoothHighQualityPort) {
            return hq
        }
        return inputs.first { $0.portType == .bluetoothHFP || Self.supportsBluetoothHighQualityPort($0) }
    }

    nonisolated private static func currentInputSnapshots() -> [EarphoneInputGate.InputPortSnapshot] {
        AVAudioSession.sharedInstance().currentRoute.inputs.map { port in
            EarphoneInputGate.InputPortSnapshot(
                portType: port.portType,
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
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }
}
