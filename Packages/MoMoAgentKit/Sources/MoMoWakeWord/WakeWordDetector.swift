#if os(iOS) || os(macOS)
import Foundation

public struct WakeWordScore: Sendable, Equatable {
    /// Seconds of audio in the current history, including the silence it may have started from.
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

    private struct History {
        /// The newest audio, as long as the longest stage 2 crop; zeros until it fills.
        var audio: [Float]
        var pending: [Float] = []
        var mel: [Float] = []
        var embedded: [Float] = []
        var sampleCount = 0
    }

    public let spec: WakeWordSpec
    private let models: Models
    private var history: History
    /// History after exactly enough digital silence for a score, computed once with this package's models.
    private var silence: History
    private var samplesSinceWake: Int?

    /// What the longest stage 2 crop covers right now.
    public var recentAudio: [Float] { history.audio }

    /// Starts with an empty history, like the reference: the first score needs about two seconds of audio.
    /// `directory` is one unpacked model package; its files must come from the same training round.
    public init(directory: URL) throws {
        try self.init(spec: WakeWordSpec(contentsOf: directory.appendingPathComponent("spec.json")), models: Models(
            mel: OnnxModel(contentsOf: directory.appendingPathComponent("melspectrogram.onnx")),
            embedding: OnnxModel(contentsOf: directory.appendingPathComponent("embedding_model.onnx")),
            stage1: OnnxModel(contentsOf: directory.appendingPathComponent("hey_momo_stage1.onnx")),
            stage2: OnnxModel(contentsOf: directory.appendingPathComponent("hey_momo_verifier.onnx"))))
    }

    init(spec: WakeWordSpec, models: Models) throws {
        self.spec = spec
        self.models = models
        let empty = History(audio: [Float](repeating: 0, count: max(Self.melInput, spec.stage2.cropSamples.max() ?? 0)))
        history = empty
        silence = empty
        // Silence is not zero in the mel and embedding buffers, so it has to go through the models.
        let hop = [Float](repeating: 0, count: Self.hop)
        while try !Self.advance(&silence, by: hop, models: models) {}
    }

    /// Call when audio is not contiguous. Detection continues as if silence came before, so the next
    /// 80 ms already give a score. The quiet period after a wake survives and the silence does not
    /// count towards it, so a route switch cannot make one utterance fire twice.
    public mutating func restartFromSilence() { history = silence }

    /// Takes one live frame; returns a score after every fourth one once there is enough history.
    public mutating func feed(_ samples: [Float]) throws -> WakeWordScore? {
        precondition(Self.hop % samples.count == 0)
        history.pending.append(contentsOf: samples)
        guard history.pending.count >= Self.hop else { return nil }
        let new = history.pending
        history.pending.removeAll(keepingCapacity: true)
        samplesSinceWake? += new.count
        guard try Self.advance(&history, by: new, models: models) else { return nil }

        let first = try Self.single(models.stage1.run(history.embedded, shape: [1, Self.embeddings, Self.embeddingSize]))
        var second: Float?
        var wake = false
        if first >= spec.thresholds.stage1 {
            let best = try spec.stage2.cropSamples.map { crop in
                try Self.single(models.stage2.run(Array(history.audio.suffix(crop)), shape: [1, crop]))
            }.max()!
            second = best
            let quiet = Int(spec.thresholds.refractorySeconds * 16_000)
            wake = best >= spec.thresholds.stage2 && samplesSinceWake.map { $0 >= quiet } ?? true
            if wake { samplesSinceWake = 0 }
        }
        return WakeWordScore(time: Double(history.sampleCount) / 16_000, stage1: first, stage2: second, wake: wake)
    }

    /// Adds one hop of audio; true once there is enough history for a stage 1 score.
    private static func advance(_ history: inout History, by new: [Float], models: Models) throws -> Bool {
        history.audio.removeFirst(new.count)
        history.audio.append(contentsOf: new)
        history.sampleCount += new.count
        guard history.sampleCount >= melInput else { return false }

        let newMel = try models.mel.run(history.audio.suffix(melInput).map { $0 * 32_767 }, shape: [1, melInput])
        guard newMel.count == hop / 160 * melBands else { throw WakeWordError.unsupportedPackage("mel output") }
        append(newMel.map { $0 / 10 + 2 }, to: &history.mel, keeping: melFrames * melBands)
        guard history.mel.count == melFrames * melBands else { return false }

        let vector = try models.embedding.run(history.mel, shape: [1, melFrames, melBands, 1])
        guard vector.count == embeddingSize else { throw WakeWordError.unsupportedPackage("embedding output") }
        append(vector, to: &history.embedded, keeping: embeddings * embeddingSize)
        return history.embedded.count == embeddings * embeddingSize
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
