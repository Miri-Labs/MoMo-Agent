import Foundation

public enum EarphoneRouteMode: Equatable, Sendable {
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

public enum EarphoneRouteError: LocalizedError, Equatable, Sendable {
    case permissionDenied, headsetUnavailable, builtInMicrophoneUnavailable

    public var errorDescription: String? {
        switch self {
        case .permissionDenied: String(localized: "请允许 MoMo Agent 使用麦克风，才能开始录音。")
        case .headsetUnavailable: String(localized: "没有可用的蓝牙耳机麦克风。")
        case .builtInMicrophoneUnavailable: String(localized: "iPhone 麦克风暂不可用，请稍后重试。")
        }
    }
}

public enum EarphoneRouteEvent: Equatable, Sendable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case mediaServicesReset
}

public enum EarphoneInputPortKind: Equatable, Sendable {
    case builtInMic
    case bluetoothHFP
    case bluetoothA2DP
    case bluetoothLE
    case other
}

public struct EarphoneRouteSnapshot: Equatable, Sendable {
    public let otherAudioPlaying: Bool
    public let connectedHeadsetName: String?
    public let hasHeadsetInputPort: Bool
    public let isBluetoothHighQualityActive: Bool
    public let hasSupportedBluetoothHighQualityInput: Bool
    public let activeBluetoothHighQualityInputName: String?
    public let routeDescription: String

    public init(
        otherAudioPlaying: Bool = false,
        connectedHeadsetName: String? = nil,
        hasHeadsetInputPort: Bool = false,
        isBluetoothHighQualityActive: Bool = false,
        hasSupportedBluetoothHighQualityInput: Bool = false,
        activeBluetoothHighQualityInputName: String? = nil,
        routeDescription: String = ""
    ) {
        self.otherAudioPlaying = otherAudioPlaying
        self.connectedHeadsetName = connectedHeadsetName
        self.hasHeadsetInputPort = hasHeadsetInputPort
        self.isBluetoothHighQualityActive = isBluetoothHighQualityActive
        self.hasSupportedBluetoothHighQualityInput = hasSupportedBluetoothHighQualityInput
        self.activeBluetoothHighQualityInputName = activeBluetoothHighQualityInputName
        self.routeDescription = routeDescription
    }
}

/// The audio tap reads this fixed-size lock-protected gate, never `AVAudioSession`.
/// All state transitions (route observations, interruptions, media-services resets) commit
/// synchronously under one lock with monotonic revision fencing and FIFO event delivery so
/// overlapping notifications or concurrent route reconfigurations can never corrupt gate state.
public final class EarphoneInputGate: @unchecked Sendable {
    public enum ExpectedInput: Equatable, Sendable {
        case none
        case headset
        case phoneBuiltIn
        case phoneBuiltInOrBluetoothHQ
    }

    public struct InputPortSnapshot: Equatable, Sendable {
        public let portKind: EarphoneInputPortKind
        public let highQualityRecordingEnabled: Bool

        public init(portKind: EarphoneInputPortKind, highQualityRecordingEnabled: Bool) {
            self.portKind = portKind
            self.highQualityRecordingEnabled = highQualityRecordingEnabled
        }
    }

    private let lock = NSLock()
    private var expected: ExpectedInput = .none
    private var routeMatched = false
    private var interrupted = false
    private var revision: UInt64 = 0
    private var events: [EarphoneRouteEvent] = []

    public init() {}

    public func allowsInput() -> Bool { lock.withLock { expected != .none && routeMatched && !interrupted } }
    public var interruptionActive: Bool { lock.withLock { interrupted } }
    public var expectedInput: ExpectedInput { lock.withLock { expected } }
    public var currentRevision: UInt64 { lock.withLock { revision } }

    public static func matches(_ ports: [InputPortSnapshot], expected: ExpectedInput) -> Bool {
        guard !ports.isEmpty else { return false }
        switch expected {
        case .none:
            return false
        case .headset:
            return ports.allSatisfy { $0.portKind == .bluetoothHFP || $0.highQualityRecordingEnabled }
        case .phoneBuiltIn:
            return ports.allSatisfy { $0.portKind == .builtInMic }
        case .phoneBuiltInOrBluetoothHQ:
            return ports.allSatisfy { $0.portKind == .builtInMic || $0.highQualityRecordingEnabled }
        }
    }

    public func beginObservation() -> UInt64 {
        lock.withLock { revision }
    }

    /// Commits a route-change observation only if no newer reconfiguration/reset invalidated it.
    @discardableResult
    public func commitRouteObservation(_ observation: UInt64, ports: [InputPortSnapshot]) -> Bool {
        lock.withLock {
            guard revision == observation else { return false }
            revision &+= 1
            routeMatched = Self.matches(ports, expected: expected)
            return true
        }
    }

    /// Commits the expected input from `configureOnce` only if no route change, interruption, or
    /// reset happened since `observation` was sampled, preventing TOCTOU clobbering.
    @discardableResult
    public func confirmExpected(_ next: ExpectedInput, observation: UInt64, matched: Bool) -> Bool {
        lock.withLock {
            guard revision == observation else { return false }
            revision &+= 1
            expected = next
            routeMatched = matched
            return next != .none && matched && !interrupted
        }
    }

    public func setExpected(_ next: ExpectedInput, matched: Bool) {
        lock.withLock {
            revision &+= 1
            expected = next
            routeMatched = matched
        }
    }

    public func updateRoute(with ports: [InputPortSnapshot]) {
        lock.withLock {
            revision &+= 1
            routeMatched = Self.matches(ports, expected: expected)
        }
    }

    public func interruptionBegan() {
        lock.withLock {
            revision &+= 1
            interrupted = true
            expected = .none
            routeMatched = false
            events.append(.interruptionBegan)
        }
    }

    public func interruptionEnded(shouldResume: Bool) {
        lock.withLock {
            revision &+= 1
            interrupted = false
            events.append(.interruptionEnded(shouldResume: shouldResume))
        }
    }

    public func mediaServicesReset() {
        lock.withLock {
            revision &+= 1
            expected = .none
            routeMatched = false
            interrupted = false
            events.append(.mediaServicesReset)
        }
    }

    public func resetInterruption() {
        lock.withLock {
            revision &+= 1
            interrupted = false
        }
    }

    public func takeEvents() -> [EarphoneRouteEvent] {
        lock.withLock {
            let pending = events
            events = []
            return pending
        }
    }
}

public enum OccupiedMicrophoneRetry {
    @MainActor
    public static func run(
        maxAttempts: Int = 4,
        retryDelay: Duration = .milliseconds(250),
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        isOccupied: (any Error) -> Bool,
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
                if attempt + 1 < limit, isOccupied(error) {
                    try await sleep(retryDelay)
                    try Task.checkCancellation()
                    guard shouldContinue() else { throw CancellationError() }
                    continue
                }
                throw error
            }
        }
    }
}

/// Minimal testability seam between `EarphoneCaptureRuntime` and `AVAudioSession` hardware.
@MainActor
public protocol CaptureRouteControlling: AnyObject {
    var gate: EarphoneInputGate { get }
    var mode: EarphoneRouteMode? { get }
    var supportsBluetoothHighQualityAPI: Bool { get }
    var snapshot: EarphoneRouteSnapshot { get }
    var onEvent: (@MainActor (EarphoneRouteEvent) -> Void)? { get set }
    var onHint: (@MainActor () -> Void)? { get set }
    var onRouteChanged: (@MainActor () -> Void)? { get set }

    func isMicrophoneOccupied(_ error: any Error) -> Bool
    func resetInterruption()
    func requestPermission() async throws
    func configure(
        _ next: EarphoneRouteMode,
        retryIfOccupied: Bool,
        shouldContinue: (@MainActor () -> Bool)?
    ) async throws
    func deactivate() async throws
}

/// Minimal testability seam between `EarphoneCaptureRuntime` and `AVAudioEngine`.
@MainActor
public protocol CaptureEngineRunning: AnyObject {
    var isRunning: Bool { get }
    var onConfigurationChange: (@MainActor () -> Void)? { get set }
    func start(inputAllowed: @escaping @Sendable () -> Bool) throws -> AudioCaptureInput
    func stop()
}
