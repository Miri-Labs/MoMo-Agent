import Foundation

public enum WakeWordError: Error, Equatable {
    case unsupportedPackage(String)
    case runtime(String)
}

/// What the streaming detector needs from a model package's `spec.json`; other keys are ignored.
public struct WakeWordSpec: Decodable, Sendable, Equatable {
    public struct Thresholds: Decodable, Sendable, Equatable {
        public let stage1: Float
        public let stage2: Float
        public let refractorySeconds: Double
        enum CodingKeys: String, CodingKey { case rule, stage1, stage2, refractorySeconds = "refractory_s" }

        /// Only the "and" rule is implemented; another rule has other thresholds, so it is checked first.
        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let rule = try values.decodeIfPresent(String.self, forKey: .rule) ?? "and"
            guard rule == "and" else { throw WakeWordError.unsupportedPackage("rule \(rule)") }
            stage1 = try values.decode(Float.self, forKey: .stage1)
            stage2 = try values.decode(Float.self, forKey: .stage2)
            refractorySeconds = try values.decode(Double.self, forKey: .refractorySeconds)
        }
    }
    struct Stage1: Decodable, Sendable, Equatable {
        let frameSamples: Int
        enum CodingKeys: String, CodingKey { case frameSamples = "frame_samples" }
    }
    struct Stage2: Decodable, Sendable, Equatable {
        let cropSamples: [Int]
        enum CodingKeys: String, CodingKey { case cropSamples = "crop_samples" }
    }

    let sampleRate: Int
    let stage1: Stage1
    let stage2: Stage2
    public let thresholds: Thresholds
    enum CodingKeys: String, CodingKey { case sampleRate = "sample_rate_hz", stage1, stage2, thresholds }

    public init(contentsOf url: URL) throws {
        self = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard sampleRate == 16_000, stage1.frameSamples == WakeWordDetector.hop else {
            throw WakeWordError.unsupportedPackage("audio format")
        }
        guard !stage2.cropSamples.isEmpty, stage2.cropSamples.allSatisfy({ (1...160_000).contains($0) }),
              thresholds.refractorySeconds.isFinite, (0...60).contains(thresholds.refractorySeconds) else {
            throw WakeWordError.unsupportedPackage("stage 2 or thresholds")
        }
    }
}
