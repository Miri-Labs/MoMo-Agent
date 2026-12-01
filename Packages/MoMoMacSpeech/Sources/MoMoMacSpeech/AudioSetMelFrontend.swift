import Accelerate
import Foundation

/// Exact HuggingFace `ASTFeatureExtractor` / Kaldi 128-mel fbank frontend in Accelerate vDSP
/// for `MIT/ast-finetuned-audioset-10-10-0.4593`:
///   1. Global zero-mean on the 10.24s audio window
///   2. Kaldi `snip_edges=true` framing (`frame_length=400` [25 ms], `frame_shift=160` [10 ms])
///   3. Per-frame DC offset removal
///   4. Per-frame Kaldi pre-emphasis (`0.97`): `y[0] = 0.03 * x[0]`, `y[i] = x[i] - 0.97 * x[i-1]`
///   5. 400-pt Hanning-windowed 512-pt RFFT power spectrum (`257` frequency bins)
///   6. Multiply by exported `kaldi_mel_128x257.bin` (`[128, 257]`) + clamped natural log
///   7. Right-pad with `0.0` (or truncate) to `1024` time frames BEFORE normalization
///   8. Normalize: `(log_mel - normMean) / (normStd * 2.0)`
///
/// Output layout: `[1024, 128]` row-major Float32 ready for CoreML `fbank` `[1, 1024, 128]`.
public final class AudioSetMelFrontend: @unchecked Sendable {
    public static let sampleRate = 16_000
    public static let frameLength = 400
    public static let frameShift = 160
    public static let fftLength = 512
    public static let numFreqBins = 257
    public static let numMels = 128
    public static let maxFrames = 1024
    public static let preEmphasis: Float = 0.97
    /// Exact number of 16 kHz samples producing 1024 Kaldi frames: (1024 - 1) * 160 + 400 = 164,080 (~10.255s)
    public static let windowSamples = (maxFrames - 1) * frameShift + frameLength

    public let normMean: Float
    public let normStd: Float

    private let melFilterbank: [Float] // [128, 257]
    private let dftCos: [Float]        // [257, 400] (Hanning-windowed)
    private let dftSin: [Float]        // [257, 400] (Hanning-windowed)

    public init(
        melFilterbankURL: URL,
        windowURL: URL,
        normMean: Float = -4.2677393,
        normStd: Float = 4.5689974
    ) throws {
        self.normMean = normMean
        self.normStd = normStd

        let melData = try Data(contentsOf: melFilterbankURL)
        let expectedMelBytes = Self.numMels * Self.numFreqBins * MemoryLayout<Float>.size
        guard melData.count == expectedMelBytes else {
            throw SpeechEngineError.invalidBundle("AudioSet mel filterbank size mismatch: \(melData.count)")
        }
        self.melFilterbank = melData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }

        let winData = try Data(contentsOf: windowURL)
        let expectedWinBytes = Self.frameLength * MemoryLayout<Float>.size
        guard winData.count == expectedWinBytes else {
            throw SpeechEngineError.invalidBundle("AudioSet hanning window size mismatch: \(winData.count)")
        }
        let win = winData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }

        var cosMat = [Float](repeating: 0, count: Self.numFreqBins * Self.frameLength)
        var sinMat = [Float](repeating: 0, count: Self.numFreqBins * Self.frameLength)
        let twoPiOverFFT = 2.0 * Double.pi / Double(Self.fftLength)
        for k in 0..<Self.numFreqBins {
            let rowOff = k * Self.frameLength
            let kf = Double(k)
            for n in 0..<Self.frameLength {
                let angle = twoPiOverFFT * kf * Double(n)
                let w = Double(win[n])
                cosMat[rowOff + n] = Float(w * cos(angle))
                sinMat[rowOff + n] = Float(-w * sin(angle))
            }
        }
        self.dftCos = cosMat
        self.dftSin = sinMat
    }

    /// Extracts exact `[1024, 128]` row-major normalized Kaldi fbank features for one audio slice.
    /// Slices shorter than `windowSamples` are right-padded with zeros in feature space BEFORE
    /// normalization, matching `ASTFeatureExtractor` bit-for-bit.
    public func extractWindow(_ samples: ArraySlice<Float>) -> [Float] {
        let totalOut = Self.maxFrames * Self.numMels
        let invScale: Float = 1.0 / (normStd * 2.0)
        let padNormValue: Float = (0.0 - normMean) * invScale

        guard !samples.isEmpty else {
            return [Float](repeating: padNormValue, count: totalOut)
        }

        // 1. Copy bounded window and subtract global mean (matching ASTFeatureExtractor)
        let takeCount = min(samples.count, Self.windowSamples)
        let paddedLen = max(takeCount, Self.frameLength)
        var x = [Float](repeating: 0, count: paddedLen)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                x.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: base, count: takeCount)
                }
            }
        }
        var sumD: Double = 0
        for i in 0..<takeCount {
            sumD += Double(x[i])
        }
        let globalMean = Float(sumD / Double(takeCount))
        var negGlobalMean = -globalMean
        x.withUnsafeMutableBufferPointer { buf in
            vDSP_vsadd(buf.baseAddress!, 1, &negGlobalMean, buf.baseAddress!, 1, vDSP_Length(takeCount))
        }

        // 2. Frame slicing + per-frame DC removal + Kaldi pre-emphasis (0.97)
        let rawFrames = 1 + (paddedLen - Self.frameLength) / Self.frameShift
        let T = min(Self.maxFrames, max(1, rawFrames))
        let L = Self.frameLength
        let K = Self.numFreqBins

        var frames = [Float](repeating: 0, count: T * L)
        let oneMinusPre: Float = 1.0 - Self.preEmphasis
        let preCoef = Self.preEmphasis

        x.withUnsafeBufferPointer { xBuf in
            frames.withUnsafeMutableBufferPointer { fBuf in
                let xBase = xBuf.baseAddress!
                let fBase = fBuf.baseAddress!
                for t in 0..<T {
                    let srcOff = t * Self.frameShift
                    let dstOff = t * L
                    var frameMean: Float = 0
                    vDSP_meanv(xBase + srcOff, 1, &frameMean, vDSP_Length(L))
                    var prev = xBase[srcOff] - frameMean
                    fBase[dstOff] = prev * oneMinusPre
                    for i in 1..<L {
                        let cur = xBase[srcOff + i] - frameMean
                        fBase[dstOff + i] = cur - preCoef * prev
                        prev = cur
                    }
                }
            }
        }

        // 3. Windowed 512-pt RFFT power spectrum via BLAS/vDSP matrix multiply:
        //    realSpec [257, T] = dftCos [257, 400] * frames^T [400, T]
        var framesT = [Float](repeating: 0, count: L * T)
        vDSP_mtrans(frames, 1, &framesT, 1, vDSP_Length(L), vDSP_Length(T))
        var realSpec = [Float](repeating: 0, count: K * T)
        var imagSpec = [Float](repeating: 0, count: K * T)
        vDSP_mmul(dftCos, 1, framesT, 1, &realSpec, 1, vDSP_Length(K), vDSP_Length(T), vDSP_Length(L))
        vDSP_mmul(dftSin, 1, framesT, 1, &imagSpec, 1, vDSP_Length(K), vDSP_Length(T), vDSP_Length(L))

        let specLen = vDSP_Length(K * T)
        vDSP_vsq(realSpec, 1, &realSpec, 1, specLen)
        vDSP_vsq(imagSpec, 1, &imagSpec, 1, specLen)
        vDSP_vadd(realSpec, 1, imagSpec, 1, &realSpec, 1, specLen)

        // 4. Mel filterbank [128, T] = melFilterbank [128, 257] * power [257, T]
        var mel = [Float](repeating: 0, count: Self.numMels * T)
        vDSP_mmul(melFilterbank, 1, realSpec, 1, &mel, 1, vDSP_Length(Self.numMels), vDSP_Length(T), vDSP_Length(K))

        // 5. Clamp to float32 eps (1.1920929e-7, exact Kaldi floor) and take natural log
        let melCount = Self.numMels * T
        var floorEps = Float.ulpOfOne
        var ceilMax = Float.greatestFiniteMagnitude
        var melCount32 = Int32(melCount)
        mel.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            vDSP_vclip(ptr, 1, &floorEps, &ceilMax, ptr, 1, vDSP_Length(melCount))
            vvlogf(ptr, ptr, &melCount32)
            // 6. Normalize active frames: (mel - normMean) * invScale
            var negMean = -normMean
            var scale = invScale
            vDSP_vsadd(ptr, 1, &negMean, ptr, 1, vDSP_Length(melCount))
            vDSP_vsmul(ptr, 1, &scale, ptr, 1, vDSP_Length(melCount))
        }

        // 7. Transpose [128, T] -> [T, 128] into [1024, 128] output (remaining frames filled with padNormValue)
        var output = [Float](repeating: padNormValue, count: totalOut)
        vDSP_mtrans(mel, 1, &output, 1, vDSP_Length(T), vDSP_Length(Self.numMels))
        return output
    }
}
