import Foundation
import MoMoContracts

/// Zero-allocation capture-time RMS energy accumulator for 16 kHz mono PCM chunks.
///
/// Evaluates 20 ms (320-sample) frames directly inside the PCM write loop using pure
/// linear mean-square comparisons (zero `log10`/`sqrt` per sample or frame).
public struct ChunkEnergyTracker: Sendable {
    public static let sampleRate = 16_000
    public static let frameSize = 320 // 20 ms at 16 kHz
    /// -50 dBFS in linear mean-square power (`10^(-50 / 10) = 1e-5`).
    public static let activeMeanSquareThreshold: Double = 1e-5
    /// Minimum active duration (ms) above -50 dBFS required to keep chunk in speech lane.
    public static let minimumActiveMsForSpeech = 120
    /// Peak ceiling (dBFS) so brief loud single-word utterances (<120 ms) stay in speech lane.
    public static let silentPeakDbfsCeiling: Double = -44.0

    private var frameSumSquares: Double = 0
    private var frameSamples = 0
    private var totalSamples: Int64 = 0
    private var activeMs = 0
    private var peakMeanSquare: Double = 0

    public init() {}

    @inline(__always)
    public mutating func accumulate(_ sample: Float) {
        let clamped = sample.isFinite ? Double(min(1.0, max(-1.0, sample))) : 0
        frameSumSquares += clamped * clamped
        frameSamples += 1
        totalSamples += 1
        if frameSamples == Self.frameSize {
            commitFrame(sampleCount: Self.frameSize)
        }
    }

    public mutating func finalize() -> ChunkAudioActivity? {
        guard totalSamples > 0 else { return nil }
        if frameSamples >= 80 || (totalSamples == Int64(frameSamples) && frameSamples > 0) {
            commitFrame(sampleCount: frameSamples)
        }
        let rawDbfs = peakMeanSquare <= 1e-12
            ? -120.0
            : max(-120.0, min(0.0, 10.0 * log10(peakMeanSquare)))
        let peakFrameDbfs = (rawDbfs * 10.0).rounded() / 10.0
        let likelySilent = activeMs < Self.minimumActiveMsForSpeech && peakFrameDbfs < Self.silentPeakDbfsCeiling
        return ChunkAudioActivity(peakFrameDbfs: peakFrameDbfs, activeMs: activeMs, likelySilent: likelySilent)
    }

    @inline(__always)
    private mutating func commitFrame(sampleCount: Int) {
        let meanSquare = frameSumSquares / Double(sampleCount)
        if meanSquare > peakMeanSquare { peakMeanSquare = meanSquare }
        if meanSquare >= Self.activeMeanSquareThreshold {
            activeMs += sampleCount == Self.frameSize
                ? 20
                : Int((Double(sampleCount) * 1000.0 / Double(Self.sampleRate)).rounded())
        }
        frameSumSquares = 0
        frameSamples = 0
    }
}
