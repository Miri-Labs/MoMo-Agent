import CoreML
import Foundation

/// CoreML runner for `MIT/ast-finetuned-audioset-10-10-0.4593` (Audio Spectrogram Transformer, 527 AudioSet classes).
///
/// Runs directly on in-memory 16 kHz mono Float32 PCM (zero disk WAV I/O), slides 10.24s windows
/// with 50% overlap (5.12s hop), pads any trailing tail >= 0.5s (or short clips < 10.24s) so tail
/// events are never silently dropped, and automatically recovers from ANE/GPU non-finite outputs.
public final class AudioSetASTRunner: @unchecked Sendable {
    public struct Config: Codable, Sendable {
        public let model: String
        public let quantize: String?
        public let recommendedComputeUnits: String?
        public let sampleRate: Int
        public let numMelBins: Int
        public let maxFrames: Int
        public let normMean: Float
        public let normStd: Float
        public let numLabels: Int
        public let melFilterbankFile: String
        public let windowFile: String
        public let labelsFile: String
    }

    public static let defaultHopSeconds: Double = 5.12
    public static let minTailSeconds: Double = 0.50

    public let bundleDirectory: URL
    public let labels: [String]
    public let frontend: AudioSetMelFrontend

    private let modelURL: URL
    private let lock = NSLock()
    private var model: MLModel
    private var computeUnits: MLComputeUnits

    public init(bundleDirectory: URL, computeUnits: MLComputeUnits? = nil) throws {
        self.bundleDirectory = bundleDirectory
        let cfgURL = bundleDirectory.appendingPathComponent("ast_config.json")
        guard FileManager.default.fileExists(atPath: cfgURL.path) else {
            throw SpeechEngineError.invalidBundle("Missing ast_config.json in \(bundleDirectory.path)")
        }
        let cfgData = try Data(contentsOf: cfgURL)
        let cfg = try JSONDecoder().decode(Config.self, from: cfgData)

        let labelsURL = bundleDirectory.appendingPathComponent(cfg.labelsFile)
        let labelsData = try Data(contentsOf: labelsURL)
        let decodedLabels = try JSONDecoder().decode([String].self, from: labelsData)
        guard decodedLabels.count == cfg.numLabels, cfg.numLabels == 527 else {
            throw SpeechEngineError.invalidBundle("AudioSet labels count mismatch: \(decodedLabels.count)")
        }
        self.labels = decodedLabels

        self.frontend = try AudioSetMelFrontend(
            melFilterbankURL: bundleDirectory.appendingPathComponent(cfg.melFilterbankFile),
            windowURL: bundleDirectory.appendingPathComponent(cfg.windowFile),
            normMean: cfg.normMean,
            normStd: cfg.normStd
        )

        let mlcURL = bundleDirectory.appendingPathComponent("AudioSetAST.mlmodelc")
        guard FileManager.default.fileExists(atPath: mlcURL.path) else {
            throw SpeechEngineError.invalidBundle("Missing AudioSetAST.mlmodelc in \(bundleDirectory.path)")
        }
        self.modelURL = mlcURL
        // Prefer Metal GPU (`cpuAndGPU`) by default: avoids ANE compiler stalls on 1214x1214 ViT attention
        // and prevents ANE contention with MOSS ASR while keeping 10.24s window latency ~100 ms.
        let resolvedUnits: MLComputeUnits
        if let explicit = computeUnits {
            resolvedUnits = explicit
        } else {
            switch cfg.recommendedComputeUnits?.uppercased() {
            case "ALL":
                resolvedUnits = .all
            case "CPU_AND_NE":
                resolvedUnits = .cpuAndNeuralEngine
            case "CPU_ONLY":
                resolvedUnits = .cpuOnly
            default:
                resolvedUnits = .cpuAndGPU
            }
        }
        self.computeUnits = resolvedUnits
        let mlCfg = MLModelConfiguration()
        mlCfg.computeUnits = resolvedUnits
        self.model = try MLModel(contentsOf: mlcURL, configuration: mlCfg)
    }

    /// Runs sliding-window AST inference on 16 kHz mono Float32 PCM in memory.
    public func analyze(
        samples: [Float],
        hopSeconds: Double = AudioSetASTRunner.defaultHopSeconds,
        minConfidence: Double = 0.08
    ) throws -> (windows: [AcousticWindowObservation], elapsedMs: Double) {
        guard !samples.isEmpty else { return ([], 0.0) }
        let t0 = CFAbsoluteTimeGetCurrent()

        let sr = AudioSetMelFrontend.sampleRate
        let winSamples = AudioSetMelFrontend.windowSamples
        let hopSamples = max(sr, Int((hopSeconds * Double(sr)).rounded()))
        let minTailSamples = Int((Self.minTailSeconds * Double(sr)).rounded())

        // Build sliding window start offsets, ensuring short clips AND trailing tails are always covered.
        var starts: [Int] = []
        if samples.count <= winSamples {
            starts.append(0)
        } else {
            var pos = 0
            while pos + winSamples <= samples.count {
                starts.append(pos)
                pos += hopSamples
            }
            let coveredEnd = (starts.last ?? 0) + winSamples
            if samples.count - coveredEnd >= minTailSamples {
                // Anchor final window to cover the trailing tail without duplicating an almost-identical span.
                starts.append(max(0, samples.count - winSamples))
            }
        }

        lock.lock()
        defer { lock.unlock() }

        let inputArray = try MLMultiArray(
            shape: [1, NSNumber(value: AudioSetMelFrontend.maxFrames), NSNumber(value: AudioSetMelFrontend.numMels)],
            dataType: .float32
        )
        let inPtr = inputArray.dataPointer.bindMemory(
            to: Float.self,
            capacity: AudioSetMelFrontend.maxFrames * AudioSetMelFrontend.numMels
        )
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "fbank": MLFeatureValue(multiArray: inputArray),
        ])

        var observations: [AcousticWindowObservation] = []
        observations.reserveCapacity(starts.count)

        for startIdx in starts {
            let endIdx = min(samples.count, startIdx + winSamples)
            let fbank = frontend.extractWindow(samples[startIdx..<endIdx])
            fbank.withUnsafeBufferPointer { src in
                inPtr.update(from: src.baseAddress!, count: fbank.count)
            }

            let probs = try predictProbabilitiesLocked(provider: provider)
            var scored: [(label: String, confidence: Double)] = []
            scored.reserveCapacity(16)
            for idx in 0..<min(probs.count, labels.count) {
                let p = Double(probs[idx])
                if p.isFinite && p >= minConfidence {
                    scored.append((label: labels[idx], confidence: p))
                }
            }
            scored.sort { $0.confidence > $1.confidence }
            if scored.count > 16 {
                scored = Array(scored.prefix(16))
            }
            observations.append(AcousticWindowObservation(
                startSec: Double(startIdx) / Double(sr),
                durationSec: Double(endIdx - startIdx) / Double(sr),
                scores: scored
            ))
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return (observations, elapsedMs)
    }

    private func predictProbabilitiesLocked(provider: MLFeatureProvider) throws -> [Float] {
        func run(_ mlModel: MLModel) throws -> [Float]? {
            try autoreleasepool {
                let out = try mlModel.prediction(from: provider)
                guard let arr = out.featureValue(for: "probs")?.multiArrayValue else {
                    throw SpeechEngineError.inferenceFailed("AudioSetAST missing 'probs' output")
                }
                let count = arr.count
                var values = [Float](repeating: 0, count: count)
                if arr.dataType == .float32 {
                    let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: count)
                    for i in 0..<count {
                        let v = ptr[i]
                        if !v.isFinite { return nil }
                        values[i] = v
                    }
                } else {
                    for i in 0..<count {
                        let v = arr[i].floatValue
                        if !v.isFinite { return nil }
                        values[i] = v
                    }
                }
                return values
            }
        }

        if let values = try run(model) {
            return values
        }
        // Self-heal from ANE/GPU non-finite outputs by downshifting to CPU+GPU then CPU-only.
        for fallbackUnits in [MLComputeUnits.cpuAndGPU, MLComputeUnits.cpuOnly] where fallbackUnits != computeUnits {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = fallbackUnits
            let fallbackModel = try MLModel(contentsOf: modelURL, configuration: cfg)
            if let values = try run(fallbackModel) {
                self.model = fallbackModel
                self.computeUnits = fallbackUnits
                return values
            }
        }
        throw SpeechEngineError.inferenceFailed("AudioSetAST produced non-finite probabilities across all compute units")
    }
}
