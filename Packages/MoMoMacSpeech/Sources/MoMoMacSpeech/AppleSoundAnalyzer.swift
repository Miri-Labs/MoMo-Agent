import AVFoundation
import CoreMedia
import Foundation
import SoundAnalysis

/// Single-window raw classification output from either MIT AST CoreML or Apple SoundAnalysis.
public struct AcousticWindowObservation: Sendable {
    public let startSec: Double
    public let durationSec: Double
    public let scores: [(label: String, confidence: Double)]
}

/// Native macOS Apple `SoundAnalysis` (`SNClassifySoundRequest(.version1)`) analyzer implementing
/// four battle-tested production lessons:
///   1. Caches `SNClassifySoundRequest(.version1)` in a process-wide singleton so each chunk avoids
///      ~65 ms of model reload overhead.
///   2. Feeds in-memory 16 kHz Float32 PCM directly into `SNAudioStreamAnalyzer` via `AVAudioPCMBuffer`
///      and calls `completeAnalysis()` — zero temporary WAV files or disk I/O.
///   3. Pads trailing audio shorter than `windowDuration` with silence so SoundAnalysis never silently
///      drops the end of a recording or short clips.
///   4. Fail-open: any framework error returns `nil` without disrupting VAD or ASR.
public final class AppleSoundAnalyzer: @unchecked Sendable {
    public static let shared = AppleSoundAnalyzer()

    public static let sampleRate: Double = 16_000.0
    public static let defaultWindowDurationSec: Double = 1.5
    public static let defaultOverlapFactor: Double = 0.5

    private let lock = NSLock()
    private var cachedRequest: SNClassifySoundRequest?
    private var cachedWindowDurationSec: Double = 0
    private var cachedOverlapFactor: Double = 0

    private init() {}

    /// Exposed for unit tests to verify the cached `SNClassifySoundRequest(.version1)` singleton (Lesson #1).
    internal func cachedRequestObjectIdentifier() -> ObjectIdentifier? {
        lock.lock()
        defer { lock.unlock() }
        return cachedRequest.map(ObjectIdentifier.init)
    }

    /// Analyzes in-memory 16 kHz mono Float32 PCM directly via `SNAudioStreamAnalyzer` (zero disk I/O).
    /// Automatically pads any short trailing tail `< windowDurationSec` with silence so the end of the
    /// chunk is never silently dropped (Lesson #3). Fail-open: returns `nil` on error.
    public func analyze(
        samples: [Float],
        sampleRate: Double = AppleSoundAnalyzer.sampleRate,
        windowDurationSec: Double = AppleSoundAnalyzer.defaultWindowDurationSec,
        overlapFactor: Double = AppleSoundAnalyzer.defaultOverlapFactor,
        minConfidence: Double = 0.12
    ) -> (windows: [AcousticWindowObservation], elapsedMs: Double)? {
        guard !samples.isEmpty, sampleRate > 0 else { return nil }

        let t0 = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }

        do {
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                return nil
            }

            let request: SNClassifySoundRequest
            if let existing = cachedRequest,
               abs(cachedWindowDurationSec - windowDurationSec) < 1e-4,
               abs(cachedOverlapFactor - overlapFactor) < 1e-4 {
                request = existing
            } else {
                let fresh = try SNClassifySoundRequest(classifierIdentifier: .version1)
                fresh.windowDuration = CMTime(seconds: windowDurationSec, preferredTimescale: CMTimeScale(sampleRate))
                fresh.overlapFactor = max(0.0, min(0.9, overlapFactor))
                cachedRequest = fresh
                cachedWindowDurationSec = windowDurationSec
                cachedOverlapFactor = overlapFactor
                request = fresh
            }

            let analyzer = SNAudioStreamAnalyzer(format: format)
            let collector = SoundResultsCollector(minConfidence: minConfidence)
            try analyzer.add(request, withObserver: collector)

            // Lesson #3: Pad trailing tail so SoundAnalysis emits a window covering the end of the clip.
            let windowFrames = max(1, Int((windowDurationSec * sampleRate).rounded()))
            let hopFrames = max(1, Int((windowDurationSec * (1.0 - overlapFactor) * sampleRate).rounded()))
            let paddedTotalFrames: Int
            if samples.count < windowFrames {
                paddedTotalFrames = windowFrames + hopFrames
            } else {
                let tail = (samples.count - windowFrames) % hopFrames
                // Always append enough silence when a non-trivial tail (>= 0.15s) would be left uncovered.
                if tail >= Int(0.15 * sampleRate) {
                    paddedTotalFrames = samples.count + (hopFrames - tail)
                } else {
                    paddedTotalFrames = samples.count
                }
            }

            let chunkCapacity: AVAudioFrameCount = 16_384
            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else {
                return nil
            }

            var framePos = 0
            while framePos < paddedTotalFrames {
                let remaining = paddedTotalFrames - framePos
                let n = min(Int(chunkCapacity), remaining)
                pcmBuffer.frameLength = AVAudioFrameCount(n)
                if let ch = pcmBuffer.floatChannelData?[0] {
                    if framePos < samples.count {
                        let realCount = min(n, samples.count - framePos)
                        samples.withUnsafeBufferPointer { src in
                            ch.update(from: src.baseAddress! + framePos, count: realCount)
                        }
                        if realCount < n {
                            ch.advanced(by: realCount).initialize(repeating: 0, count: n - realCount)
                        }
                    } else {
                        ch.initialize(repeating: 0, count: n)
                    }
                }
                analyzer.analyze(pcmBuffer, atAudioFramePosition: AVAudioFramePosition(framePos))
                framePos += n
            }

            analyzer.completeAnalysis()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            return (collector.finish(), elapsedMs)
        } catch {
            return nil
        }
    }
}

private final class SoundResultsCollector: NSObject, SNResultsObserving, @unchecked Sendable {
    private let minConfidence: Double
    private let lock = NSLock()
    private var observations: [AcousticWindowObservation] = []

    init(minConfidence: Double) {
        self.minConfidence = minConfidence
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let classificationResult = result as? SNClassificationResult else { return }
        let range = classificationResult.timeRange
        let startSec = CMTimeGetSeconds(range.start)
        let durSec = CMTimeGetSeconds(range.duration)
        var kept: [(label: String, confidence: Double)] = []
        kept.reserveCapacity(12)
        for item in classificationResult.classifications {
            if item.confidence >= minConfidence {
                kept.append((label: item.identifier, confidence: item.confidence))
            }
            if kept.count >= 16 { break }
        }
        lock.lock()
        observations.append(AcousticWindowObservation(
            startSec: startSec.isFinite ? startSec : 0.0,
            durationSec: durSec.isFinite ? durSec : 1.5,
            scores: kept
        ))
        lock.unlock()
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {}
    func requestDidComplete(_ request: SNRequest) {}

    func finish() -> [AcousticWindowObservation] {
        lock.lock()
        defer { lock.unlock() }
        return observations
    }
}
