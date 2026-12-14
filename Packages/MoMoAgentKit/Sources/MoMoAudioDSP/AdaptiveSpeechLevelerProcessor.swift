import Foundation

/// Noise-floor-aware adaptive speech leveler with soft SNR gating and ceiling protection.
/// Lifts far-field speech (-45..-32 dBFS) toward conversational loudness (-16.5 dBFS) while keeping silent pauses
/// quiet and automatically narrowing boost in noisy environments.
public struct AdaptiveSpeechLevelerProcessor: AudioSignalProcessor, Sendable, Equatable {
    public let identifier = "adaptive_speech_leveler"
    public var latencyFrames: Int { 0 }

    public let targetSpeechRmsDb: Float
    public let maxUpwardGainDb: Float
    public let maxDownwardGainDb: Float
    public let maxNoiseFloorOutputDb: Float
    public let gateSnrKneeLowDb: Float
    public let gateSnrKneeHighDb: Float

    private var sampleRate: Double = 16_000
    private var controlInterval: Int = 32
    private var analysis: AudioSignalAnalysis?
    private var isEffectivelySilent: Bool = false

    // Envelope & tracker states (Double precision for long-stream stability)
    private var noiseFloorDb: Double = -60.0
    private var speechPower: Double = 1e-4
    private var gatePower: Double = 1e-6
    private var gateOpen: Double = 0.0
    private var appliedGainDb: Double = 0.0
    private var holdRemainingSec: Double = 0.0
    private var silenceDurationSec: Double = 0.0
    private var turnLockRemainingSec: Double = 0.0
    private var highLevelDurationSec: Double = 0.0

    // Persistent sub-block cadence for bit-exact chunk-size invariance across streaming & full-buffer modes
    private var windowEnergySum: Double = 0.0
    private var windowSampleCount: Int = 0
    private var currentLinearGain: Double = 1.0
    private var linearGainStep: Double = 0.0

    public init(
        targetSpeechRmsDb: Float = -16.5,
        maxUpwardGainDb: Float = 26.0,
        maxDownwardGainDb: Float = -12.0,
        maxNoiseFloorOutputDb: Float = -34.0,
        gateSnrKneeLowDb: Float = 3.0,
        gateSnrKneeHighDb: Float = 9.0
    ) {
        self.targetSpeechRmsDb = targetSpeechRmsDb
        self.maxUpwardGainDb = max(0, maxUpwardGainDb)
        self.maxDownwardGainDb = min(0, maxDownwardGainDb)
        self.maxNoiseFloorOutputDb = maxNoiseFloorOutputDb
        self.gateSnrKneeLowDb = gateSnrKneeLowDb
        self.gateSnrKneeHighDb = max(gateSnrKneeLowDb + 0.5, gateSnrKneeHighDb)
    }

    public init(configuration: SpeechPlaybackPipeline.Configuration) {
        self.init(
            targetSpeechRmsDb: configuration.targetSpeechRmsDb,
            maxUpwardGainDb: configuration.maxUpwardGainDb,
            maxNoiseFloorOutputDb: configuration.maxNoiseFloorOutputDb,
            gateSnrKneeLowDb: configuration.gateSnrKneeLowDb,
            gateSnrKneeHighDb: configuration.gateSnrKneeHighDb
        )
    }

    public mutating func prepare(sampleRate: Double, analysis: AudioSignalAnalysis?) {
        let validRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : 16_000
        self.sampleRate = validRate
        self.controlInterval = max(1, Int((validRate * 0.002).rounded()))
        self.analysis = analysis
        reset()
    }

    public mutating func reset() {
        let targetDb = Double(targetSpeechRmsDb)
        let nf = Double(analysis?.noiseFloorDb ?? -60.0)
        self.noiseFloorDb = min(-35.0, max(-75.0, nf))
        self.isEffectivelySilent = analysis?.isEffectivelySilent ?? false

        let initialLevelDb: Double
        if let analysis {
            if Double(analysis.initialSpeechDb) >= self.noiseFloorDb + 4.0 {
                initialLevelDb = Double(analysis.initialSpeechDb)
            } else if Double(analysis.speechLevelDb) >= self.noiseFloorDb + 4.0 {
                initialLevelDb = Double(analysis.speechLevelDb)
            } else {
                initialLevelDb = targetDb
            }
        } else {
            initialLevelDb = targetDb
        }

        self.speechPower = pow(10.0, initialLevelDb / 10.0)
        let hasLeading = (analysis?.hasLeadingSpeech ?? false) && !isEffectivelySilent
        self.gatePower = hasLeading ? self.speechPower : pow(10.0, self.noiseFloorDb / 10.0)

        let ceilingCap = max(0.0, Double(maxNoiseFloorOutputDb) - self.noiseFloorDb)
        let effectiveMax = isEffectivelySilent ? 0.0 : min(Double(maxUpwardGainDb), ceilingCap)
        if hasLeading {
            self.gateOpen = 1.0
            self.appliedGainDb = min(effectiveMax, max(Double(maxDownwardGainDb), targetDb - initialLevelDb))
        } else {
            self.gateOpen = 0.0
            self.appliedGainDb = 0.0
        }

        self.holdRemainingSec = 0.0
        self.silenceDurationSec = 0.0
        self.turnLockRemainingSec = 0.0
        self.highLevelDurationSec = 0.0
        self.windowEnergySum = 0.0
        self.windowSampleCount = 0
        self.currentLinearGain = pow(10.0, self.appliedGainDb / 20.0)
        self.linearGainStep = 0.0
    }

    public mutating func process(_ samples: UnsafeMutableBufferPointer<Float>) {
        processMultiChannel([samples])
    }

    public mutating func processMultiChannel(_ channels: [UnsafeMutableBufferPointer<Float>]) {
        guard let first = channels.first, !first.isEmpty else { return }
        let frameCount = first.count
        let channelCount = channels.count
        let invChannels = 1.0 / Double(channelCount)

        for i in 0..<frameCount {
            var linkedSq = 0.0
            for ch in 0..<channelCount {
                let raw = channels[ch][i]
                let s = raw.isFinite ? Double(raw) : 0.0
                linkedSq += s * s
            }
            linkedSq *= invChannels

            let g = Float(currentLinearGain)
            for ch in 0..<channelCount {
                let raw = channels[ch][i]
                channels[ch][i] = raw.isFinite ? raw * g : 0
            }
            currentLinearGain += linearGainStep

            windowEnergySum += linkedSq
            windowSampleCount += 1
            if windowSampleCount == controlInterval {
                let msq = windowEnergySum / Double(controlInterval)
                let dt = Double(controlInterval) / sampleRate
                updateControl(meanSquare: msq, dt: dt)
                windowEnergySum = 0.0
                windowSampleCount = 0
            }
        }
    }

    private mutating func updateControl(meanSquare: Double, dt: Double) {
        let blockPower = max(meanSquare, 1e-12)
        let blockDb = 10.0 * log10(blockPower)

        // 1. Short-term gate detector (fast onset 6 ms, clean pause release 25 ms).
        let gateTau = blockPower > gatePower ? 0.006 : 0.025
        let gateCoeff = 1.0 - exp(-dt / gateTau)
        gatePower += gateCoeff * (blockPower - gatePower)
        let gateDb = 10.0 * log10(max(gatePower, 1e-12))

        // 2. Real-time asymmetric noise-floor tracker (ignore digital zeros below -85 dBFS;
        //    only drift upward when gate is quiet so inter-syllable troughs never inflate noise floor).
        if blockDb > -85.0 {
            if gateDb < noiseFloorDb {
                let fallCoeff = 1.0 - exp(-dt / 0.35)
                noiseFloorDb += fallCoeff * (gateDb - noiseFloorDb)
            } else if gateOpen < 0.25 && gateDb < noiseFloorDb + 10.0 {
                noiseFloorDb = min(gateDb, noiseFloorDb + 1.2 * dt)
            }
            noiseFloorDb = min(-35.0, max(-75.0, noiseFloorDb))
        }

        // 3. Smoothstep SNR soft gate over [floor + kneeLow, floor + kneeHigh].
        let snrDb = gateDb - noiseFloorDb
        let kneeLow = Double(gateSnrKneeLowDb)
        let kneeHigh = Double(gateSnrKneeHighDb)
        let norm = min(1.0, max(0.0, (snrDb - kneeLow) / max(0.5, kneeHigh - kneeLow)))
        let rawGate = norm * norm * (3.0 - 2.0 * norm)

        if rawGate >= gateOpen {
            let openCoeff = 1.0 - exp(-dt / 0.005)
            gateOpen += openCoeff * (rawGate - gateOpen)
            if rawGate > 0.5 {
                holdRemainingSec = 0.065
            }
        } else if holdRemainingSec > 0.0 {
            holdRemainingSec = max(0.0, holdRemainingSec - dt)
        } else {
            let closeCoeff = 1.0 - exp(-dt / 0.030)
            gateOpen += closeCoeff * (rawGate - gateOpen)
        }

        // Track pauses >= 120 ms so a new speaker turn locks rapidly to the new speaker's level.
        if gateOpen < 0.25 {
            silenceDurationSec += dt
        } else if gateOpen >= 0.5 {
            if silenceDurationSec >= 0.12 {
                turnLockRemainingSec = 0.16
            }
            silenceDurationSec = 0.0
        }

        // 4. Unbiased power-domain speech RMS tracker with <35 ms transient-spike immunity.
        let currentSpeechDb = 10.0 * log10(max(speechPower, 1e-12))
        if gateOpen > 0.55 && snrDb >= kneeHigh * 0.65 {
            let isExtremeSpike = blockDb > currentSpeechDb + 12.0
            if isExtremeSpike {
                highLevelDurationSec += dt
            } else {
                highLevelDurationSec = 0.0
            }
            if !isExtremeSpike || highLevelDurationSec >= 0.035 {
                let speechTau: Double
                if highLevelDurationSec >= 0.035 {
                    speechTau = 0.030
                } else if turnLockRemainingSec > 0.0 {
                    speechTau = 0.035
                } else {
                    speechTau = 0.200
                }
                let speechCoeff = 1.0 - exp(-dt / speechTau)
                speechPower += speechCoeff * (blockPower - speechPower)
            }
            turnLockRemainingSec = max(0.0, turnLockRemainingSec - dt)
        } else {
            highLevelDurationSec = 0.0
        }

        // 5. Compute noise-ceiling-bounded gain and smooth toward target.
        let updatedSpeechDb = 10.0 * log10(max(speechPower, 1e-12))
        let targetDb = Double(targetSpeechRmsDb)
        let ceilingCap = max(0.0, Double(maxNoiseFloorOutputDb) - noiseFloorDb)
        let effectiveMax = isEffectivelySilent ? 0.0 : min(Double(maxUpwardGainDb), ceilingCap)
        let rawSpeechGainDb = min(effectiveMax, max(Double(maxDownwardGainDb), targetDb - updatedSpeechDb))
        var desiredGainDb = rawSpeechGainDb * gateOpen

        // Fast backoff if sustained loud near-field speech enters while boosted.
        if highLevelDurationSec >= 0.035 {
            let safetyGainDb = max(Double(maxDownwardGainDb), (targetDb + 4.0) - gateDb)
            desiredGainDb = min(desiredGainDb, safetyGainDb)
        }

        let gainTau: Double
        if desiredGainDb < appliedGainDb {
            gainTau = highLevelDurationSec >= 0.035 ? 0.015 : 0.030
        } else {
            gainTau = turnLockRemainingSec > 0.0 ? 0.025 : 0.060
        }
        let gainCoeff = 1.0 - exp(-dt / gainTau)
        appliedGainDb += gainCoeff * (desiredGainDb - appliedGainDb)

        let nextLinearGain = pow(10.0, appliedGainDb / 20.0)
        linearGainStep = (nextLinearGain - currentLinearGain) / Double(controlInterval)
    }
}
