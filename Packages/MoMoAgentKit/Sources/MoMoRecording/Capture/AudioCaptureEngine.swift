import AVFAudio
import Accelerate
import Foundation

public enum AudioCaptureError: Error, Equatable {
    case unsupportedInput, unexpectedInputRoute, bufferOverflow, discontinuousInput, alreadyRunning, notRunning
}

public struct CapturedAudioBlock: Sendable {
    public let mono: [Float]
    public let sampleTime: Int64?
    public let uptime: TimeInterval
    public let wallClock: Date
    public let normalizedLevel: Float
}

public struct AudioCaptureInput: Sendable {
    public let sampleRate: Double
    public let blocks: AsyncThrowingStream<CapturedAudioBlock, any Error>
}

/// The tap only copies one bounded PCM block. Encoding, files and SQLite run on its consumer.
@MainActor public final class AudioCaptureEngine {
    private var engine: AVAudioEngine?
    private var continuation: AsyncThrowingStream<CapturedAudioBlock, any Error>.Continuation?
    private var installed = false
    private var tapHealth = CaptureTapHealth()
    private var liveSink: LiveAudioSink?

    /// Nonempty tap arrivals, independent of encoder consumption; remains readable after stop.
    public var healthSnapshot: CaptureDiagnosticTapSnapshot { tapHealth.snapshot() }
    /// A route or configuration change stops AVAudioEngine without finishing the block stream.
    public var isRunning: Bool { installed && engine?.isRunning == true }

    public init() {}

    /// onLevel runs on the audio tap at most once per 100ms bucket and must return immediately.
    /// `live` receives the same gated input as 16 kHz frames; it can never stall or stop this capture.
    public func start(inputAllowed: @escaping @Sendable () -> Bool = { true },
                      levelDeliveryAllowed: @escaping @Sendable () -> Bool = { true },
                      onLevel: (@Sendable (Float, TimeInterval) -> Void)? = nil,
                      live: LiveAudioHub? = nil) throws -> AudioCaptureInput {
        guard !installed else { throw AudioCaptureError.alreadyRunning }
        // Allocate a fresh AVAudioEngine on every start so inputNode never carries a stale
        // pre-deactivation hardware sample rate (e.g. 24 kHz vs 48 kHz) into installTap.
        let audioEngine = AVAudioEngine()
        let health = CaptureTapHealth()
        let levels = CaptureLevelRelay(onLevel: onLevel, deliveryAllowed: levelDeliveryAllowed)
        tapHealth = health
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate.isFinite, (8_000...192_000).contains(format.sampleRate),
              (1...2).contains(format.channelCount), format.commonFormat == .pcmFormatFloat32,
              !format.isInterleaved else { throw AudioCaptureError.unsupportedInput }
        let pair = AsyncThrowingStream<CapturedAudioBlock, any Error>.makeStream(bufferingPolicy: .bufferingOldest(32))
        let sink = pair.continuation
        let liveSink = live?.makeSink(inputSampleRate: format.sampleRate)
        self.liveSink = liveSink
        // Each tap owns its health counters, so a late old callback cannot affect a new start.
        input.installTap(onBus: 0, bufferSize: 4_096, format: format) { @Sendable buffer, time in
            let count = Int(buffer.frameLength)
            guard count > 0 else { return }
            health.received(frames: count, at: ProcessInfo.processInfo.systemUptime)
            guard inputAllowed() else {
                sink.finish(throwing: AudioCaptureError.unexpectedInputRoute)
                return
            }
            guard count <= 8_192, let channels = buffer.floatChannelData,
                  (1...2).contains(buffer.format.channelCount) else {
                sink.finish(throwing: AudioCaptureError.unsupportedInput)
                return
            }
            let channelCount = Int(buffer.format.channelCount)
            let (mono, level) = copyCaptureSamples(channels, channelCount: channelCount,
                frames: count, meter: levelDeliveryAllowed())
            let now = ProcessInfo.processInfo.systemUptime
            let uptime = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : now
            let block = CapturedAudioBlock(mono: mono, sampleTime: time.isSampleTimeValid ? time.sampleTime : nil,
                                          uptime: uptime, wallClock: Date(timeIntervalSinceNow: uptime - now),
                                          normalizedLevel: level)
            // The route gate may close while this callback copies the buffer.
            guard inputAllowed() else {
                sink.finish(throwing: AudioCaptureError.unexpectedInputRoute)
                return
            }
            // Metering must not wait for the consumer to encode, seal or persist a chunk.
            levels.receive(rms: block.normalizedLevel, at: uptime)
            liveSink?.receive(block)
            if case .dropped = sink.yield(block) {
                health.dropped()
                sink.finish(throwing: AudioCaptureError.bufferOverflow)
            }
        }
        engine = audioEngine
        continuation = sink; installed = true
        do { audioEngine.prepare(); try audioEngine.start() }
        catch { stop(); throw error }
        return AudioCaptureInput(sampleRate: format.sampleRate, blocks: pair.stream)
    }

    public func stop() {
        if let engine {
            engine.stop()
            if installed { engine.inputNode.removeTap(onBus: 0) }
        }
        installed = false
        engine = nil
        finishInput()
    }

    /// Ends the block stream and the live frames but leaves the microphone running, which holds the
    /// audio session while the route changes.
    public func finishInput() {
        continuation?.finish()
        continuation = nil
        liveSink?.finish()
        liveSink = nil
    }
}

/// The built-in mono microphone needs one copy; a hidden meter needs no RMS calculation.
func copyCaptureSamples(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, channelCount: Int,
                        frames: Int, meter: Bool) -> (samples: [Float], level: Float) {
    precondition((1...2).contains(channelCount) && (1...8_192).contains(frames))
    let mono: [Float]
    if channelCount == 1 {
        mono = Array(UnsafeBufferPointer(start: channels[0], count: frames))
    } else {
        mono = [Float](unsafeUninitializedCapacity: frames) { buffer, initializedCount in
            var half: Float = 0.5
            vDSP_vasm(channels[0], 1, channels[1], 1, &half, buffer.baseAddress!, 1, vDSP_Length(frames))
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
