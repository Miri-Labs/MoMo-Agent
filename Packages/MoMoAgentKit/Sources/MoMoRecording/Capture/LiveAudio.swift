import AVFAudio
import Foundation

/// 20 ms of 16 kHz mono PCM for realtime consumers such as wake word, endpointing and streaming ASR.
public struct LiveAudioFrame: Sendable {
    public static let sampleRate: Double = 16_000
    public static let length = 320

    /// Mono samples in [-1, 1], always `length` long.
    public let samples: [Float]
    /// Counts frames since the hub was created and never resets, so a consumer can measure loss.
    public let sequence: UInt64
    /// Host uptime of the first sample.
    public let uptime: TimeInterval
    /// First frame after a capture start, a route switch or dropped audio; consumers reset their state.
    public let discontinuity: Bool
}

public struct LiveAudioStatistics: Sendable, Equatable {
    public var frames: UInt64 = 0
    public var discontinuities: UInt64 = 0
    /// Tap blocks the converter could not keep up with; recording is unaffected.
    public var droppedBlocks: UInt64 = 0
    public var subscribers = 0
}

/// Fans the capture tap out to realtime subscribers. Recording never waits for it: the tap only
/// enqueues, conversion runs on its own task, and a slow subscriber loses its oldest frames.
public final class LiveAudioHub: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<LiveAudioFrame>.Continuation] = [:]
    private var statistics = LiveAudioStatistics()
    private var pendingDiscontinuity = true

    public init() {}

    /// Each call is a new subscriber. The default buffer holds one second.
    public func frames(buffering limit: Int = 50) -> AsyncStream<LiveAudioFrame> {
        let id = UUID()
        let pair = AsyncStream<LiveAudioFrame>.makeStream(bufferingPolicy: .bufferingNewest(max(1, limit)))
        pair.continuation.onTermination = { [weak self] _ in self?.remove(id) }
        lock.withLock { subscribers[id] = pair.continuation }
        return pair.stream
    }

    public var snapshot: LiveAudioStatistics {
        lock.withLock {
            var current = statistics
            current.subscribers = subscribers.count
            return current
        }
    }

    var hasSubscribers: Bool { lock.withLock { !subscribers.isEmpty } }

    /// A sink per capture run; nil when the input rate cannot be converted, which leaves capture running.
    func makeSink(inputSampleRate: Double) -> LiveAudioSink? {
        guard let framer = try? LiveAudioFramer(inputSampleRate: inputSampleRate) else { return nil }
        markDiscontinuity()
        return LiveAudioSink(hub: self, framer: framer)
    }

    func markDiscontinuity() { lock.withLock { pendingDiscontinuity = true } }

    func noteDroppedBlock() {
        lock.withLock {
            statistics.droppedBlocks += 1
            pendingDiscontinuity = true
        }
    }

    func publish(_ samples: [Float], uptime: TimeInterval) {
        let (frame, targets) = lock.withLock { () -> (LiveAudioFrame, [AsyncStream<LiveAudioFrame>.Continuation]) in
            let frame = LiveAudioFrame(samples: samples, sequence: statistics.frames, uptime: uptime,
                                       discontinuity: pendingDiscontinuity)
            statistics.frames += 1
            if pendingDiscontinuity { statistics.discontinuities += 1 }
            pendingDiscontinuity = false
            return (frame, Array(subscribers.values))
        }
        // Yielding to a bufferingNewest stream never waits, and it must happen outside the lock.
        for target in targets { target.yield(frame) }
    }

    private func remove(_ id: UUID) { _ = lock.withLock { subscribers.removeValue(forKey: id) } }
}

/// One capture run's path from the tap to the hub.
final class LiveAudioSink: @unchecked Sendable {
    private let hub: LiveAudioHub
    private let continuation: AsyncStream<CapturedAudioBlock>.Continuation

    init(hub: LiveAudioHub, framer: LiveAudioFramer) {
        self.hub = hub
        // About two seconds of 4096-frame tap blocks at 16 kHz.
        let pair = AsyncStream<CapturedAudioBlock>.makeStream(bufferingPolicy: .bufferingNewest(8))
        continuation = pair.continuation
        Task.detached(priority: .userInitiated) { [hub] in
            var framer = framer
            for await block in pair.stream {
                for frame in framer.append(block.mono, uptime: block.uptime) {
                    hub.publish(frame.samples, uptime: frame.uptime)
                }
            }
        }
    }

    /// Called on the audio tap; returns at once.
    func receive(_ block: CapturedAudioBlock) {
        guard hub.hasSubscribers else { return }
        if case .dropped = continuation.yield(block) { hub.noteDroppedBlock() }
    }

    func finish() { continuation.finish() }
}

/// Converts tap blocks at the hardware rate into fixed 16 kHz frames. Owned by one conversion task.
struct LiveAudioFramer: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private var pending: [Float] = []
    private var pendingUptime: TimeInterval = 0

    init(inputSampleRate: Double) throws {
        guard inputSampleRate.isFinite, (8_000...192_000).contains(inputSampleRate),
              let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputSampleRate, channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: LiveAudioFrame.sampleRate, channels: 1, interleaved: false)
        else { throw AudioCaptureError.unsupportedInput }
        inputFormat = input
        outputFormat = output
        if inputSampleRate == LiveAudioFrame.sampleRate {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: input, to: output) else { throw AudioCaptureError.unsupportedInput }
            self.converter = converter
        }
    }

    /// Returns every complete frame; a partial frame waits for the next block.
    mutating func append(_ mono: [Float], uptime: TimeInterval) -> [(samples: [Float], uptime: TimeInterval)] {
        let converted = convert(mono)
        guard !converted.isEmpty else { return [] }
        if pending.isEmpty { pendingUptime = uptime }
        pending.append(contentsOf: converted)
        let length = LiveAudioFrame.length
        let count = pending.count / length
        guard count > 0 else { return [] }
        let frameSeconds = Double(length) / LiveAudioFrame.sampleRate
        let frames = (0..<count).map { index in
            (Array(pending[index * length ..< (index + 1) * length]), pendingUptime + Double(index) * frameSeconds)
        }
        pending.removeFirst(count * length)
        pendingUptime += Double(count) * frameSeconds
        return frames
    }

    private func convert(_ mono: [Float]) -> [Float] {
        guard let converter else { return mono }
        guard !mono.isEmpty,
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(mono.count))
        else { return [] }
        input.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { source in
            input.floatChannelData![0].update(from: source.baseAddress!, count: mono.count)
        }
        let ratio = LiveAudioFrame.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(mono.count) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, error == nil, output.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }
}

/// Debug only: writes the live stream as 16-bit 16 kHz WAV files so it can be checked by ear.
/// A new file starts at each discontinuity and after `maximumSeconds`; the oldest files go first beyond `maximumBytes`.
public final class LiveAudioWAVRecorder: @unchecked Sendable {
    private let task: Task<Void, Never>

    public init(hub: LiveAudioHub, directory: URL, maximumSeconds: TimeInterval = 600,
                maximumBytes: Int = 500_000_000) {
        let stream = hub.frames(buffering: 250)
        task = Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let maximumFrames = Int(maximumSeconds * LiveAudioFrame.sampleRate) / LiveAudioFrame.length
            let names = ISO8601DateFormatter()
            names.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime]
            var file: AVAudioFile?
            var framesInFile = 0
            for await frame in stream {
                if file == nil || frame.discontinuity || framesInFile >= maximumFrames {
                    DebugAudioFiles.prune(directory, toBytes: maximumBytes)
                    let name = names.string(from: Date()).replacingOccurrences(of: ":", with: "-")
                    file = try? AVAudioFile(forWriting: directory.appendingPathComponent("live-\(name)-\(frame.sequence).wav"),
                                            settings: [AVFormatIDKey: kAudioFormatLinearPCM,
                                                       AVSampleRateKey: LiveAudioFrame.sampleRate,
                                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                                       AVLinearPCMIsFloatKey: false],
                                            commonFormat: .pcmFormatFloat32, interleaved: false)
                    framesInFile = 0
                }
                guard let file,
                      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(LiveAudioFrame.length)) else { continue }
                buffer.frameLength = AVAudioFrameCount(LiveAudioFrame.length)
                frame.samples.withUnsafeBufferPointer { source in
                    buffer.floatChannelData![0].update(from: source.baseAddress!, count: LiveAudioFrame.length)
                }
                try? file.write(from: buffer)
                framesInFile += 1
            }
        }
    }

    public func stop() { task.cancel() }
}
