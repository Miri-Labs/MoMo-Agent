#if os(iOS) || os(macOS)
import Foundation
import MoMoContracts
import MoMoSherpaBridge

/// Whose voice may wake MoMo, from `voiceprint.json`. The file is made on the user's own computer and
/// describes a voice, so it is as private as a recording.
public struct WakeVoiceprint: Decodable, Sendable, Equatable {
    public enum Mode: String, Decodable, Sendable {
        case off
        /// Scores every wake and lets all of them through.
        case observe
        /// Ignores a wake in another voice.
        case enforce
    }

    public let mode: Mode
    /// Cosine similarity from which a wake counts as the user's.
    public let threshold: Float
    let modelSHA256: String
    let vector: [Float]
    enum CodingKeys: String, CodingKey { case mode, threshold, modelSHA256 = "model_sha256", vector = "voiceprint" }

    /// Nil when no voiceprint was copied to this device or its mode is off.
    public static func load(from directory: URL) throws -> Self? {
        let url = directory.appendingPathComponent("voiceprint.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let voiceprint = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard voiceprint.threshold.isFinite, (-1...1).contains(voiceprint.threshold),
              voiceprint.vector.contains(where: { $0 != 0 }) else { throw WakeWordError.unsupportedPackage("voiceprint") }
        return voiceprint.mode == .off ? nil : voiceprint
    }

    func similarity(to other: [Float]) throws -> Float {
        guard other.count == vector.count else { throw WakeWordError.unsupportedPackage("voiceprint size") }
        func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        let score = dot(vector, other) / (dot(vector, vector) * dot(other, other)).squareRoot()
        guard score.isFinite else { throw WakeWordError.runtime("voiceprint score") }
        return score
    }
}

/// Decides whether a wake may open a conversation. Anything but a clear "another voice" lets it through:
/// ignoring the user is worse than answering someone else.
public final class WakeVoiceprintGate: Sendable {
    public struct Check: Sendable {
        /// Nil when the wake could not be scored.
        public let score: Float?
        public let matches: Bool
        /// From the wake to the score, including loading the model.
        public let seconds: TimeInterval
        public let error: String?
    }

    /// The model takes about 300 MB while it works and a wake is rare, so it is loaded for each one and
    /// released again. One actor keeps wakes in order.
    private actor Scorer {
        private let voiceprint: WakeVoiceprint
        private let makeEmbed: @Sendable () throws -> ([Float]) throws -> [Float]

        init(_ voiceprint: WakeVoiceprint, _ makeEmbed: @escaping @Sendable () throws -> ([Float]) throws -> [Float]) {
            self.voiceprint = voiceprint
            self.makeEmbed = makeEmbed
        }

        func score(_ audio: [Float]) throws -> Float { try voiceprint.similarity(to: makeEmbed()(audio)) }
    }

    public let mode: WakeVoiceprint.Mode
    private let threshold: Float
    private let patience: Duration
    private let scorer: Scorer

    /// `directory` holds the speaker model `eres2netv2.onnx`.
    public convenience init(_ voiceprint: WakeVoiceprint, directory: URL) {
        self.init(voiceprint) {
            let model = try SpeakerEmbedding(contentsOf: directory.appendingPathComponent("eres2netv2.onnx"),
                                             sha256: voiceprint.modelSHA256)
            return model.vector
        }
    }

    init(_ voiceprint: WakeVoiceprint, patience: Duration = .milliseconds(800),
         makeEmbed: @escaping @Sendable () throws -> ([Float]) throws -> [Float]) {
        mode = voiceprint.mode
        threshold = voiceprint.threshold
        self.patience = patience
        scorer = Scorer(voiceprint, makeEmbed)
    }

    /// Runs the model once, so a broken setup shows before the first wake. Returns the seconds it took.
    public func rehearse() async throws -> TimeInterval {
        let began = ContinuousClock.now
        _ = try await scorer.score((0..<25_600).map { sin(Float($0) * 0.05) * 0.1 })
        return (ContinuousClock.now - began) / .seconds(1)
    }

    /// `audio` is what the detector heard. While observing, the answer does not wait for the score.
    /// `record` gets the result of every check, also one that came too late to count.
    public func admits(_ audio: [Float], record: @escaping @Sendable (Check) -> Void) async -> Bool {
        let answer = AsyncStream<Bool>.makeStream()
        Task.detached(priority: .userInitiated) { [scorer, threshold] in
            let began = ContinuousClock.now
            var score: Float?, failure: String?
            do { score = try await scorer.score(audio) } catch { failure = "\(error)" }
            let matches = score.map { $0 >= threshold } ?? true
            answer.continuation.yield(matches)
            record(Check(score: score, matches: matches, seconds: (ContinuousClock.now - began) / .seconds(1), error: failure))
        }
        guard mode == .enforce else { return true }
        let timeout = Task { [patience] in
            try await Task.sleep(for: patience)
            answer.continuation.yield(true)
        }
        defer { timeout.cancel() }
        for await admitted in answer.stream { return admitted }
        return true
    }
}

/// The ERes2NetV2 speaker model that the Mac already uses to tell speakers apart, through the same library.
final class SpeakerEmbedding {
    private let extractor: OpaquePointer

    init(contentsOf url: URL, sha256: String) throws {
        // The library may end the process on a file it cannot read, so only the expected file reaches it.
        guard try ContentHash.sha256(fileAt: url) == sha256 else { throw WakeWordError.unsupportedPackage("speaker model") }
        let created = url.path.withCString { path in
            "cpu".withCString { provider in
                var config = SherpaOnnxSpeakerEmbeddingExtractorConfig()
                config.model = path
                config.num_threads = 1
                config.provider = provider
                return SherpaOnnxCreateSpeakerEmbeddingExtractor(&config)
            }
        }
        guard let created else { throw WakeWordError.runtime("speaker model") }
        extractor = created
    }

    deinit { SherpaOnnxDestroySpeakerEmbeddingExtractor(extractor) }

    /// 16 kHz mono audio.
    func vector(_ audio: [Float]) throws -> [Float] {
        guard let stream = SherpaOnnxSpeakerEmbeddingExtractorCreateStream(extractor) else {
            throw WakeWordError.runtime("speaker stream")
        }
        defer { SherpaOnnxDestroyOnlineStream(stream) }
        SherpaOnnxOnlineStreamAcceptWaveform(stream, 16_000, audio, Int32(audio.count))
        SherpaOnnxOnlineStreamInputFinished(stream)
        guard SherpaOnnxSpeakerEmbeddingExtractorIsReady(extractor, stream) == 1,
              let values = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(extractor, stream)
        else { throw WakeWordError.runtime("speaker embedding") }
        defer { SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(values) }
        return Array(UnsafeBufferPointer(start: values, count: Int(SherpaOnnxSpeakerEmbeddingExtractorDim(extractor))))
    }
}
#endif
