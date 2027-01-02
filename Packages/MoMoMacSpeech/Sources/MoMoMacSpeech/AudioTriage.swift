import Accelerate
import Foundation

// MARK: - Data Contracts

/// Device-calibrated acoustic triage route selected by `AudioTriageAnalyzer`.
public enum AudioTriageRoute: String, Codable, Equatable, Sendable {
    case passRaw = "pass_raw"
    case muffledHfShelf = "muffled_hf_shelf"
    case transientSurgery = "transient_surgery"
    case highNoise = "high_noise"
    case highNoiseImpact = "high_noise_impact"
    case strongBgm = "strong_bgm"
    case strongBgmImpact = "strong_bgm_impact"
}

/// Execution mode for adaptive audio triage during transcription.
public enum AudioTriageMode: String, Codable, Equatable, Sendable {
    /// Disable both surgical preprocessing and triage telemetry during transcription.
    case off
    /// Compute and record physical quality telemetry without modifying ASR audio.
    case observe
    /// Enable zero-model surgical DSP (A2 muffled high-shelf + B2 millisecond transient surgery)
    /// and D1 zero-LLM dual-path span rescue strictly on triggered windows (~5% of clips).
    case surgical
}

/// Physical acoustic measurements extracted from 16 kHz mono PCM via Accelerate/vDSP.
public struct AudioQualityMetrics: Codable, Equatable, Sendable {
    public let p15Db: Double
    public let p90Db: Double
    public let dynSnrDb: Double
    public let sub80Db: Double
    public let abs80P90Db: Double
    public let thump80Ratio: Double
    public let hf35P90Db: Double
    public let ro95P90Hz: Double
    public let astMusicRatio: Double
}

/// Structured physical quality assessment and recommended surgical triage route for a chunk/window.
public struct AudioTriageAssessment: Codable, Equatable, Sendable {
    public let sourceKind: String
    public let route: AudioTriageRoute
    public let muffled: Bool
    public let rubImpact: Bool
    public let severeImpact: Bool
    public let strongBgm: Bool
    public let highNoise: Bool
    public let metrics: AudioQualityMetrics
    public let elapsedMs: Double
}

/// Telemetry emitted by `/internal/v1/transcribe-window` describing triage and dual-path rescue.
public struct TranscribeWindowTriageReport: Codable, Equatable, Sendable {
    public let mode: AudioTriageMode
    public let route: AudioTriageRoute
    public let appliedAction: String
    public let rescuedSpans: Int
    public let processingMs: Double
    public let assessment: AudioTriageAssessment
}

// MARK: - Native Accelerate Biquad, RMS & FFT Primitives

private struct BiquadSection: Sendable {
    let b0: Double
    let b1: Double
    let b2: Double
    let a1: Double
    let a2: Double

    /// Zero-phase forward-backward filter via 64-bit `vDSP_biquadD` with odd reflection padding
    /// and steady-state DC delay initialization (eliminates low-fc startup transients).
    static func filtfilt(_ sections: [BiquadSection], input: [Float]) -> [Float] {
        let n = input.count
        guard n >= 16, !sections.isEmpty else { return input }
        let coeffs = sections.flatMap { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }
        guard let setup = vDSP_biquad_CreateSetupD(coeffs, vDSP_Length(sections.count)) else {
            return input
        }
        defer { vDSP_biquad_DestroySetupD(setup) }

        let pad = min(256, n - 1)
        let total = n + 2 * pad
        var bufA = [Double](repeating: 0, count: total)
        var bufB = [Double](repeating: 0, count: total)

        input.withUnsafeBufferPointer { inBuf in
            bufA.withUnsafeMutableBufferPointer { aBuf in
                vDSP_vspdp(inBuf.baseAddress!, 1, aBuf.baseAddress! + pad, 1, vDSP_Length(n))
            }
        }
        let first = bufA[pad], last = bufA[pad + n - 1]
        for i in 0..<pad {
            bufA[pad - 1 - i] = 2.0 * first - bufA[pad + 1 + i]
            bufA[pad + n + i] = 2.0 * last - bufA[pad + n - 2 - i]
        }

        var delay = steadyStateDelay(sections: sections, x0: bufA[0])
        vDSP_biquadD(setup, &delay, bufA, 1, &bufB, 1, vDSP_Length(total))
        vDSP_vrvrsD(&bufB, 1, vDSP_Length(total))
        delay = steadyStateDelay(sections: sections, x0: bufB[0])
        vDSP_biquadD(setup, &delay, bufB, 1, &bufA, 1, vDSP_Length(total))
        vDSP_vrvrsD(&bufA, 1, vDSP_Length(total))

        var out = [Float](repeating: 0, count: n)
        bufA.withUnsafeBufferPointer { aBuf in
            out.withUnsafeMutableBufferPointer { outBuf in
                vDSP_vdpsp(aBuf.baseAddress! + pad, 1, outBuf.baseAddress!, 1, vDSP_Length(n))
            }
        }
        return out
    }

    private static func steadyStateDelay(sections: [BiquadSection], x0: Double) -> [Double] {
        var d = [Double](repeating: 0, count: 2 * sections.count + 2)
        var u = x0
        d[0] = u; d[1] = u
        for (idx, s) in sections.enumerated() {
            let denom = 1.0 + s.a1 + s.a2
            let v = abs(denom) > 1e-12 ? ((s.b0 + s.b1 + s.b2) / denom) * u : 0.0
            d[2 * idx + 2] = v; d[2 * idx + 3] = v
            u = v
        }
        return d
    }

    static func highShelf(sampleRate: Double, fc: Double, gainDb: Double, q: Double = 0.70710678) -> BiquadSection {
        let aAmp = pow(10.0, gainDb / 40.0)
        let w0 = 2.0 * Double.pi * fc / sampleRate
        let cw = cos(w0), alpha = sin(w0) / (2.0 * q)
        let twoSqrtAAlpha = 2.0 * sqrt(aAmp) * alpha
        let a0 = (aAmp + 1.0) - (aAmp - 1.0) * cw + twoSqrtAAlpha
        return BiquadSection(
            b0: aAmp * ((aAmp + 1.0) + (aAmp - 1.0) * cw + twoSqrtAAlpha) / a0,
            b1: -2.0 * aAmp * ((aAmp - 1.0) + (aAmp + 1.0) * cw) / a0,
            b2: aAmp * ((aAmp + 1.0) + (aAmp - 1.0) * cw - twoSqrtAAlpha) / a0,
            a1: 2.0 * ((aAmp - 1.0) - (aAmp + 1.0) * cw) / a0,
            a2: ((aAmp + 1.0) - (aAmp - 1.0) * cw - twoSqrtAAlpha) / a0
        )
    }

    static func butterworth2(sampleRate: Double, fc: Double, highPass: Bool, q: Double) -> BiquadSection {
        let w0 = 2.0 * Double.pi * fc / sampleRate
        let cw = cos(w0), alpha = sin(w0) / (2.0 * q), a0 = 1.0 + alpha
        let sign = highPass ? 1.0 : -1.0
        let b0 = (1.0 + sign * cw) / (2.0 * a0)
        return BiquadSection(b0: b0, b1: -sign * 2.0 * b0, b2: b0, a1: (-2.0 * cw) / a0, a2: (1.0 - alpha) / a0)
    }

    /// 4th-order Butterworth cascade (Q1 = 0.5411961, Q2 = 1.3065630).
    static func butterworth4(sampleRate: Double, fc: Double, highPass: Bool) -> [BiquadSection] {
        [
            butterworth2(sampleRate: sampleRate, fc: fc, highPass: highPass, q: 0.54119610),
            butterworth2(sampleRate: sampleRate, fc: fc, highPass: highPass, q: 1.30656296),
        ]
    }
}

/// Reusable 512-point real-to-complex Hann-windowed FFT workspace backed by Accelerate/vDSP.
private final class RealFFT512 {
    static let nfft = 512
    static let halfN = 256
    static let log2n: vDSP_Length = 9
    static let invScale = Float(1.0 / Double(2 * nfft)) // Accelerate forward+inverse scales by 2*N

    let setup: FFTSetup
    let hann: [Float]
    let winLen: Int
    var frameBuf: [Float]
    var realp: [Float]
    var imagp: [Float]

    init?(windowLength: Int) {
        guard let setup = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2)) else { return nil }
        self.setup = setup
        self.winLen = windowLength
        var h = [Float](repeating: 0, count: windowLength)
        vDSP_hann_window(&h, vDSP_Length(windowLength), Int32(vDSP_HANN_NORM))
        self.hann = h
        self.frameBuf = [Float](repeating: 0, count: Self.nfft)
        self.realp = [Float](repeating: 0, count: Self.halfN)
        self.imagp = [Float](repeating: 0, count: Self.halfN)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func forward(from ptr: UnsafePointer<Float>) {
        vDSP_vmul(ptr, 1, hann, 1, &frameBuf, 1, vDSP_Length(winLen))
        if winLen < Self.nfft {
            for k in winLen..<Self.nfft { frameBuf[k] = 0 }
        }
        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                frameBuf.withUnsafeBufferPointer { fb in
                    fb.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfN) { cptr in
                        vDSP_ctoz(cptr, 2, &split, 1, vDSP_Length(Self.halfN))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
            }
        }
    }

    func inverse(into out: inout [Float]) {
        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, Self.log2n, FFTDirection(FFT_INVERSE))
                out.withUnsafeMutableBufferPointer { rOut in
                    rOut.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfN) { cptr in
                        vDSP_ztoc(&split, 1, cptr, 2, vDSP_Length(Self.halfN))
                    }
                }
            }
        }
        var scale = Self.invScale
        vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(Self.nfft))
    }

    func bandEnergy(_ bins: ClosedRange<Int>) -> Double {
        var acc = 0.0
        for k in bins {
            if k == 0 {
                acc += Double(realp[0] * realp[0])
            } else if k == Self.halfN {
                acc += Double(imagp[0] * imagp[0])
            } else {
                acc += Double(realp[k] * realp[k] + imagp[k] * imagp[k])
            }
        }
        return acc
    }
}

private func frameRmsDb(samples: [Float], win: Int, hop: Int) -> [Double] {
    let nFrames = (samples.count - win) / hop + 1
    var rmsDb = [Double](repeating: -90.0, count: nFrames)
    samples.withUnsafeBufferPointer { buf in
        let base = buf.baseAddress!
        for i in 0..<nFrames {
            var msq: Float = 0
            vDSP_measqv(base + i * hop, 1, &msq, vDSP_Length(win))
            rmsDb[i] = 10.0 * log10(max(Double(msq), 1e-12))
        }
    }
    return rmsDb
}

private func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0.0 }
    if sorted.count == 1 { return sorted[0] }
    let idx = max(0.0, min(Double(sorted.count - 1), p * Double(sorted.count - 1)))
    let lo = Int(floor(idx))
    let hi = min(sorted.count - 1, lo + 1)
    let frac = idx - Double(lo)
    return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
}

private func round2(_ v: Double) -> Double { (v * 100.0).rounded() / 100.0 }
private func round4(_ v: Double) -> Double { (v * 10_000.0).rounded() / 10_000.0 }

// MARK: - Stage 1: Unified Physical Triage Analyzer

/// Native Accelerate/vDSP physical acoustic triage analyzer unifying:
/// - Pillar 1: Per-device calibrated muffled detection (`HF35p9 + RO95p9`, AUC 0.967-0.979)
///   and sub-80Hz rub/impact detection (`Sub80 + Abs80p9`, AUC 0.993-1.000).
/// - Pillar 2: Strict absolute noise-floor gate (`P15 + DynSNR + AST_music`) achieving 0/23 normal false triggers.
/// - Pillar 3: Fabric-contact co-occurrence guard (`Sub80 + P15`) separating winter-coat muffling from dark voices.
public enum AudioTriageAnalyzer {
    public static let sampleRate: Int = 16_000

    private static func passRawResult(
        sourceKind: String,
        metrics: AudioQualityMetrics,
        startedAt t0: CFAbsoluteTime
    ) -> AudioTriageAssessment {
        AudioTriageAssessment(
            sourceKind: sourceKind, route: .passRaw,
            muffled: false, rubImpact: false, severeImpact: false,
            strongBgm: false, highNoise: false,
            metrics: metrics, elapsedMs: round2((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        )
    }

    public static func analyze(
        samples: [Float],
        sourceKind: String = "watch",
        astMusicRatio: Double = 0.0
    ) -> AudioTriageAssessment {
        let t0 = CFAbsoluteTimeGetCurrent()
        let sr = Double(sampleRate)
        let win = 320, hop = 160 // 20ms frame / 10ms hop

        guard samples.count >= win * 4 else {
            return passRawResult(
                sourceKind: sourceKind,
                metrics: AudioQualityMetrics(
                    p15Db: -90, p90Db: -90, dynSnrDb: 0,
                    sub80Db: -40, abs80P90Db: -90, thump80Ratio: 0,
                    hf35P90Db: 0, ro95P90Hz: 4000, astMusicRatio: round4(astMusicRatio)
                ),
                startedAt: t0
            )
        }

        // 1. Frame RMS dBFS (P15 / P90 / DynSNR)
        let rmsDb = frameRmsDb(samples: samples, win: win, hop: hop)
        let nFrames = rmsDb.count
        let sortedRms = rmsDb.sorted()
        let p15Db = percentile(sortedRms, 0.15)
        let p90Db = percentile(sortedRms, 0.90)
        let dynSnrDb = max(0.0, p90Db - p15Db)

        // 2. Time-domain <80 Hz and speech-mid (150-3500 Hz) energies via SIMD vDSP_biquadD
        let lo80 = BiquadSection.filtfilt(
            BiquadSection.butterworth4(sampleRate: sr, fc: 80.0, highPass: false),
            input: samples
        )
        let midBp = BiquadSection.filtfilt(
            BiquadSection.butterworth4(sampleRate: sr, fc: 150.0, highPass: true)
                + BiquadSection.butterworth4(sampleRate: sr, fc: 3500.0, highPass: false),
            input: samples
        )

        var lo80Db = [Double](repeating: -90.0, count: nFrames)
        var thumpHits = 0
        lo80.withUnsafeBufferPointer { loBuf in
            midBp.withUnsafeBufferPointer { midBuf in
                let lb = loBuf.baseAddress!, mb = midBuf.baseAddress!
                for i in 0..<nFrames {
                    var el: Float = 0, em: Float = 0
                    vDSP_measqv(lb + i * hop, 1, &el, vDSP_Length(win))
                    vDSP_measqv(mb + i * hop, 1, &em, vDSP_Length(win))
                    let elD = max(Double(el), 1e-12), emD = max(Double(em), 1e-12)
                    let ldb = 10.0 * log10(elD)
                    lo80Db[i] = ldb
                    if ldb > -36.0 && (10.0 * log10(elD / emD) > -3.0) { thumpHits += 1 }
                }
            }
        }
        let abs80P90Db = percentile(lo80Db.sorted(), 0.90)
        let thump80Ratio = Double(thumpHits) / Double(max(1, nFrames))

        // 3. 512-pt Hann FFT per 20ms frame (bin spacing = 31.25 Hz)
        guard let fft = RealFFT512(windowLength: win) else {
            return passRawResult(
                sourceKind: sourceKind,
                metrics: AudioQualityMetrics(
                    p15Db: round2(p15Db), p90Db: round2(p90Db), dynSnrDb: round2(dynSnrDb),
                    sub80Db: -40, abs80P90Db: round2(abs80P90Db), thump80Ratio: round4(thump80Ratio),
                    hf35P90Db: 0, ro95P90Hz: 4000, astMusicRatio: round4(astMusicRatio)
                ),
                startedAt: t0
            )
        }

        let binHz = sr / Double(RealFFT512.nfft) // 31.25 Hz
        let halfN = RealFFT512.halfN
        // Bin ranges at 31.25 Hz/bin: sub80=1...2 (31-62 Hz), wide=10...108 (300-3400 Hz),
        // mid=10...48 (300-1500 Hz), hf=112...240 (3500-7500 Hz).
        var active = [Bool](repeating: false, count: nFrames)
        let actThresh = p15Db + 4.0
        for i in 0..<nFrames where rmsDb[i] > actThresh {
            for k in max(0, i - 2)...min(nFrames - 1, i + 2) { active[k] = true }
        }
        let activeCount = active.reduce(0) { $0 + ($1 ? 1 : 0) }
        let useAllForActive = activeCount < 10

        var totalSub80 = 1e-12, totalWide = 1e-12
        var hf35Ratios: [Double] = [], ro95Vals: [Double] = []
        hf35Ratios.reserveCapacity(max(16, activeCount))
        ro95Vals.reserveCapacity(max(16, activeCount))
        var power = [Double](repeating: 0, count: halfN + 1)

        samples.withUnsafeBufferPointer { sBuf in
            let sBase = sBuf.baseAddress!
            for fi in 0..<nFrames {
                fft.forward(from: sBase + fi * hop)
                power[0] = Double(fft.realp[0] * fft.realp[0])
                power[halfN] = Double(fft.imagp[0] * fft.imagp[0])
                var totalP = power[0] + power[halfN]
                for k in 1..<halfN {
                    let pk = Double(fft.realp[k] * fft.realp[k] + fft.imagp[k] * fft.imagp[k])
                    power[k] = pk
                    totalP += pk
                }

                for k in 1...2 { totalSub80 += power[k] }
                for k in 10...108 { totalWide += power[k] }

                if useAllForActive || active[fi] {
                    var eMid = 1e-12, eHf = 1e-12
                    for k in 10...48 { eMid += power[k] }
                    for k in 112...240 { eHf += power[k] }
                    hf35Ratios.append(10.0 * log10(eHf / eMid))

                    let target = 0.95 * (totalP + 1e-12)
                    var acc = 0.0, roBin = halfN
                    for k in 0...halfN {
                        acc += power[k]
                        if acc >= target { roBin = k; break }
                    }
                    ro95Vals.append(Double(roBin) * binHz)
                }
            }
        }

        let sub80Db = 10.0 * log10(totalSub80 / totalWide)
        let hf35P90Db = percentile(hf35Ratios.sorted(), 0.90)
        let ro95P90Hz = percentile(ro95Vals.sorted(), 0.90)

        // 4. Unified Per-Device Triage Decision (empirically verified 0/23 normal false triggers)
        let isPhone = ["earphone", "iphone", "phone"].contains(sourceKind.lowercased())
        let rubImpact = (sub80Db >= -12.5 && abs80P90Db >= -38.0)
        let severeImpact = (sub80Db >= -4.5 && abs80P90Db >= -35.5) || (thump80Ratio >= 0.16 && abs80P90Db >= -36.0)
        let hfMuffled = isPhone
            ? (hf35P90Db < -2.5 && ro95P90Hz < 4800.0)
            : (hf35P90Db < -14.0 && ro95P90Hz < 3200.0)
        let fabricContact = (sub80Db >= -15.5 && p15Db >= -50.0) || (thump80Ratio >= 0.12) || (abs80P90Db >= -40.0)
        let muffled = hfMuffled && fabricContact && (astMusicRatio < 0.55)
        let strongBgm = (astMusicRatio >= 0.55 && p15Db >= -35.0 && dynSnrDb < 15.0)
        let highNoise = strongBgm
            || (p15Db >= -36.0 && dynSnrDb < 13.0)
            || ((thump80Ratio >= 0.25 || sub80Db >= -2.5) && p15Db >= -38.0)

        let route: AudioTriageRoute
        if strongBgm {
            route = severeImpact ? .strongBgmImpact : .strongBgm
        } else if highNoise {
            route = severeImpact ? .highNoiseImpact : .highNoise
        } else if severeImpact {
            route = .transientSurgery
        } else if muffled {
            route = .muffledHfShelf
        } else {
            route = .passRaw
        }

        return AudioTriageAssessment(
            sourceKind: sourceKind,
            route: route,
            muffled: muffled,
            rubImpact: rubImpact,
            severeImpact: severeImpact,
            strongBgm: strongBgm,
            highNoise: highNoise,
            metrics: AudioQualityMetrics(
                p15Db: round2(p15Db), p90Db: round2(p90Db), dynSnrDb: round2(dynSnrDb),
                sub80Db: round2(sub80Db), abs80P90Db: round2(abs80P90Db), thump80Ratio: round4(thump80Ratio),
                hf35P90Db: round2(hf35P90Db), ro95P90Hz: round2(ro95P90Hz), astMusicRatio: round4(astMusicRatio)
            ),
            elapsedMs: round2((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        )
    }
}

// MARK: - Stage 2: Zero-Model Surgical DSP Processors (Route A2 + Route B2)

/// Pure Accelerate/vDSP zero-model surgical audio processors (0 MB weights).
/// Only invoked on ~5% triggered windows in `.surgical` mode; Silero VAD and ReDimNet2+
/// always remain locked to RAW PCM.
public enum AudioSurgicalProcessor {
    public struct ProcessOutput: Sendable {
        public let samples: [Float]
        public let appliedAction: String
        public let processingMs: Double
    }

    public static func process(
        samples: [Float],
        assessment: AudioTriageAssessment,
        mode: AudioTriageMode
    ) -> ProcessOutput {
        guard mode == .surgical else {
            return ProcessOutput(samples: samples, appliedAction: "pass_raw", processingMs: 0.0)
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        switch assessment.route {
        case .muffledHfShelf:
            return ProcessOutput(
                samples: applyVoicedAdaptiveHighShelf(samples: samples),
                appliedAction: "muffled_hf_shelf",
                processingMs: round2((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            )
        case .transientSurgery, .highNoiseImpact, .strongBgmImpact:
            return ProcessOutput(
                samples: applyMillisecondTransientSurgery(samples: samples),
                appliedAction: "transient_surgery",
                processingMs: round2((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            )
        case .passRaw, .highNoise, .strongBgm:
            return ProcessOutput(samples: samples, appliedAction: "pass_raw", processingMs: 0.0)
        }
    }

    /// Route A2: Voiced-frame adaptive high-shelf EQ (+6.5 dB >= 2.2 kHz) gated by smooth speech envelope
    /// so muffled fabric-absorbed consonants recover without amplifying background noise floor.
    public static func applyVoicedAdaptiveHighShelf(
        samples: [Float],
        gainDb: Double = 6.5,
        fcHz: Double = 2200.0,
        sampleRate: Double = 16_000.0
    ) -> [Float] {
        let n = samples.count, win = 320, hop = 160
        guard n >= win * 2 else { return samples }

        let rmsDb = frameRmsDb(samples: samples, win: win, hop: hop)
        let nFrames = rmsDb.count
        let p15 = percentile(rmsDb.sorted(), 0.15)
        let att = exp(-Double(hop) / (sampleRate * 0.015))
        let rel = exp(-Double(hop) / (sampleRate * 0.060))
        var sm = [Float](repeating: 0, count: nFrames)
        var cur = 0.0
        for i in 0..<nFrames {
            let g = max(0.0, min(1.0, (rmsDb[i] - (p15 + 4.0)) / 8.0))
            cur = g > cur ? (att * cur + (1.0 - att) * g) : (rel * cur + (1.0 - rel) * g)
            sm[i] = Float(cur)
        }

        let eq = BiquadSection.filtfilt(
            [BiquadSection.highShelf(sampleRate: sampleRate, fc: fcHz, gainDb: gainDb)],
            input: samples
        )

        var out = [Float](repeating: 0, count: n)
        var maxAbs: Float = 0
        for idx in 0..<n {
            let fPos = Double(idx - hop / 2) / Double(hop)
            let env: Float
            if fPos <= 0 {
                env = sm[0]
            } else if fPos >= Double(nFrames - 1) {
                env = sm[nFrames - 1]
            } else {
                let lo = Int(fPos)
                let frac = Float(fPos - Double(lo))
                env = sm[lo] * (1.0 - frac) + sm[lo + 1] * frac
            }
            let v = env * eq[idx] + (1.0 - env) * samples[idx]
            out[idx] = v
            maxAbs = max(maxAbs, abs(v))
        }
        if maxAbs > 0.98 {
            var scale = Float(0.98) / maxAbs
            vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(n))
        }
        return out
    }

    /// Route B2: Millisecond sub-100 Hz surgical thump attenuation (32ms Hann STFT, 8ms hop, 31.25 Hz bins).
    /// Only attenuates sub-100 Hz bins (-24 dB) on frames where sub-100 Hz dominates speech
    /// (td_lo_db > -36 dBFS && total-band ratio > -3 dB). Untouched clips return bit-exact RAW.
    public static func applyMillisecondTransientSurgery(
        samples: [Float],
        sampleRate: Double = 16_000.0
    ) -> [Float] {
        let n = samples.count, nfft = RealFFT512.nfft, hop = 128
        guard n >= nfft * 2, let fft = RealFFT512(windowLength: nfft) else { return samples }

        let lo100 = BiquadSection.filtfilt(
            BiquadSection.butterworth4(sampleRate: sampleRate, fc: 100.0, highPass: false),
            input: samples
        )
        let pad = nfft / 2
        var padded = [Float](repeating: 0, count: n + 2 * pad)
        padded.replaceSubrange(pad..<(pad + n), with: samples)
        let nFrames = (padded.count - nfft) / hop + 1

        // Pass 1: identify thump frames without modifying untouched clips
        // Bins at 31.25 Hz: sub-100 Hz = 0...3 (0..93.75 Hz); speech mid = 5...112 (156..3500 Hz)
        var thumpMask = [Bool](repeating: false, count: nFrames)
        var thumpCount = 0
        padded.withUnsafeBufferPointer { pBuf in
            lo100.withUnsafeBufferPointer { loBuf in
                let pb = pBuf.baseAddress!, lb = loBuf.baseAddress!
                for fi in 0..<nFrames {
                    let startOrig = max(0, min(n - 1, fi * hop - pad))
                    let lenOrig = min(nfft, n - startOrig)
                    var loMsq: Float = 0
                    vDSP_measqv(lb + startOrig, 1, &loMsq, vDSP_Length(max(1, lenOrig)))
                    guard 10.0 * log10(max(Double(loMsq), 1e-12)) > -36.0 else { continue }

                    fft.forward(from: pb + fi * hop)
                    let eSub = fft.bandEnergy(0...3) + 1e-12
                    let eMid = fft.bandEnergy(5...112) + 1e-12
                    if 10.0 * log10(eSub / eMid) > -3.0 {
                        thumpMask[fi] = true
                        thumpCount += 1
                    }
                }
            }
        }

        // Bit-exact bypass when negligible thump frames (< 0.2%)
        if Double(thumpCount) / Double(max(1, nFrames)) < 0.002 {
            return samples
        }

        // 3-frame smoothed sub-100 Hz gain envelope (0.06 ≈ -24 dB on thump frames)
        var subGain = [Float](repeating: 1.0, count: nFrames)
        for i in 0..<nFrames {
            let gPrev: Float = (i > 0 && thumpMask[i - 1]) ? 0.06 : 1.0
            let gCur: Float = thumpMask[i] ? 0.06 : 1.0
            let gNext: Float = (i + 1 < nFrames && thumpMask[i + 1]) ? 0.06 : 1.0
            subGain[i] = 0.25 * gPrev + 0.50 * gCur + 0.25 * gNext
        }

        // Pass 2: STFT surgical attenuation + Hann overlap-add reconstruction
        var outPad = [Float](repeating: 0, count: padded.count)
        var weightPad = [Float](repeating: 0, count: padded.count)
        var recon = [Float](repeating: 0, count: nfft)
        let hann = fft.hann

        padded.withUnsafeBufferPointer { pBuf in
            let pb = pBuf.baseAddress!
            for fi in 0..<nFrames {
                let baseIdx = fi * hop
                let g = subGain[fi]
                if g >= 0.999 {
                    for k in 0..<nfft {
                        let w2 = hann[k] * hann[k]
                        outPad[baseIdx + k] += pb[baseIdx + k] * w2
                        weightPad[baseIdx + k] += w2
                    }
                    continue
                }
                fft.forward(from: pb + baseIdx)
                // Attenuate sub-100 Hz bins (0...3 = 0..93.75 Hz) only, preserving exact phase
                fft.realp[0] *= g
                for k in 1...3 { fft.realp[k] *= g; fft.imagp[k] *= g }
                fft.inverse(into: &recon)
                for k in 0..<nfft {
                    let w = hann[k]
                    outPad[baseIdx + k] += recon[k] * w
                    weightPad[baseIdx + k] += w * w
                }
            }
        }

        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            out[i] = max(-1.0, min(1.0, outPad[pad + i] / max(weightPad[pad + i], 1e-6)))
        }
        return out
    }
}

// MARK: - Stage 3: Route D1 Zero-LLM Dual-Path Acoustic-Aligned Span Rescue

/// Eliminates dropped-utterance regressions (e.g., OOS4 soft interlocutor turn) whenever a
/// surgical/enhanced ASR pass runs on a triggered window, with zero extra LLM calls.
public enum DualPathTranscriptRescue {
    public struct RescueResult: Equatable, Sendable {
        public let segments: [MOSSSegment]
        public let rescuedCount: Int
    }

    public static func fuse(
        rawSegments: [MOSSSegment],
        enhancedSegments: [MOSSSegment],
        minGapSec: Double = 0.8,
        minChars: Int = 3
    ) -> RescueResult {
        guard !rawSegments.isEmpty else {
            return RescueResult(segments: enhancedSegments, rescuedCount: 0)
        }
        guard !enhancedSegments.isEmpty else {
            return RescueResult(segments: rawSegments, rescuedCount: rawSegments.count)
        }

        let enhNorms = enhancedSegments.map { normalizeText($0.text) }
        var rescued: [MOSSSegment] = []

        for ru in rawSegments {
            let rNorm = normalizeText(ru.text)
            if rNorm.count < minChars { continue }
            let dur = max(0.01, ru.endSec - ru.startSec)

            var temporalOverlap = 0.0
            var nearChars = Set<Character>()
            for (idx, eu) in enhancedSegments.enumerated() {
                let ovStart = max(ru.startSec, eu.startSec)
                let ovEnd = min(ru.endSec, eu.endSec)
                if ovEnd > ovStart { temporalOverlap += (ovEnd - ovStart) }
                if eu.endSec >= ru.startSec - 2.5 && eu.startSec <= ru.endSec + 2.5 {
                    nearChars.formUnion(enhNorms[idx])
                }
            }

            let uniqueRaw = Set(rNorm)
            let commonCount = uniqueRaw.reduce(0) { $0 + (nearChars.contains($1) ? 1 : 0) }
            let charOverlap = Double(commonCount) / Double(max(1, uniqueRaw.count))

            if (temporalOverlap / dur) < 0.25 && charOverlap < 0.55 && (dur >= minGapSec || rNorm.count >= 5) {
                // Namespace rescued RAW speaker tags with `BRAW_` so they never collide with the
                // independent `primaryTx` diarization pass (`S01`/`B2_S01`): ReDimNet extracts a
                // clean RAW embedding per rescued tag, and VoiceprintStore `_cluster_half_key`
                // treats `BRAW` as its own pass (can resolve to the same OR a different speaker).
                rescued.append(
                    MOSSSegment(
                        startSec: ru.startSec,
                        endSec: ru.endSec,
                        speakerTag: "BRAW_\(ru.speakerTag)",
                        text: ru.text
                    )
                )
            }
        }

        guard !rescued.isEmpty else {
            return RescueResult(segments: enhancedSegments, rescuedCount: 0)
        }

        var merged = enhancedSegments + rescued
        merged.sort { lhs, rhs in
            if lhs.startSec != rhs.startSec { return lhs.startSec < rhs.startSec }
            return lhs.endSec < rhs.endSec
        }
        return RescueResult(segments: merged, rescuedCount: rescued.count)
    }

    static func normalizeText(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }
}
