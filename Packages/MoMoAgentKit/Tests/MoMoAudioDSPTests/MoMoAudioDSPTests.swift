import AVFoundation
import Foundation
import Testing
@testable import MoMoAudioDSP

@Suite("MoMoAudioDSP Regression Matrix")
struct MoMoAudioDSPTests {
    // MARK: - Deterministic Synthetic Signal Generators

    private struct SplitMix64 {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func nextGaussian() -> Double {
            let u1 = max(1e-12, Double(nextUInt64() >> 11) * (1.0 / Double(1 << 53)))
            let u2 = Double(nextUInt64() >> 11) * (1.0 / Double(1 << 53))
            return (-2.0 * log(u1)).squareRoot() * cos(2.0 * .pi * u2)
        }
    }

    private static func dbToLinear(_ db: Double) -> Double {
        pow(10.0, db / 20.0)
    }

    private static func rmsDb(_ samples: ArraySlice<Float>) -> Double {
        guard !samples.isEmpty else { return -120.0 }
        var sum = 0.0
        for s in samples { sum += Double(s) * Double(s) }
        return 10.0 * log10(max(sum / Double(samples.count), 1e-12))
    }

    private static func rmsDb(_ samples: [Float]) -> Double {
        rmsDb(samples[...])
    }

    private static func peakDb(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return -120.0 }
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        return peak > 1e-6 ? 20.0 * log10(Double(peak)) : -120.0
    }

    private static func makeSyntheticSpeech(
        sampleRate: Double,
        durationSec: Double,
        targetRmsDb: Double,
        f0Hz: Double = 165.0
    ) -> [Float] {
        let count = Int((sampleRate * durationSec).rounded())
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let syllable = 0.55 + 0.45 * sin(2.0 * .pi * 3.7 * t + 0.3)
            let f0 = f0Hz + 18.0 * sin(2.0 * .pi * 0.9 * t)
            let sample = (
                0.55 * sin(2.0 * .pi * f0 * t)
                + 0.30 * sin(2.0 * .pi * 2.0 * f0 * t)
                + 0.18 * sin(2.0 * .pi * 3.0 * f0 * t)
                + 0.12 * sin(2.0 * .pi * 5.0 * f0 * t)
                + 0.08 * sin(2.0 * .pi * 9.0 * f0 * t)
            ) * syllable
            out[i] = Float(sample)
        }
        let currentDb = rmsDb(out)
        let scale = Float(dbToLinear(targetRmsDb - currentDb))
        for i in 0..<count { out[i] *= scale }
        return out
    }

    private static func makeStationaryRoomNoise(
        sampleRate: Double,
        durationSec: Double,
        targetRmsDb: Double,
        seed: UInt64
    ) -> [Float] {
        let count = Int((sampleRate * durationSec).rounded())
        var rng = SplitMix64(seed: seed)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            out[i] = Float(rng.nextGaussian())
        }
        // High-pass above 120 Hz to emulate steady indoor HVAC room tone in the speech band.
        var hpf = HighPassFilterProcessor(cutoffHz: 120.0)
        hpf.prepare(sampleRate: sampleRate, analysis: nil)
        out.withUnsafeMutableBufferPointer { hpf.process($0) }
        let currentDb = rmsDb(out)
        let scale = Float(dbToLinear(targetRmsDb - currentDb))
        for i in 0..<count { out[i] *= scale }
        return out
    }

    private static func writePCM16WAV(
        channels: [[Float]],
        sampleRate: Int,
        to url: URL
    ) throws {
        let chCount = channels.count
        let frameCount = channels[0].count
        let pcmByteCount = frameCount * chCount * 2
        var data = Data()
        func appendASCII(_ s: String) { data.append(contentsOf: s.utf8) }
        func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        appendASCII("RIFF")
        appendU32(UInt32(36 + pcmByteCount))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendU32(16)
        appendU16(1)
        appendU16(UInt16(chCount))
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * chCount * 2))
        appendU16(UInt16(chCount * 2))
        appendU16(16)
        appendASCII("data")
        appendU32(UInt32(pcmByteCount))
        for f in 0..<frameCount {
            for ch in 0..<chCount {
                let s = max(-1.0, min(1.0, channels[ch][f]))
                var sample = Int16((s * 32767.0).rounded()).littleEndian
                withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
            }
        }
        try data.write(to: url)
    }

    private static func readFloatChannels(from url: URL) throws -> (channels: [[Float]], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chCount = Int(file.processingFormat.channelCount)
        let chunkCap: AVAudioFrameCount = 8_192
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkCap))
        var channels = Array(repeating: [Float](), count: chCount)
        while file.framePosition < file.length {
            let remaining = file.length - file.framePosition
            let toRead = AVAudioFrameCount(min(Int64(chunkCap), remaining))
            try file.read(into: buffer, frameCount: toRead)
            let n = Int(buffer.frameLength)
            if n == 0 { break }
            let floatData = try #require(buffer.floatChannelData)
            for ch in 0..<chCount {
                channels[ch].append(contentsOf: UnsafeBufferPointer(start: floatData[ch], count: n))
            }
        }
        return (channels, file.processingFormat.sampleRate)
    }

    // MARK: - 1. Mixed Near-Field & Far-Field Dialogue

    @Test("Case 1: Mixed near/far dialogue equalizes far-field speech without clipping or pause hiss")
    func mixedNearAndFarFieldDialogue() {
        let fs = 16_000.0
        var signal = Self.makeStationaryRoomNoise(sampleRate: fs, durationSec: 8.0, targetRmsDb: -60.0, seed: 101)
        var near = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 2.0, targetRmsDb: -20.0, f0Hz: 150.0)
        // Inject near-field -4 dBFS bursts representing wearer plosives/close speech.
        for offsetSec in [0.5, 1.0, 1.5] {
            let start = Int(offsetSec * fs)
            let burstLen = Int(0.005 * fs)
            for j in 0..<burstLen {
                near[start + j] = Float(Self.dbToLinear(-4.0) * sin(2.0 * .pi * 300.0 * Double(j) / fs))
            }
        }
        let far = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 2.5, targetRmsDb: -42.0, f0Hz: 210.0)

        let nearStart = Int(0.5 * fs)
        for i in 0..<near.count { signal[nearStart + i] += near[i] }
        let farStart = Int(4.0 * fs)
        for i in 0..<far.count { signal[farStart + i] += far[i] }

        var output = signal
        var pipeline = SpeechPlaybackPipeline.speechClarity()
        pipeline.processBuffer(&output, sampleRate: fs)

        let nearOutDb = Self.rmsDb(output[Int(0.6 * fs)..<Int(2.4 * fs)])
        let farOutDb = Self.rmsDb(output[Int(4.1 * fs)..<Int(6.4 * fs)])
        let gapOutDb = Self.rmsDb(output[Int(2.6 * fs)..<Int(3.9 * fs)])
        let fullPeakDb = Self.peakDb(output)

        #expect(output.count == signal.count)
        #expect(farOutDb >= -20.0 && farOutDb <= -14.0)
        #expect(abs(nearOutDb - farOutDb) <= 5.0)
        #expect(fullPeakDb <= -0.9)
        #expect(gapOutDb <= -52.0)
    }

    // MARK: - 2. Extreme Burst Transient & Non-Finite Safety

    @Test("Case 2: 0 dBFS transient burst and NaN/Inf samples stay brickwall-limited and recover rapidly")
    func extremeBurstTransientSafety() {
        let fs = 16_000.0
        var signal = Self.makeStationaryRoomNoise(sampleRate: fs, durationSec: 4.0, targetRmsDb: -60.0, seed: 202)
        let far = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 3.0, targetRmsDb: -42.0)
        let start = Int(0.5 * fs)
        for i in 0..<far.count { signal[start + i] += far[i] }

        // Inject a 0 dBFS 10 ms pulse at t = 2.0 s and non-finite spikes.
        let pulseStart = Int(2.0 * fs)
        let pulseLen = Int(0.010 * fs)
        for j in 0..<pulseLen {
            signal[pulseStart + j] = Float(sin(2.0 * .pi * 1000.0 * Double(j) / fs))
        }
        signal[Int(1.2 * fs)] = .nan
        signal[Int(1.3 * fs)] = .infinity
        signal[Int(1.4 * fs)] = -.infinity

        var output = signal
        var pipeline = SpeechPlaybackPipeline.speechClarity()
        pipeline.processBuffer(&output, sampleRate: fs)

        let allFinite = output.allSatisfy(\.isFinite)
        #expect(allFinite)
        #expect(Self.peakDb(output) <= -0.9)

        let prePulseDb = Self.rmsDb(output[Int(1.5 * fs)..<Int(1.95 * fs)])
        let postRecoveryDb = Self.rmsDb(output[Int(2.16 * fs)..<Int(2.85 * fs)])
        #expect(prePulseDb >= -20.0 && prePulseDb <= -14.0)
        #expect(postRecoveryDb >= -21.0 && postRecoveryDb <= -14.0)
        #expect(abs(prePulseDb - postRecoveryDb) <= 3.5)
    }

    // MARK: - 3. Pure Silence / Stationary HVAC Noise Guard

    @Test("Case 3: Pure stationary HVAC noise (-58 dBFS) stays locked near 0 dB gain")
    func pureSilenceNoiseGuard() {
        let fs = 16_000.0
        let input = Self.makeStationaryRoomNoise(sampleRate: fs, durationSec: 4.0, targetRmsDb: -58.0, seed: 303)
        let analysis = AudioSignalAnalyzer.analyze(samples: input, sampleRate: fs)
        #expect(analysis.isEffectivelySilent)

        var output = input
        var pipeline = SpeechPlaybackPipeline.speechClarity()
        pipeline.processBuffer(&output, sampleRate: fs)

        let deltaDb = Self.rmsDb(output) - Self.rmsDb(input)
        #expect(deltaDb <= 1.5)
    }

    // MARK: - 4. Noisy Cafe Environment Noise-Ceiling Cap

    @Test("Case 4: Noisy cafe (-38 dBFS floor + -30 dBFS speech) enforces -34 dBFS noise ceiling")
    func noisyEnvironmentCeilingCap() {
        let fs = 16_000.0
        var signal = Self.makeStationaryRoomNoise(sampleRate: fs, durationSec: 5.0, targetRmsDb: -38.0, seed: 404)
        let speech = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 2.0, targetRmsDb: -30.0)
        let speechStart = Int(1.5 * fs)
        for i in 0..<speech.count { signal[speechStart + i] += speech[i] }

        var output = signal
        var pipeline = SpeechPlaybackPipeline.speechClarity()
        pipeline.processBuffer(&output, sampleRate: fs)

        let noiseOnlyOutDb = Self.rmsDb(output[Int(0.2 * fs)..<Int(1.3 * fs)])
        let speechInDb = Self.rmsDb(signal[Int(1.7 * fs)..<Int(3.4 * fs)])
        let speechOutDb = Self.rmsDb(output[Int(1.7 * fs)..<Int(3.4 * fs)])

        #expect(noiseOnlyOutDb <= -34.0)
        #expect(speechOutDb > speechInDb + 1.0)
        #expect(speechOutDb <= -22.0) // Gain narrowed automatically rather than blasting cafe floor
    }

    // MARK: - 5. Already-Loud Normal Speech Transparency

    @Test("Case 5: Standard -16 dBFS speech stays natural inside [-18, -15] dBFS without squashing")
    func normalLoudSpeechTransparency() {
        let fs = 16_000.0
        var signal = Self.makeStationaryRoomNoise(sampleRate: fs, durationSec: 4.0, targetRmsDb: -60.0, seed: 505)
        let speech = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 3.0, targetRmsDb: -16.0)
        let start = Int(0.5 * fs)
        for i in 0..<speech.count { signal[start + i] += speech[i] }

        var output = signal
        var pipeline = SpeechPlaybackPipeline.speechClarity()
        pipeline.processBuffer(&output, sampleRate: fs)

        let speechOutDb = Self.rmsDb(output[Int(0.6 * fs)..<Int(3.4 * fs)])
        #expect(speechOutDb >= -18.0 && speechOutDb <= -15.0)
        #expect(Self.peakDb(output) <= -0.9)
    }

    // MARK: - 6. Ultra-Short 1.2s Clip & Exact Zero-Latency Impulse Alignment

    @Test("Case 6: 1.2s far-field clip reaches target loudness in first 150ms with exact sample count and zero latency shift")
    func shortUtteranceAndZeroLatencyAlignment() {
        let fs = 16_000.0
        var signal = Self.makeStationaryRoomNoise(sampleRate: fs, durationSec: 1.2, targetRmsDb: -60.0, seed: 606)
        let speech = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 1.1, targetRmsDb: -40.0)
        for i in 0..<speech.count { signal[i] += speech[i] }

        var output = signal
        var pipeline = SpeechPlaybackPipeline.speechClarity()
        pipeline.processBuffer(&output, sampleRate: fs)

        let first150msDb = Self.rmsDb(output[0..<Int(0.15 * fs)])
        #expect(output.count == signal.count)
        #expect(first150msDb >= -22.0 && first150msDb <= -14.0)

        // Exact zero-latency impulse conservation across LookaheadPeakLimiterProcessor inside pipeline.
        let impulseIndex = 512
        var impulseSignal = [Float](repeating: 0, count: 2_048)
        impulseSignal[impulseIndex] = 0.95
        var limiterOnly = SpeechPlaybackPipeline(stages: [
            LookaheadPeakLimiterProcessor(ceilingDb: -1.0, lookaheadMs: 4.0)
        ])
        limiterOnly.processBuffer(&impulseSignal, sampleRate: fs)
        #expect(impulseSignal.count == 2_048)
        let peakIndex = impulseSignal.indices.max(by: { abs(impulseSignal[$0]) < abs(impulseSignal[$1]) })
        #expect(peakIndex == impulseIndex)

        // Ultra-short clip shorter than lookahead window (17 frames < 64 lookahead frames) preserves exact length & alignment.
        var tiny = [Float](repeating: 0, count: 17)
        tiny[5] = 0.95
        limiterOnly.processBuffer(&tiny, sampleRate: fs)
        #expect(tiny.count == 17)
        let tinyPeakIndex = tiny.indices.max(by: { abs(tiny[$0]) < abs(tiny[$1]) })
        #expect(tinyPeakIndex == 5)
    }

    // MARK: - 7. 40 Hz Sleeve-Friction Suppression Without Bass Pumping

    @Test("Case 7: 40 Hz sleeve rumble is attenuated >= 14 dB and prevents bass pumping on mid-band speech")
    func lowFrequencyRumbleSuppression() {
        let fs = 16_000.0
        let count = Int(2.0 * fs)
        var rumble = [Float](repeating: 0, count: count)
        let rumbleAmp = Float(Self.dbToLinear(-6.0))
        for i in 0..<count {
            rumble[i] = rumbleAmp * Float(sin(2.0 * .pi * 40.0 * Double(i) / fs))
        }
        let inSteadyDb = Self.rmsDb(rumble[Int(0.15 * fs)..<count])

        var filtered = rumble
        var hpf = HighPassFilterProcessor(cutoffHz: 90.0)
        hpf.prepare(sampleRate: fs, analysis: nil)
        filtered.withUnsafeMutableBufferPointer { hpf.process($0) }
        let outSteadyDb = Self.rmsDb(filtered[Int(0.15 * fs)..<count])
        let attenuationDb = inSteadyDb - outSteadyDb
        #expect(attenuationDb >= 14.0)

        // Mix -18 dBFS 40 Hz sleeve thump bursts (+18 dB above speech) with -36 dBFS mid-band speech; verify HPF prevents pumping.
        let speech = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 2.0, targetRmsDb: -36.0, f0Hz: 300.0)
        let thumpAmp = Float(Self.dbToLinear(-18.0))
        var mixed = Self.makeStationaryRoomNoise(sampleRate: fs, durationSec: 2.0, targetRmsDb: -60.0, seed: 707)
        for i in 0..<count {
            mixed[i] += speech[i]
            if i >= Int(0.8 * fs) && i < Int(1.4 * fs) {
                mixed[i] += thumpAmp * Float(sin(2.0 * .pi * 40.0 * Double(i) / fs))
            }
        }

        var withHPF = mixed
        var fullPipeline = SpeechPlaybackPipeline.speechClarity()
        fullPipeline.processBuffer(&withHPF, sampleRate: fs)

        var withoutHPF = mixed
        var noHPFPipeline = SpeechPlaybackPipeline(stages: [
            AdaptiveSpeechLevelerProcessor(),
            VocalCompressorProcessor(),
            LookaheadPeakLimiterProcessor(),
        ])
        noHPFPipeline.processBuffer(&withoutHPF, sampleRate: fs)

        // Isolate mid-band (>150 Hz) during the 40 Hz thump window to compare speech clarity directly.
        func midBandRmsDb(_ samples: [Float]) -> Double {
            var copy = samples
            var measureHPF = HighPassFilterProcessor(cutoffHz: 150.0)
            measureHPF.prepare(sampleRate: fs, analysis: nil)
            copy.withUnsafeMutableBufferPointer { measureHPF.process($0) }
            return Self.rmsDb(copy[Int(0.9 * fs)..<Int(1.35 * fs)])
        }

        let midWithHPF = midBandRmsDb(withHPF)
        let midWithoutHPF = midBandRmsDb(withoutHPF)
        #expect(midWithHPF > midWithoutHPF + 5.0)
        #expect(midWithHPF >= -22.0)
    }

    // MARK: - 8. Multi-Sample-Rate, Stereo Link, Streaming Consistency, Passthrough & Internal Override

    @Test("Case 8a: 16 kHz / 44.1 kHz / 48 kHz produce consistent loudness within 1 dB", arguments: [16_000.0, 44_100.0, 48_000.0])
    func multiSampleRateConsistency(sampleRate: Double) {
        var signal = Self.makeStationaryRoomNoise(sampleRate: sampleRate, durationSec: 3.0, targetRmsDb: -60.0, seed: 808)
        let far = Self.makeSyntheticSpeech(sampleRate: sampleRate, durationSec: 2.0, targetRmsDb: -42.0)
        let start = Int(0.5 * sampleRate)
        for i in 0..<far.count { signal[start + i] += far[i] }

        var output = signal
        var pipeline = SpeechPlaybackPipeline.speechClarity()
        pipeline.processBuffer(&output, sampleRate: sampleRate)

        let farOutDb = Self.rmsDb(output[Int(0.7 * sampleRate)..<Int(2.3 * sampleRate)])
        #expect(output.count == signal.count)
        #expect(farOutDb >= -19.5 && farOutDb <= -15.0)
        #expect(Self.peakDb(output) <= -0.9)
    }

    @Test("Case 8b: Stereo linked dynamics preserve L/R stereo image without pan drift")
    func stereoLinkedDynamicsPreserveImage() {
        let fs = 48_000.0
        let leftBase = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 2.0, targetRmsDb: -34.0, f0Hz: 180.0)
        // Right channel is exactly -6.0 dB quieter than Left (0.5x amplitude).
        let rightBase = leftBase.map { $0 * 0.5 }
        let inputRatioDb = Self.rmsDb(leftBase) - Self.rmsDb(rightBase)

        var stereo = [leftBase, rightBase]
        var pipeline = SpeechPlaybackPipeline.speechClarity()
        pipeline.processMultiChannelBuffer(&stereo, sampleRate: fs)

        let leftOutDb = Self.rmsDb(stereo[0][Int(0.2 * fs)..<Int(1.8 * fs)])
        let rightOutDb = Self.rmsDb(stereo[1][Int(0.2 * fs)..<Int(1.8 * fs)])
        let outputRatioDb = leftOutDb - rightOutDb

        #expect(stereo[0].count == leftBase.count)
        #expect(stereo[1].count == rightBase.count)
        #expect(abs(outputRatioDb - inputRatioDb) < 0.25)
        #expect(leftOutDb >= -19.0 && leftOutDb <= -13.0)
    }

    @Test("Case 8c: Streaming arbitrary odd chunk sizes matches full-buffer processing bit-for-bit")
    func streamingMatchesFullBufferBitForBit() {
        let fs = 16_000.0
        var input = Self.makeStationaryRoomNoise(sampleRate: fs, durationSec: 2.5, targetRmsDb: -60.0, seed: 809)
        let far = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 1.5, targetRmsDb: -40.0)
        for i in 0..<far.count { input[Int(0.4 * fs) + i] += far[i] }

        let analysis = AudioSignalAnalyzer.analyze(samples: input, sampleRate: fs)
        var fullOutput = input
        var pipeline = SpeechPlaybackPipeline.speechClarity()
        pipeline.processBuffer(&fullOutput, sampleRate: fs, analysis: analysis)

        var session = pipeline.makeStreamingSession(sampleRate: fs, channelCount: 1, analysis: analysis)
        var streamed: [Float] = []
        streamed.reserveCapacity(input.count)
        let chunkSizes = [17, 257, 1023, 333, 4096]
        var offset = 0
        var step = 0
        while offset < input.count {
            let len = min(chunkSizes[step % chunkSizes.count], input.count - offset)
            let chunk = Array(input[offset..<(offset + len)])
            streamed.append(contentsOf: session.processChunk(chunk))
            offset += len
            step += 1
        }
        streamed.append(contentsOf: session.flush())

        #expect(streamed.count == fullOutput.count)
        var maxDiff: Float = 0
        for i in 0..<streamed.count {
            maxDiff = max(maxDiff, abs(streamed[i] - fullOutput[i]))
        }
        #expect(maxDiff < 1e-6)
    }

    @Test("Case 8d: Passthrough preset is strictly bit-identical and internal A/B overrides work")
    func passthroughAndInternalOverrideSwitch() {
        let input: [Float] = [0.0, 0.002, -0.005, 0.123456, -0.876543, 0.01]
        var output = input
        var passthrough = SpeechPlaybackPipeline.passthrough
        passthrough.processBuffer(&output, sampleRate: 16_000)
        #expect(output == input)

        let suiteName = "com.momoagent.tests.dsp.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(SpeechPlaybackPipeline.isEnhancementEnabled(environment: [:], defaults: defaults) == true)
        #expect(SpeechPlaybackPipeline.isEnhancementEnabled(environment: ["MOMO_PLAYBACK_ENHANCEMENT": "off"], defaults: defaults) == false)
        #expect(SpeechPlaybackPipeline.isEnhancementEnabled(environment: ["MOMO_PLAYBACK_ENHANCEMENT": "0"], defaults: defaults) == false)
        #expect(SpeechPlaybackPipeline.isEnhancementEnabled(environment: ["MOMO_PLAYBACK_ENHANCEMENT": "false"], defaults: defaults) == false)

        defaults.set(false, forKey: SpeechPlaybackPipeline.userDefaultsOverrideKey)
        #expect(SpeechPlaybackPipeline.isEnhancementEnabled(environment: [:], defaults: defaults) == false)
        #expect(SpeechPlaybackPipeline.isEnhancementEnabled(environment: ["MOMO_PLAYBACK_ENHANCEMENT": "on"], defaults: defaults) == true)
    }

    // MARK: - 9. EnhancedPlaybackAudioRenderer (WAV from file, WAV from Data, Streaming CAF & Cancellation)

    @Test("Renderer renders WAV from file/data and streaming CAF with exact frame count and zero temp leaks")
    func rendererFileDataAndStreamingCAF() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoMoAudioDSPTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fs = 16_000.0
        var signal = Self.makeStationaryRoomNoise(sampleRate: fs, durationSec: 2.0, targetRmsDb: -60.0, seed: 909)
        let far = Self.makeSyntheticSpeech(sampleRate: fs, durationSec: 1.4, targetRmsDb: -42.0)
        for i in 0..<far.count { signal[Int(0.3 * fs) + i] += far[i] }

        let wavURL = tmpDir.appendingPathComponent("quiet.wav")
        try Self.writePCM16WAV(channels: [signal], sampleRate: Int(fs), to: wavURL)
        let originalBytes = try Data(contentsOf: wavURL)

        // 1. renderEnhancedWAV(fromFile:)
        let enhancedWAV = try EnhancedPlaybackAudioRenderer.renderEnhancedWAV(
            fromFile: wavURL,
            pipeline: .speechClarity()
        )
        let renderedFileURL = tmpDir.appendingPathComponent("enhanced.wav")
        try enhancedWAV.write(to: renderedFileURL)
        let (decodedFromFile, rate1) = try Self.readFloatChannels(from: renderedFileURL)
        #expect(rate1 == fs)
        #expect(decodedFromFile[0].count == signal.count)
        let enhancedDb = Self.rmsDb(decodedFromFile[0][Int(0.45 * fs)..<Int(1.55 * fs)])
        #expect(enhancedDb >= -20.0 && enhancedDb <= -14.0)
        // Original file on disk must remain byte-for-byte untouched.
        #expect(try Data(contentsOf: wavURL) == originalBytes)

        // 2. renderEnhancedWAV(fromData:) including compressed M4A/AAC input & zero temp file leaks
        let m4aURL = tmpDir.appendingPathComponent("quiet.m4a")
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: fs,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 24_000,
        ]
        do {
            let srcFile = try AVAudioFile(forReading: wavURL, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buf = try #require(AVAudioPCMBuffer(pcmFormat: srcFile.processingFormat, frameCapacity: AVAudioFrameCount(srcFile.length)))
            try srcFile.read(into: buf)
            let m4aFile = try AVAudioFile(forWriting: m4aURL, settings: aacSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try m4aFile.write(from: buf)
        }
        let m4aBytes = try Data(contentsOf: m4aURL)
        let beforeTempCount = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("MoMoDSP-clip-") }.count) ?? 0
        let enhancedFromM4A = try EnhancedPlaybackAudioRenderer.renderEnhancedWAV(
            fromData: m4aBytes,
            pipeline: .speechClarity()
        )
        let afterTempCount = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("MoMoDSP-clip-") }.count) ?? 0
        #expect(beforeTempCount == afterTempCount)
        let m4aOutURL = tmpDir.appendingPathComponent("enhanced-from-m4a.wav")
        try enhancedFromM4A.write(to: m4aOutURL)
        let (decodedFromM4A, _) = try Self.readFloatChannels(from: m4aOutURL)
        let m4aOutDb = Self.rmsDb(decodedFromM4A[0][Int(0.45 * fs)..<min(decodedFromM4A[0].count, Int(1.55 * fs))])
        #expect(m4aOutDb >= -20.0 && m4aOutDb <= -14.0)

        // 3. renderEnhancedCAF(fromFile:to:) streaming O(1) memory + frame slice
        let cafURL = tmpDir.appendingPathComponent("enhanced.caf")
        try EnhancedPlaybackAudioRenderer.renderEnhancedCAF(
            fromFile: wavURL,
            to: cafURL,
            startFrame: Int64(0.3 * fs),
            endFrame: Int64(1.7 * fs),
            pipeline: .speechClarity()
        )
        let (decodedCAF, rateCAF) = try Self.readFloatChannels(from: cafURL)
        #expect(rateCAF == fs)
        #expect(decodedCAF[0].count == Int(1.4 * fs))
        let cafDb = Self.rmsDb(decodedCAF[0][Int(0.1 * fs)..<Int(1.3 * fs)])
        #expect(cafDb >= -20.0, "cafDb=\(cafDb)")
        #expect(cafDb <= -14.0, "cafDb=\(cafDb)")

        // 4. Cancellation during CAF rendering removes partial output file
        let cancelledCAFURL = tmpDir.appendingPathComponent("cancelled.caf")
        var checks = 0
        #expect(throws: CancellationError.self) {
            try EnhancedPlaybackAudioRenderer.renderEnhancedCAF(
                fromFile: wavURL,
                to: cancelledCAFURL,
                pipeline: .speechClarity(),
                cancellationCheck: {
                    checks += 1
                    if checks >= 3 { throw CancellationError() }
                }
            )
        }
        #expect(!FileManager.default.fileExists(atPath: cancelledCAFURL.path))
    }
}
