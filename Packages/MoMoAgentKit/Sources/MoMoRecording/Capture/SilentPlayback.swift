import AVFAudio
import Foundation

/// Plays silence into the current audio session. That alone keeps an app with the audio background mode
/// running, so it stands in when the microphone cannot be started.
@MainActor public final class SilentPlayback {
    private let engine = AVAudioEngine()

    public var isRunning: Bool { engine.isRunning }

    public init() {}

    public func start() throws {
        let silence = AVAudioSourceNode { @Sendable _, _, _, buffers in
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            return noErr
        }
        engine.attach(silence)
        engine.connect(silence, to: engine.mainMixerNode, format: nil)
        engine.prepare()
        try engine.start()
    }

    public func stop() { engine.stop() }
}
