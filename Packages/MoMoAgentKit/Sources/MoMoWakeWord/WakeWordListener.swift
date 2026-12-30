#if os(iOS) || os(macOS)
import AVFAudio
import Foundation
import MoMoRecording

/// Runs the detector on the live stream in its own task. If it falls behind, only its own frames
/// are lost; recording never waits for it.
public final class WakeWordListener: Sendable {
    public enum Event: Sendable {
        case ready
        /// Stage 1 passed. `clip` names the file in the clips directory when this score saved one.
        /// `wakeAudio` is what stage 2 heard, on a wake only.
        case candidate(WakeWordScore, clip: String?, wakeAudio: [Float]?)
        case failed(any Error)
    }

    /// One utterance passes stage 1 on several scores in a row; only a wake saves another clip within this time.
    private static let clipInterval: TimeInterval = 2
    /// About 2,000 clips.
    private static let clipBytes = 100_000_000
    private let task: Task<Void, Never>

    /// `clips` receives what stage 2 heard as WAV files: private audio that must stay on this device.
    /// `onEvent` runs on the detector's task and must return quickly.
    public init(hub: LiveAudioHub, model: URL, clips: URL, onEvent: @escaping @Sendable (Event) -> Void) {
        task = Task.detached(priority: .userInitiated) {
            do {
                var detector = try WakeWordDetector(directory: model)
                try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
                onEvent(.ready)
                var expected: UInt64?
                var lastClip = -TimeInterval.infinity
                for await frame in hub.frames() {
                    // The frame that carried the discontinuity may itself have been lost.
                    if frame.discontinuity || frame.sequence != expected { detector.restartFromSilence() }
                    expected = frame.sequence + 1
                    guard let score = try detector.feed(frame.samples), score.stage2 != nil else { continue }
                    var clip: String?
                    if score.wake || frame.uptime - lastClip >= Self.clipInterval {
                        let name = "\(score.wake ? "wake" : "candidate")-\(Int(Date().timeIntervalSince1970))-\(frame.sequence).wav"
                        // Diagnostics must never stop detection, so a failed write is dropped.
                        if (try? Self.write(detector.recentAudio, to: clips.appendingPathComponent(name))) != nil {
                            clip = name
                            DebugAudioFiles.prune(clips, toBytes: Self.clipBytes)
                            lastClip = frame.uptime
                        }
                    }
                    onEvent(.candidate(score, clip: clip, wakeAudio: score.wake ? detector.recentAudio : nil))
                }
            } catch { onEvent(.failed(error)) }
        }
    }

    deinit { task.cancel() }

    private static func write(_ samples: [Float], to url: URL) throws {
        let file = try AVAudioFile(forWriting: url,
                                   settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: LiveAudioFrame.sampleRate,
                                              AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false],
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { throw WakeWordError.runtime("clip buffer") }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }
}
#endif
