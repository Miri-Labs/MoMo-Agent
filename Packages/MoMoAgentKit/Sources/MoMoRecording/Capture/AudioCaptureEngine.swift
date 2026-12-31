import AVFAudio
import Accelerate
import Foundation

public enum AudioCaptureError: LocalizedError, Equatable {
    case unsupportedInput, unexpectedInputRoute, bufferOverflow, discontinuousInput, alreadyRunning, notRunning

    public var errorDescription: String? {
        switch self {
        case .unsupportedInput: String(localized: "当前麦克风音频格式不受支持，正在重试。")
        case .unexpectedInputRoute: String(localized: "音频输入路由已切换。")
        case .bufferOverflow: String(localized: "音频缓冲区溢出，正在重建录音会话。")
        case .discontinuousInput: String(localized: "音频流发生切换，正在无缝续录。")
        case .alreadyRunning: String(localized: "录音引擎已在运行。")
        case .notRunning: String(localized: "录音引擎尚未启动。")
        }
    }
}

public struct CapturedAudioBlock: Sendable {
    public let mono: [Float]
    public let sampleTime: Int64?
    public let uptime: TimeInterval
    public let wallClock: Date
    public let normalizedLevel: Float

    public init(mono: [Float], sampleTime: Int64?, uptime: TimeInterval, wallClock: Date, normalizedLevel: Float) {
        self.mono = mono
        self.sampleTime = sampleTime
        self.uptime = uptime
        self.wallClock = wallClock
        self.normalizedLevel = normalizedLevel
    }
}

public struct AudioCaptureInput: Sendable {
    public let sampleRate: Double
    public let blocks: AsyncThrowingStream<CapturedAudioBlock, any Error>

    public init(sampleRate: Double, blocks: AsyncThrowingStream<CapturedAudioBlock, any Error>) {
        self.sampleRate = sampleRate
        self.blocks = blocks
    }
}

/// The tap only copies one bounded PCM block. Encoding, files and SQLite run on its consumer.
@MainActor public final class AudioCaptureEngine: CaptureEngineRunning {
    public nonisolated static let maxFramesPerBlock = 8_192

    private var engine: AVAudioEngine?
    private var continuation: AsyncThrowingStream<CapturedAudioBlock, any Error>.Continuation?
    private var installed = false
    private var tapHealth = CaptureTapHealth()
    nonisolated(unsafe) private var configurationObserver: NSObjectProtocol?
    public var onConfigurationChange: (@MainActor () -> Void)?

    /// Nonempty tap arrivals, independent of encoder consumption; remains readable after stop.
    public var healthSnapshot: CaptureDiagnosticTapSnapshot { tapHealth.snapshot() }
    /// A route or configuration change stops AVAudioEngine without finishing the block stream.
    public var isRunning: Bool { installed && engine?.isRunning == true }

    public init() {}

    deinit {
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func start(inputAllowed: @escaping @Sendable () -> Bool) throws -> AudioCaptureInput {
        try start(inputAllowed: inputAllowed, levelDeliveryAllowed: { false }, onLevel: nil)
    }

    /// onLevel runs on the audio tap at most once per 100ms bucket and must return immediately.
    public func start(inputAllowed: @escaping @Sendable () -> Bool = { true },
                      levelDeliveryAllowed: @escaping @Sendable () -> Bool = { true },
                      onLevel: (@Sendable (Float, TimeInterval) -> Void)? = nil) throws -> AudioCaptureInput {
        guard !installed else { throw AudioCaptureError.alreadyRunning }
        // Allocate a fresh AVAudioEngine on every start so inputNode never carries a stale
        // pre-deactivation hardware sample rate (e.g. 24 kHz vs 48 kHz) into installTap.
        let audioEngine = AVAudioEngine()
        let health = CaptureTapHealth()
        let hasLevelConsumer = onLevel != nil
        let levels = CaptureLevelRelay(onLevel: onLevel, deliveryAllowed: levelDeliveryAllowed)
        tapHealth = health
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate.isFinite, (8_000...192_000).contains(format.sampleRate),
              (1...2).contains(format.channelCount), format.commonFormat == .pcmFormatFloat32,
              !format.isInterleaved else { throw AudioCaptureError.unsupportedInput }
        let expectedSampleRate = format.sampleRate
        let pair = AsyncThrowingStream<CapturedAudioBlock, any Error>.makeStream(bufferingPolicy: .bufferingOldest(32))
        let sink = pair.continuation
        // Passing `format: nil` avoids uncaught Obj-C NSExceptions if the hardware sample rate
        // shifts between reading `outputFormat(forBus: 0)` and `installTap`/`start`.
        // Each tap owns its health counters, so a late old callback cannot affect a new start.
        input.installTap(onBus: 0, bufferSize: 4_096, format: nil) { @Sendable buffer, time in
            let count = Int(buffer.frameLength)
            guard count > 0 else { return }
            health.received(frames: count, at: ProcessInfo.processInfo.systemUptime)
            guard inputAllowed() else {
                sink.finish(throwing: AudioCaptureError.unexpectedInputRoute)
                return
            }
            guard abs(buffer.format.sampleRate - expectedSampleRate) < 1 else {
                sink.finish(throwing: AudioCaptureError.discontinuousInput)
                return
            }
            guard let channels = buffer.floatChannelData,
                  (1...2).contains(buffer.format.channelCount),
                  buffer.format.commonFormat == .pcmFormatFloat32,
                  !buffer.format.isInterleaved else {
                sink.finish(throwing: AudioCaptureError.unsupportedInput)
                return
            }
            let channelCount = Int(buffer.format.channelCount)
            let now = ProcessInfo.processInfo.systemUptime
            let baseUptime = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : now
            let baseSampleTime = time.isSampleTimeValid ? time.sampleTime : nil
            let shouldMeter = hasLevelConsumer && levelDeliveryAllowed()
            let blocks = sliceCaptureSamples(
                channels,
                channelCount: channelCount,
                frames: count,
                sampleRate: expectedSampleRate,
                baseSampleTime: baseSampleTime,
                baseUptime: baseUptime,
                nowUptime: now,
                meter: shouldMeter,
                maxFramesPerBlock: Self.maxFramesPerBlock
            )
            // The route gate may close while this callback copies the buffer.
            guard inputAllowed() else {
                sink.finish(throwing: AudioCaptureError.unexpectedInputRoute)
                return
            }
            for block in blocks {
                // Metering must not wait for the consumer to encode, seal or persist a chunk.
                if hasLevelConsumer {
                    levels.receive(rms: block.normalizedLevel, at: block.uptime)
                }
                if case .dropped = sink.yield(block) {
                    health.dropped()
                    sink.finish(throwing: AudioCaptureError.bufferOverflow)
                    return
                }
            }
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onConfigurationChange?()
            }
        }
        engine = audioEngine
        continuation = sink; installed = true
        do { audioEngine.prepare(); try audioEngine.start() }
        catch { stop(); throw error }
        return AudioCaptureInput(sampleRate: format.sampleRate, blocks: pair.stream)
    }

    public func stop() {
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationObserver = nil
        }
        if let engine {
            engine.stop()
            if installed { engine.inputNode.removeTap(onBus: 0) }
        }
        installed = false
        engine = nil
        continuation?.finish()
        continuation = nil
    }
}

/// Slices arbitrarily large tap buffers (e.g. 9,600–19,200 frames at 48 kHz in iOS background mode)
/// into contiguous `<= maxFramesPerBlock` blocks with exact monotonic `sampleTime` and `uptime`.
public func sliceCaptureSamples(
    _ channels: UnsafePointer<UnsafeMutablePointer<Float>>,
    channelCount: Int,
    frames: Int,
    sampleRate: Double,
    baseSampleTime: Int64?,
    baseUptime: TimeInterval,
    nowUptime: TimeInterval,
    meter: Bool,
    maxFramesPerBlock: Int = AudioCaptureEngine.maxFramesPerBlock
) -> [CapturedAudioBlock] {
    precondition((1...2).contains(channelCount) && frames > 0
                 && (1...AudioCaptureEngine.maxFramesPerBlock).contains(maxFramesPerBlock) && sampleRate > 0)
    var result: [CapturedAudioBlock] = []
    result.reserveCapacity((frames + maxFramesPerBlock - 1) / maxFramesPerBlock)
    let nowWallClock = Date()
    var offset = 0
    while offset < frames {
        let sliceCount = min(maxFramesPerBlock, frames - offset)
        let (mono, level) = copyCaptureSamples(channels, channelCount: channelCount,
                                               offset: offset, frames: sliceCount, meter: meter)
        let uptime = baseUptime + Double(offset) / sampleRate
        let sampleTime = baseSampleTime.map { $0 + Int64(offset) }
        result.append(CapturedAudioBlock(
            mono: mono,
            sampleTime: sampleTime,
            uptime: uptime,
            wallClock: nowWallClock.addingTimeInterval(uptime - nowUptime),
            normalizedLevel: level
        ))
        offset += sliceCount
    }
    return result
}

/// The built-in mono microphone needs one copy; a hidden meter needs no RMS calculation.
func copyCaptureSamples(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, channelCount: Int,
                        offset: Int = 0, frames: Int, meter: Bool) -> (samples: [Float], level: Float) {
    precondition((1...2).contains(channelCount) && offset >= 0 && (1...8_192).contains(frames))
    let mono: [Float]
    if channelCount == 1 {
        mono = Array(UnsafeBufferPointer(start: channels[0].advanced(by: offset), count: frames))
    } else {
        mono = [Float](unsafeUninitializedCapacity: frames) { buffer, initializedCount in
            var half: Float = 0.5
            vDSP_vasm(channels[0].advanced(by: offset), 1, channels[1].advanced(by: offset), 1,
                      &half, buffer.baseAddress!, 1, vDSP_Length(frames))
            initializedCount = frames
        }
    }
    guard meter else { return (mono, 0) }
    var meanSquare: Float = 0
    mono.withUnsafeBufferPointer { buffer in
        vDSP_measqv(buffer.baseAddress!, 1, &meanSquare, vDSP_Length(frames))
    }
    return (mono, min(1, sqrt(max(0, meanSquare))))
}

/// Coalesce tap peaks before crossing to the UI; retain no PCM and never wait for its consumer.
final class CaptureLevelRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let onLevel: (@Sendable (Float, TimeInterval) -> Void)?
    private var lastTick: TimeInterval?
    private var peak: Float = 0
    private let deliveryAllowed: @Sendable () -> Bool

    init(onLevel: (@Sendable (Float, TimeInterval) -> Void)?, deliveryAllowed: @escaping @Sendable () -> Bool = { true }) {
        self.onLevel = onLevel; self.deliveryAllowed = deliveryAllowed
    }

    func receive(rms: Float, at uptime: TimeInterval) {
        guard let onLevel, uptime.isFinite, uptime >= 0, rms.isFinite, rms >= 0 else { return }
        guard deliveryAllowed() else {
            lock.withLock { lastTick = nil; peak = 0 }
            return
        }
        let tick = (uptime * 10).rounded(.down)
        guard tick.isFinite else { return }
        lock.lock()
        guard lastTick.map({ tick >= $0 }) ?? true else { lock.unlock(); return }
        peak = max(peak, rms)
        guard tick != lastTick else { lock.unlock(); return }
        lastTick = tick
        let level = peak
        peak = 0
        lock.unlock()
        onLevel(level, uptime)
    }
}

/// Allocation-free bridge from the audio tap's coalesced level callback to a single UI consumer task.
public final class CaptureLevelDelivery: @unchecked Sendable {
    public struct Sample: Sendable, Equatable {
        public let rms: Float
        public let uptime: TimeInterval
    }
    private let lock = NSLock()
    private var latest: Sample?
    private let continuation: AsyncStream<Void>.Continuation
    public let notifications: AsyncStream<Void>

    public init() {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        notifications = pair.stream
        continuation = pair.continuation
    }

    public func send(rms: Float, at uptime: TimeInterval) {
        lock.withLock { latest = Sample(rms: rms, uptime: uptime) }
        continuation.yield(())
    }

    public func takeLatest() -> Sample? {
        lock.withLock {
            defer { latest = nil }
            return latest
        }
    }

    public func finish() {
        lock.withLock { latest = nil }
        continuation.finish()
    }
}

/// Checked on the tap before dispatch; the UI never suspends microphone input or health counters.
public final class CaptureLevelGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true
    public init() {}
    public var isEnabled: Bool { lock.withLock { enabled } }
    public func setEnabled(_ value: Bool) { lock.withLock { enabled = value } }
}
