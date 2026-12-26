#if os(iOS) || os(macOS)
import AVFAudio
import Foundation

/// Plays the speech of a call. A protocol so that calls can be tested without a sound device.
@MainActor public protocol VoiceLinkPlaying: AnyObject {
    /// Speech still to be heard.
    var remaining: TimeInterval { get }
    func start(sampleRate: Double) throws
    /// Mono 16-bit little-endian PCM, played after what is queued.
    func play(_ pcm: Data)
    func setVolume(_ volume: Float)
    func pause()
    func resume()
    /// Drops what is queued and returns to full volume.
    func stop()
    func close()
}

/// Plays into the audio session capture already holds and never configures one.
@MainActor public final class VoiceLinkPlayer: VoiceLinkPlaying {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var queuedUntil: TimeInterval = 0

    public init() {}

    public var remaining: TimeInterval { max(0, queuedUntil - ProcessInfo.processInfo.systemUptime) }

    public func start(sampleRate: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        node.play()
        self.format = format
    }

    public func play(_ pcm: Data) {
        let count = pcm.count / 2
        guard count > 0, let format,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        // A route change stops the engine.
        if !engine.isRunning {
            guard (try? engine.start()) != nil else { return }
            node.play()
        }
        buffer.frameLength = AVAudioFrameCount(count)
        let samples = buffer.floatChannelData![0]
        pcm.withUnsafeBytes { bytes in
            for index in 0..<count {
                samples[index] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
            }
        }
        node.scheduleBuffer(buffer)
        queuedUntil = max(queuedUntil, ProcessInfo.processInfo.systemUptime) + Double(count) / format.sampleRate
    }

    public func setVolume(_ volume: Float) { node.volume = volume }

    public func pause() { node.pause() }

    public func resume() {
        node.volume = 1
        if engine.isRunning { node.play() }
    }

    public func stop() {
        node.stop()
        queuedUntil = 0
        resume()
    }

    public func close() {
        node.stop()
        engine.stop()
    }
}
#endif
