#if os(iOS) || os(macOS)
import Foundation

public struct WakeWordScore: Sendable, Equatable {
    /// Seconds of audio since the start or the last reset.
    public let time: TimeInterval
    public let stage1: Float
    /// Present only when stage 1 passed its threshold.
    public let stage2: Float?
    public let wake: Bool
}

/// Two-stage streaming wake word detector. The buffering has to stay identical to the training
/// side's reference `StreamingDetector`, or the thresholds in `spec.json` no longer hold.
public struct WakeWordDetector {
    /// Scores come once per 80 ms of new audio.
    static let hop = 1_280
    /// Eight 10 ms mel hops plus the 352 samples their last window overlaps.
    static let melInput = 1_632
    static let melBands = 32
    static let melFrames = 76
    static let embeddingSize = 96
    static let embeddings = 16

    struct Models {
        let mel: any WakeWordModel
        let embedding: any WakeWordModel
        let stage1: any WakeWordModel
        let stage2: any WakeWordModel
    }

    public let spec: WakeWordSpec
    private let models: Models
    /// The newest audio, as long as the longest stage 2 crop; zeros until it fills.
    public private(set) var recentAudio: [Float] = []
    private var pending: [Float] = []
    private var mel: [Float] = []
    private var embedded: [Float] = []
    private var sampleCount = 0
    private var samplesSinceWake: Int?

    /// `directory` is one unpacked model package; its files must come from the same training round.
    public init(directory: URL) throws {
        try self.init(spec: WakeWordSpec(contentsOf: directory.appendingPathComponent("spec.json")), models: Models(
            mel: OnnxModel(contentsOf: directory.appendingPathComponent("melspectrogram.onnx")),
            embedding: OnnxModel(contentsOf: directory.appendingPathComponent("embedding_model.onnx")),
            stage1: OnnxModel(contentsOf: directory.appendingPathComponent("hey_momo_stage1.onnx")),
            stage2: OnnxModel(contentsOf: directory.appendingPathComponent("hey_momo_verifier.onnx"))))
    }

    init(spec: WakeWordSpec, models: Models) {
        self.spec = spec
        self.models = models
        reset()
    }

    /// Call when audio is not contiguous. The quiet period after a wake survives, so a route
    /// switch cannot make one utterance fire twice.
    public mutating func reset() {
        recentAudio = [Float](repeating: 0, count: max(Self.melInput, spec.stage2.cropSamples.max() ?? 0))
        pending.removeAll(keepingCapacity: true)
        mel.removeAll(keepingCapacity: true)
        embedded.removeAll(keepingCapacity: true)
        sampleCount = 0
    }

    /// Takes one live frame; returns a score after every fourth one once about two seconds of history exist.
    public mutating func feed(_ samples: [Float]) throws -> WakeWordScore? {
        precondition(Self.hop % samples.count == 0)
        pending.append(contentsOf: samples)
        guard pending.count >= Self.hop else { return nil }
        recentAudio.removeFirst(pending.count)
        recentAudio.append(contentsOf: pending)
        sampleCount += pending.count
        samplesSinceWake? += pending.count
        pending.removeAll(keepingCapacity: true)
        guard sampleCount >= Self.melInput else { return nil }

        let newMel = try models.mel.run(recentAudio.suffix(Self.melInput).map { $0 * 32_767 }, shape: [1, Self.melInput])
        guard newMel.count == Self.hop / 160 * Self.melBands else { throw WakeWordError.unsupportedPackage("mel output") }
        Self.append(newMel.map { $0 / 10 + 2 }, to: &mel, keeping: Self.melFrames * Self.melBands)
        guard mel.count == Self.melFrames * Self.melBands else { return nil }

        let vector = try models.embedding.run(mel, shape: [1, Self.melFrames, Self.melBands, 1])
        guard vector.count == Self.embeddingSize else { throw WakeWordError.unsupportedPackage("embedding output") }
        Self.append(vector, to: &embedded, keeping: Self.embeddings * Self.embeddingSize)
        guard embedded.count == Self.embeddings * Self.embeddingSize else { return nil }

        let first = try Self.single(models.stage1.run(embedded, shape: [1, Self.embeddings, Self.embeddingSize]))
        var second: Float?
        var wake = false
        if first >= spec.thresholds.stage1 {
            let best = try spec.stage2.cropSamples.map { crop in
                try Self.single(models.stage2.run(Array(recentAudio.suffix(crop)), shape: [1, crop]))
            }.max()!
            second = best
            let quiet = Int(spec.thresholds.refractorySeconds * 16_000)
            wake = best >= spec.thresholds.stage2 && samplesSinceWake.map { $0 >= quiet } ?? true
            if wake { samplesSinceWake = 0 }
        }
        return WakeWordScore(time: Double(sampleCount) / 16_000, stage1: first, stage2: second, wake: wake)
    }

    private static func append(_ values: [Float], to history: inout [Float], keeping limit: Int) {
        history.append(contentsOf: values)
        if history.count > limit { history.removeFirst(history.count - limit) }
    }

    private static func single(_ output: [Float]) throws -> Float {
        guard output.count == 1, output[0].isFinite else { throw WakeWordError.unsupportedPackage("score output") }
        return output[0]
    }
}
#endif
