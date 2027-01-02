import CMoMoMacSpeechCoreML
import Foundation

public struct MOSSSegment: Codable, Equatable, Sendable {
    public let startSec: Double
    public let endSec: Double
    public let speakerTag: String // e.g. "S01", "S02"
    public let text: String

    public init(startSec: Double, endSec: Double, speakerTag: String, text: String) {
        self.startSec = startSec
        self.endSec = endSec
        self.speakerTag = speakerTag
        self.text = text
    }
}

public struct MOSSTranscriptionResult: Codable, Sendable {
    public let segments: [MOSSSegment]
    public let rawText: String
    public let durationSec: Double
    public let encodeSec: Double
    public let decodeSec: Double
    public let totalSec: Double
    public let generatedTokens: Int
    public let possiblyTruncated: Bool
    public let retriedWithBisection: Bool
    public let acceleratorMask: Int32
}

private struct MOSSBundleConfig: Decodable {
    let sampleRate: Int
    let chunkSamples: Int
    let audioMergeSize: Int
    let audioTokensPerSecond: Double
    let timeMarkerEverySeconds: Int
    let enableTimeMarker: Bool
    let audioTokenId: Int32
    let eosTokenId: Int32
    let imEndTokenId: Int32
    let digitTokenIds: [String: Int32]
    let promptPrefixTokenIds: [Int32]
    let defaultPrompt: String
    let maxKvLen: Int32
    let prefillLen: Int32
    let melFiltersFile: String
}

/// Native Apple Silicon CoreML (ANE + GPU) MOSS-Transcribe-Diarize 0.9B engine.
/// Handles 30s Whisper-medium chunk encoding, 5s numeric time-anchor insertion, dynamic hotwords prompting,
/// stateful Qwen3-0.6B chunked prefill + greedy decode, `[start][Sxx]text[end]` parsing, and
/// automatic silence-point bisection retry if truncation or repetition occurs.
public final class MOSSTranscriber: @unchecked Sendable {
    public enum ComputeMode: Int32, Sendable {
        case auto = 0
        case cpuAndGPU = 1
        case cpuOnly = 2
    }

    public final class CancellationToken: @unchecked Sendable {
        private let lock = NSLock()
        private var clientCancelled = false
        private var preempted = false
        private var cancelHandlers: [@Sendable () -> Void] = []

        public init() {}

        public var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return clientCancelled || preempted
        }

        public var isClientCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return clientCancelled
        }

        public var isPreempted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return preempted
        }

        /// Registers a callback fired once when the token is cancelled or preempted.
        /// Invoked immediately (outside the lock) if already cancelled/preempted.
        public func onCancel(_ handler: @escaping @Sendable () -> Void) {
            let runImmediately: Bool
            lock.lock()
            if clientCancelled || preempted {
                runImmediately = true
            } else {
                cancelHandlers.append(handler)
                runImmediately = false
            }
            lock.unlock()
            if runImmediately {
                handler()
            }
        }

        public func cancel() {
            transition(preempt: false)
        }

        /// Signals cooperative preemption by a higher-priority interactive request (distinct from client disconnect).
        public func preempt() {
            transition(preempt: true)
        }

        private func transition(preempt: Bool) {
            let handlers: [@Sendable () -> Void]
            lock.lock()
            let wasAlreadyActive = clientCancelled || preempted
            if preempt {
                preempted = true
            } else {
                clientCancelled = true
            }
            if wasAlreadyActive {
                handlers = []
            } else {
                handlers = cancelHandlers
                cancelHandlers.removeAll()
            }
            lock.unlock()
            for handler in handlers {
                handler()
            }
        }
    }

    public static let whisperChunkSamples = 480_000
    public static let audioChunkTokens = 375
    public static let hiddenSize = 1024

    private let bundleDir: URL
    private let config: MOSSBundleConfig
    private let tokenizer: BPEQwenTokenizer
    private let melFrontend: WhisperMelFrontend
    private var handle: OpaquePointer?
    private let lock = NSLock()

    /// Immutable CoreML accelerator bitmask captured once at handle creation so status/health
    /// probes never contend with `lock` during long-running transcriptions.
    public let acceleratorMask: Int32
    /// Immutable short KV-slot capacity captured once at handle creation.
    public let shortKvLen: Int32

    public init(bundleDirectory: URL, computeMode: ComputeMode = .auto) throws {
        self.bundleDir = bundleDirectory
        let cfgURL = bundleDirectory.appendingPathComponent("moss_coreml_config.json")
        let cfgData = try Data(contentsOf: cfgURL)
        let cfg = try JSONDecoder().decode(MOSSBundleConfig.self, from: cfgData)
        self.config = cfg

        let encPath = bundleDirectory.appendingPathComponent("MOSSAudioEncoder.mlmodelc").path
        let decPath = bundleDirectory.appendingPathComponent("MOSSDecoder.mlmodelc").path
        let embPath = bundleDirectory.appendingPathComponent("embedding.int8.bin").path
        let melURL = bundleDirectory.appendingPathComponent(cfg.melFiltersFile)

        // Overlap BPEQwenTokenizer + WhisperMelFrontend initialization with CoreML model loading.
        final class InitBox<Value>: @unchecked Sendable {
            var result: Result<Value, Error>?
        }
        let tokBox = InitBox<BPEQwenTokenizer>()
        let melBox = InitBox<WhisperMelFrontend>()
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        group.enter()
        queue.async {
            tokBox.result = Result { try BPEQwenTokenizer(directory: bundleDirectory) }
            group.leave()
        }
        group.enter()
        queue.async {
            melBox.result = Result { try WhisperMelFrontend(melFiltersURL: melURL) }
            group.leave()
        }

        var errBuf = [CChar](repeating: 0, count: 1024)
        let createdHandle = MoMoMOSSCreateWithMode(
            encPath,
            decPath,
            embPath,
            cfg.maxKvLen,
            cfg.prefillLen,
            computeMode.rawValue,
            &errBuf,
            errBuf.count
        )
        group.wait()

        guard let h = createdHandle else {
            let msg = errBuf.withUnsafeBufferPointer { ptr in
                ptr.baseAddress.map { String(cString: $0) } ?? "unknown"
            }
            throw SpeechEngineError.inferenceFailed("MoMoMOSSCreate failed: \(msg)")
        }
        do {
            self.tokenizer = try tokBox.result!.get()
            self.melFrontend = try melBox.result!.get()
        } catch {
            MoMoMOSSDestroy(h)
            throw error
        }
        self.acceleratorMask = MoMoMOSSAcceleratorMask(h)
        self.shortKvLen = MoMoMOSSShortKvLen(h)
        self.handle = h
    }

    deinit {
        if let h = handle {
            MoMoMOSSDestroy(h)
        }
    }

    /// Transcribes & diarizes a 16 kHz mono Float32 PCM buffer in a single pass.
    /// Automatically bisects at the deepest quiet point near the midpoint if output appears truncated or loops.
    public func transcribe(
        samples: [Float],
        hotwords: [String] = [],
        languageHint: String? = nil,
        allowBisectRetry: Bool = true,
        cancelToken: CancellationToken? = nil
    ) throws -> MOSSTranscriptionResult {
        try transcribeInternal(
            samples: samples,
            hotwords: hotwords,
            languageHint: languageHint,
            bisectDepth: allowBisectRetry ? 1 : 0,
            preSplitDepth: 3,
            isDictation: false,
            cancelToken: cancelToken
        )
    }

    private func transcribeInternal(
        samples: [Float],
        hotwords: [String],
        languageHint: String?,
        bisectDepth: Int,
        preSplitDepth: Int,
        isDictation: Bool,
        cancelToken: CancellationToken?
    ) throws -> MOSSTranscriptionResult {
        if cancelToken?.isCancelled == true {
            throw SpeechEngineError.cancelled
        }
        guard !samples.isEmpty else {
            return MOSSTranscriptionResult(
                segments: [], rawText: "", durationSec: 0, encodeSec: 0, decodeSec: 0, totalSec: 0,
                generatedTokens: 0, possiblyTruncated: false, retriedWithBisection: false,
                acceleratorMask: acceleratorMask
            )
        }

        let dur = Double(samples.count) / Double(config.sampleRate)
        // Dense multi-speaker Chinese audio > 120s routinely exceeds 4096 KV tokens (~2400 prompt + ~1700 decode),
        // burning ~30s before discarding and bisecting. Pre-split > 120s clips at quiet midpoints upfront
        // without consuming the 1-level error-retry budget, while keeping <= 120s clips single-pass.
        if dur > maxSinglePassSec && preSplitDepth > 0 {
            return try transcribeBisected(
                samples: samples,
                hotwords: hotwords,
                languageHint: languageHint,
                remainingDepth: bisectDepth,
                remainingPreSplitDepth: preSplitDepth - 1,
                isDictation: isDictation,
                cancelToken: cancelToken
            )
        }

        let (first, emptyTagLoop, repetitionAnomaly) = try transcribeSinglePass(
            samples: samples,
            hotwords: hotwords,
            languageHint: languageHint,
            isDictation: isDictation,
            cancelToken: cancelToken
        )
        if cancelToken?.isCancelled == true {
            throw SpeechEngineError.cancelled
        }
        // Avoid recursive bisection storms when a single <=65s noise/cough chunk produces only empty tags.
        if emptyTagLoop && first.segments.isEmpty && dur <= 65.0 {
            return first
        }
        if bisectDepth > 0 && dur >= 25.0 && (first.possiblyTruncated || repetitionAnomaly) {
            return try transcribeBisected(
                samples: samples,
                hotwords: hotwords,
                languageHint: languageHint,
                remainingDepth: bisectDepth - 1,
                remainingPreSplitDepth: 0,
                isDictation: isDictation,
                cancelToken: cancelToken
            )
        }
        return first
    }

    private var maxSinglePassSec: Double {
        min(120.0, max(30.0, Double(config.maxKvLen - 1200) / 13.5))
    }

    /// Lightweight short dictation mode (e.g. iPhone chat voice input <= 120s), returning clean joined text.
    public func dictate(
        samples: [Float],
        hotwords: [String] = [],
        languageHint: String? = nil,
        cancelToken: CancellationToken? = nil
    ) throws -> (text: String, durationSec: Double, elapsedSec: Double) {
        let dur = Double(samples.count) / Double(config.sampleRate)
        let res = try transcribeInternal(
            samples: samples,
            hotwords: hotwords,
            languageHint: languageHint,
            bisectDepth: dur > maxSinglePassSec ? 1 : 0,
            preSplitDepth: 3,
            isDictation: true,
            cancelToken: cancelToken
        )
        let joined: String
        if !res.segments.isEmpty {
            joined = res.segments.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
        } else {
            let stripped = Self.stripTags(res.rawText)
            joined = Self.stripHotwordPromptEcho(stripped, hotwords: hotwords)
        }
        return (joined.trimmingCharacters(in: .whitespacesAndNewlines), res.durationSec, res.totalSec)
    }

    // MARK: - Core single-pass execution

    private final class StepGuardContext {
        let tokenizer: BPEQwenTokenizer
        let cancelToken: CancellationToken?
        var tokens: [Int32] = []

        init(tokenizer: BPEQwenTokenizer, cancelToken: CancellationToken?) {
            self.tokenizer = tokenizer
            self.cancelToken = cancelToken
            self.tokens.reserveCapacity(256)
        }
    }

    private func transcribeSinglePass(
        samples: [Float],
        hotwords: [String],
        languageHint: String?,
        isDictation: Bool,
        cancelToken: CancellationToken?
    ) throws -> (result: MOSSTranscriptionResult, emptyTagLoop: Bool, repetitionAnomaly: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let h = handle else {
            throw SpeechEngineError.inferenceFailed("MOSS handle closed")
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let duration = Double(samples.count) / Double(config.sampleRate)
        let strideSamples = 160 * 2 * config.audioMergeSize // 1280 samples per audio token

        // 1. Encode audio in 30s chunks
        var allAudioEmbeds: [Float] = []
        var totalAudioTokens = 0
        var chunkEmbedBuf = [Float](repeating: 0, count: Self.audioChunkTokens * Self.hiddenSize)
        var errBuf = [CChar](repeating: 0, count: 1024)

        var start = 0
        while start < samples.count {
            if cancelToken?.isCancelled == true {
                throw SpeechEngineError.cancelled
            }
            let end = min(samples.count, start + Self.whisperChunkSamples)
            let chunkCount = end - start
            let tokLen = min(Self.audioChunkTokens, (chunkCount - 1) / strideSamples + 1)
            let mel = melFrontend.extractChunk(samples[start..<end])
            let rc = mel.withUnsafeBufferPointer { melPtr in
                chunkEmbedBuf.withUnsafeMutableBufferPointer { outPtr in
                    MoMoMOSSEncodeAudioChunk(h, melPtr.baseAddress!, outPtr.baseAddress!, &errBuf, errBuf.count)
                }
            }
            if rc != 0 {
                let msg = errBuf.withUnsafeBufferPointer { ptr in
                    ptr.baseAddress.map { String(cString: $0) } ?? "unknown"
                }
                throw SpeechEngineError.inferenceFailed("AudioEncoder failed: \(msg)")
            }
            allAudioEmbeds.append(contentsOf: chunkEmbedBuf.prefix(tokLen * Self.hiddenSize))
            totalAudioTokens += tokLen
            start = end
        }
        let tEnc = CFAbsoluteTimeGetCurrent()

        // 2. Build exact prompt token sequence with 5s numeric time markers & optional hotwords
        let promptSuffixText = buildPromptSuffix(hotwords: hotwords, languageHint: languageHint)
        let suffixIds = tokenizer.encode(promptSuffixText)
        let audioSpanIds = expandAudioTokenIds(audioTokenCount: totalAudioTokens)
        var fullIds: [Int32] = []
        fullIds.reserveCapacity(config.promptPrefixTokenIds.count + audioSpanIds.count + suffixIds.count)
        fullIds.append(contentsOf: config.promptPrefixTokenIds)
        fullIds.append(contentsOf: audioSpanIds)
        fullIds.append(contentsOf: suffixIds)

        let remainingBudget = Int(config.maxKvLen) - fullIds.count
        guard remainingBudget >= 32 else {
            throw SpeechEngineError.inferenceFailed("Prompt tokens (\(fullIds.count)) exceed MOSS max_kv_len (\(config.maxKvLen))")
        }
        let maxNewTokens = min(remainingBudget, max(160, Int(ceil(duration * 18.0))))
        var outIds = [Int32](repeating: 0, count: maxNewTokens)
        var genCount: Int32 = 0
        var truncated: Int32 = 0

        let stepCtx = StepGuardContext(tokenizer: tokenizer, cancelToken: cancelToken)
        let stepCallback: MoMoMOSSStepCallback = { tokenId, count, userData in
            guard let userData else { return 0 }
            let ctx = Unmanaged<StepGuardContext>.fromOpaque(userData).takeUnretainedValue()
            if ctx.cancelToken?.isCancelled == true {
                return 2
            }
            if tokenId < 0 {
                return 0
            }
            ctx.tokens.append(tokenId)
            if count >= 48 && count % 8 == 0 {
                let tailSlice = Array(ctx.tokens.suffix(220))
                let tailText = ctx.tokenizer.decode(tailSlice, skipSpecialTokens: true)
                if MOSSTranscriber.hasEmptyTagLoop(tailText) {
                    return 3
                }
                if MOSSTranscriber.hasTrailingPhraseRepetition(tailText) {
                    return 1
                }
            }
            return 0
        }

        let rc = withExtendedLifetime(stepCtx) {
            let opaqueCtx = Unmanaged.passUnretained(stepCtx).toOpaque()
            return fullIds.withUnsafeBufferPointer { idPtr in
                allAudioEmbeds.withUnsafeBufferPointer { embPtr in
                    outIds.withUnsafeMutableBufferPointer { outPtr in
                        MoMoMOSSGenerateEx(
                            h,
                            idPtr.baseAddress!,
                            Int32(fullIds.count),
                            config.audioTokenId,
                            embPtr.baseAddress!,
                            Int32(totalAudioTokens),
                            config.eosTokenId,
                            config.imEndTokenId,
                            Int32(maxNewTokens),
                            outPtr.baseAddress!,
                            &genCount,
                            &truncated,
                            stepCallback,
                            opaqueCtx,
                            &errBuf,
                            errBuf.count
                        )
                    }
                }
            }
        }
        if rc == -2 {
            throw SpeechEngineError.cancelled
        }
        if rc != 0 {
            let msg = errBuf.withUnsafeBufferPointer { ptr in
                ptr.baseAddress.map { String(cString: $0) } ?? "unknown"
            }
            throw SpeechEngineError.inferenceFailed("MOSSGenerate failed: \(msg)")
        }

        let tEnd = CFAbsoluteTimeGetCurrent()
        let actualIds = Array(outIds.prefix(Int(genCount)))
        let rawText = tokenizer.decode(actualIds, skipSpecialTokens: true).trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedSegments = Self.parseSegments(rawText, clipDurationSec: duration)
        let segments = Self.filterHotwordArtifacts(
            parsedSegments,
            samples: samples,
            sampleRate: config.sampleRate,
            hotwords: hotwords,
            isDictation: isDictation
        )
        let emptyTagLoop = (truncated == 2) || Self.hasEmptyTagLoop(rawText)
        let repetitionAnomaly = Self.detectRepetitionAnomaly(
            rawText,
            segments: segments,
            parsedEmpty: parsedSegments.isEmpty
        )

        let res = MOSSTranscriptionResult(
            segments: segments,
            rawText: rawText,
            durationSec: duration,
            encodeSec: tEnc - t0,
            decodeSec: tEnd - tEnc,
            totalSec: tEnd - t0,
            generatedTokens: actualIds.count,
            possiblyTruncated: truncated != 0,
            retriedWithBisection: false,
            acceleratorMask: MoMoMOSSAcceleratorMask(h)
        )
        return (res, emptyTagLoop, repetitionAnomaly)
    }

    private func transcribeBisected(
        samples: [Float],
        hotwords: [String],
        languageHint: String?,
        remainingDepth: Int,
        remainingPreSplitDepth: Int,
        isDictation: Bool,
        cancelToken: CancellationToken?
    ) throws -> MOSSTranscriptionResult {
        if cancelToken?.isCancelled == true {
            throw SpeechEngineError.cancelled
        }
        let splitIdx = findQuietSplitIndex(samples)
        let leftSamples = Array(samples[0..<splitIdx])
        let rightSamples = Array(samples[splitIdx..<samples.count])
        let offsetSec = Double(splitIdx) / Double(config.sampleRate)

        let left = try transcribeInternal(
            samples: leftSamples,
            hotwords: hotwords,
            languageHint: languageHint,
            bisectDepth: remainingDepth,
            preSplitDepth: remainingPreSplitDepth,
            isDictation: isDictation,
            cancelToken: cancelToken
        )
        let right = try transcribeInternal(
            samples: rightSamples,
            hotwords: hotwords,
            languageHint: languageHint,
            bisectDepth: remainingDepth,
            preSplitDepth: remainingPreSplitDepth,
            isDictation: isDictation,
            cancelToken: cancelToken
        )

        // Offset right speaker tags so downstream ReDimNet2+ clustering merges across the split cleanly
        var mergedSegs = left.segments
        for seg in right.segments {
            mergedSegs.append(MOSSSegment(
                startSec: seg.startSec + offsetSec,
                endSec: seg.endSec + offsetSec,
                speakerTag: "B2_\(seg.speakerTag)",
                text: seg.text
            ))
        }
        let joinedRaw = [left.rawText, right.rawText].filter { !$0.isEmpty }.joined(separator: "\n")
        return MOSSTranscriptionResult(
            segments: mergedSegs,
            rawText: joinedRaw,
            durationSec: Double(samples.count) / Double(config.sampleRate),
            encodeSec: left.encodeSec + right.encodeSec,
            decodeSec: left.decodeSec + right.decodeSec,
            totalSec: left.totalSec + right.totalSec,
            generatedTokens: left.generatedTokens + right.generatedTokens,
            possiblyTruncated: left.possiblyTruncated || right.possiblyTruncated,
            retriedWithBisection: true,
            acceleratorMask: left.acceleratorMask
        )
    }

    private func findQuietSplitIndex(_ samples: [Float]) -> Int {
        let n = samples.count
        let lo = Int(Double(n) * 0.35)
        let hi = Int(Double(n) * 0.65)
        let win = 3200 // 200ms energy window
        guard hi - lo > win else { return n / 2 }
        var bestIdx = n / 2
        var bestEnergy = Float.greatestFiniteMagnitude
        var pos = lo
        while pos + win <= hi {
            var e: Float = 0
            for i in pos..<(pos + win) {
                e += samples[i] * samples[i]
            }
            if e < bestEnergy {
                bestEnergy = e
                bestIdx = pos + win / 2
            }
            pos += 1600
        }
        return bestIdx
    }

    // MARK: - Prompt & Parsing Helpers

    private func buildPromptSuffix(hotwords: [String], languageHint: String?) -> String {
        var prompt = config.defaultPrompt
        let cleanHotwords = hotwords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanHotwords.isEmpty {
            let unique = Array(NSOrderedSet(array: cleanHotwords)) as? [String] ?? cleanHotwords
            let limited = unique.prefix(32).joined(separator: ", ")
            prompt += "热词提示：\(limited)"
        }
        if let hint = languageHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty, hint != "auto" {
            prompt += "（主要语言：\(hint)）"
        }
        return "<|audio_end|>\n\(prompt)<|im_end|>\n<|im_start|>assistant\n"
    }

    private func expandAudioTokenIds(audioTokenCount: Int) -> [Int32] {
        guard config.enableTimeMarker, config.timeMarkerEverySeconds > 0, audioTokenCount > 0 else {
            return Array(repeating: config.audioTokenId, count: max(0, audioTokenCount))
        }
        let tokensPerMarker = Int(config.audioTokensPerSecond * Double(config.timeMarkerEverySeconds))
        guard tokensPerMarker > 0 else {
            return Array(repeating: config.audioTokenId, count: audioTokenCount)
        }
        let duration = Double(audioTokenCount) / config.audioTokensPerSecond
        var output: [Int32] = []
        output.reserveCapacity(audioTokenCount + 64)
        var consumed = 0
        var sec = config.timeMarkerEverySeconds
        while sec <= Int(duration) {
            let pos = (sec / config.timeMarkerEverySeconds) * tokensPerMarker
            let segLen = pos - consumed
            if segLen > 0 {
                output.append(contentsOf: repeatElement(config.audioTokenId, count: segLen))
                consumed += segLen
            }
            for ch in String(sec) {
                if let did = config.digitTokenIds[String(ch)] {
                    output.append(did)
                }
            }
            sec += config.timeMarkerEverySeconds
        }
        let rem = audioTokenCount - consumed
        if rem > 0 {
            output.append(contentsOf: repeatElement(config.audioTokenId, count: rem))
        }
        return output
    }

    private static let openingTagRegex = try! NSRegularExpression(pattern: #"\[(\d+(?:\.\d+)?)\]\[(S\d+)\]"#)
    private static let trailingTimestampRegex = try! NSRegularExpression(pattern: #"\[(\d+(?:\.\d+)?)\]\s*$"#)
    private static let speakerTagRegex = try! NSRegularExpression(pattern: #"\[S\d+\]"#)
    private static let allTagsRegex = try! NSRegularExpression(pattern: #"\[\d+(?:\.\d+)?\]|\[S\d+\]"#)
    private static let danglingPartialTagRegex = try! NSRegularExpression(pattern: #"\[(?:S?\d*(?:\.\d*)?)?\s*$"#)

    /// Parses MOSS output lines `[0.20][S01]你好世界[2.45]` into structured segments.
    /// Also salvages a valid unclosed trailing segment `[start][Sxx]text...` when decoding stopped
    /// mid-utterance (e.g. token limit or repetition guard abort), stripping any trailing loop suffix.
    public static func parseSegments(_ rawText: String, clipDurationSec: Double) -> [MOSSSegment] {
        let nsText = rawText as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let openings = openingTagRegex.matches(in: rawText, range: fullRange)
        guard !openings.isEmpty else { return [] }

        var out: [MOSSSegment] = []
        out.reserveCapacity(openings.count)

        for idx in 0..<openings.count {
            let m = openings[idx]
            guard m.numberOfRanges == 3 else { continue }
            let sStr = nsText.substring(with: m.range(at: 1))
            let spk = nsText.substring(with: m.range(at: 2))
            guard let sVal = Double(sStr) else { continue }

            let bodyStart = m.range.location + m.range.length
            let bodyEnd = (idx + 1 < openings.count) ? openings[idx + 1].range.location : nsText.length
            guard bodyEnd > bodyStart else { continue }
            let slice = nsText.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
            let nsSlice = slice as NSString
            let sliceRange = NSRange(location: 0, length: nsSlice.length)

            let eVal: Double
            var body: String
            if let endMatch = trailingTimestampRegex.firstMatch(in: slice, range: sliceRange),
               endMatch.numberOfRanges == 2,
               let parsedEnd = Double(nsSlice.substring(with: endMatch.range(at: 1))) {
                eVal = parsedEnd
                body = nsSlice.substring(to: endMatch.range.location)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                // Unclosed segment (usually trailing segment after repetition/KV abort)
                var cleaned = danglingPartialTagRegex.stringByReplacingMatches(
                    in: slice,
                    range: sliceRange,
                    withTemplate: ""
                )
                cleaned = stripTrailingRepetitionLoop(cleaned)
                body = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                if idx + 1 < openings.count,
                   let nextStart = Double(nsText.substring(with: openings[idx + 1].range(at: 1))) {
                    eVal = max(sVal + 0.05, nextStart)
                } else {
                    eVal = max(sVal + 0.05, clipDurationSec)
                }
            }

            // Ignore slices that only contain stray timestamp/speaker tags with no spoken text
            let plainBody = stripTags(body)
            guard !plainBody.isEmpty else { continue }
            let clampedStart = max(0.0, min(clipDurationSec, sVal))
            let clampedEnd = max(clampedStart + 0.05, min(clipDurationSec, eVal))
            out.append(MOSSSegment(startSec: clampedStart, endSec: clampedEnd, speakerTag: spk, text: plainBody))
        }
        return out
    }

    public static func stripTags(_ raw: String) -> String {
        let range = NSRange(location: 0, length: (raw as NSString).length)
        return allTagsRegex.stringByReplacingMatches(in: raw, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Hotword Prompt-Echo & Hallucination Filtering

    private static let hotwordListSeparators: Set<Character> = [" ", "\t", ",", "，", "、", ";", "；", "/", "|", "｜"]
    private static let danglingJoinPunctuation: Set<Character> = [" ", "\t", ",", "，", "、", ":", "：", ";", "；", "-", "—"]

    private static func compiledHotwordUnits(_ hotwords: [String]) -> [[String]] {
        var seen = Set<String>()
        var normalized: [String] = []
        for raw in hotwords {
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty && seen.insert(key).inserted { normalized.append(key) }
        }
        return normalized.sorted { $0.count > $1.count }.map { Array($0).map { String($0) } }
    }

    private static func isIgnorableSeparator(_ ch: Character) -> Bool {
        ch.unicodeScalars.allSatisfy {
            CharacterSet.whitespacesAndNewlines.contains($0)
                || CharacterSet.punctuationCharacters.contains($0)
                || CharacterSet.symbols.contains($0)
        }
    }

    private static func isASCIIAlphaNum(_ ch: Character) -> Bool {
        guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (s.value >= 0x30 && s.value <= 0x39)
            || (s.value >= 0x41 && s.value <= 0x5A)
            || (s.value >= 0x61 && s.value <= 0x7A)
    }

    /// Longest-first prefix match at `index`, enforcing both leading and trailing ASCII word boundaries.
    private static func matchHotwordLength(
        at index: Int,
        chars: [Character],
        lower: [String],
        units: [[String]]
    ) -> Int? {
        if index > 0 && isASCIIAlphaNum(chars[index - 1]) && isASCIIAlphaNum(chars[index]) { return nil }
        for unit in units {
            let len = unit.count
            guard index + len <= lower.count else { continue }
            var ok = true
            for k in 0..<len where lower[index + k] != unit[k] {
                ok = false
                break
            }
            guard ok else { continue }
            if isASCIIAlphaNum(chars[index + len - 1]),
               index + len < chars.count, isASCIIAlphaNum(chars[index + len]) { continue }
            return len
        }
        return nil
    }

    /// Strips literal `热词提示：<hotword>, <hotword>...` prompt echoes without greedily eating
    /// genuine spoken text that immediately follows the leaked hotword tokens.
    public static func stripHotwordPromptEcho(_ text: String, hotwords: [String]) -> String {
        stripHotwordPromptEcho(text, units: compiledHotwordUnits(hotwords))
    }

    private static func stripHotwordPromptEcho(_ text: String, units: [[String]]) -> String {
        guard !units.isEmpty, text.contains("热词提示") else { return text }

        let chars = Array(text)
        let lower = chars.map { String($0).lowercased() }
        var output: [Character] = []
        output.reserveCapacity(chars.count)

        var idx = 0
        while idx < chars.count {
            if chars[idx] == "热", idx + 4 < chars.count,
               chars[idx + 1] == "词", chars[idx + 2] == "提", chars[idx + 3] == "示" {
                var probe = idx + 4
                while probe < chars.count && chars[probe].isWhitespace { probe += 1 }
                if probe < chars.count && (chars[probe] == "：" || chars[probe] == ":") {
                    var cursor = probe + 1
                    var matchedCount = 0
                    while cursor < chars.count {
                        var scan = cursor
                        while scan < chars.count && hotwordListSeparators.contains(chars[scan]) { scan += 1 }
                        guard scan < chars.count,
                              let len = matchHotwordLength(at: scan, chars: chars, lower: lower, units: units) else {
                            break
                        }
                        matchedCount += 1
                        cursor = scan + len
                    }
                    if matchedCount > 0 {
                        while cursor < chars.count && isIgnorableSeparator(chars[cursor]) { cursor += 1 }
                        if cursor == chars.count {
                            while let last = output.last, danglingJoinPunctuation.contains(last) {
                                output.removeLast()
                            }
                        } else if let last = output.last, isASCIIAlphaNum(last), isASCIIAlphaNum(chars[cursor]) {
                            output.append(" ")
                        }
                        idx = cursor
                        continue
                    }
                }
            }
            output.append(chars[idx])
            idx += 1
        }
        return String(output).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns matched hotword count iff `text` consists EXCLUSIVELY of injected hotwords
    /// plus punctuation/whitespace; returns `nil` if any non-hotword speech is present.
    private static func countPureHotwords(_ text: String, units: [[String]]) -> Int? {
        guard !units.isEmpty else { return nil }
        let chars = Array(text)
        let lower = chars.map { String($0).lowercased() }
        var count = 0
        var idx = 0
        while idx < chars.count {
            if isIgnorableSeparator(chars[idx]) {
                idx += 1
                continue
            }
            guard let len = matchHotwordLength(at: idx, chars: chars, lower: lower, units: units) else {
                return nil
            }
            count += 1
            idx += len
        }
        return count > 0 ? count : nil
    }

    /// Conservative post-decode hygiene when hotwords are supplied to MOSS:
    /// 1. Strips literal `热词提示：<hotword>...` echoes (always, preserving trailing real speech).
    /// 2. In continuous recording mode (`isDictation == false`), drops:
    ///    - Single-segment roll-calls (`>= 3` pure hotwords with no surrounding speech);
    ///    - Multi-segment hotword runs (`>= 3` consecutive short pure-hotword segments, gap <= 12s);
    ///    - Standalone short pure-hotword artifacts buried in silence or a verified P15 noise floor.
    public static func filterHotwordArtifacts(
        _ segments: [MOSSSegment],
        samples: [Float],
        sampleRate: Int = 16_000,
        hotwords: [String],
        isDictation: Bool = false
    ) -> [MOSSSegment] {
        let units = compiledHotwordUnits(hotwords)
        guard !units.isEmpty, !segments.isEmpty else { return segments }

        // Pass 1: strip literal `热词提示：` prompt echoes
        let cleaned: [MOSSSegment] = segments.compactMap { seg in
            let text = stripHotwordPromptEcho(seg.text, units: units)
            guard !text.isEmpty else { return nil }
            return text == seg.text ? seg : MOSSSegment(
                startSec: seg.startSec, endSec: seg.endSec, speakerTag: seg.speakerTag, text: text
            )
        }
        guard !isDictation, !cleaned.isEmpty else { return cleaned }

        // Pass 2: identify pure-hotword segments
        let pureCounts = cleaned.map { countPureHotwords($0.text, units: units) }
        var drop = pureCounts.map { ($0 ?? 0) >= 3 } // 2a: single-segment roll-call

        // 2b: multi-segment hotword run (`>= 3` consecutive short pure-hotword segments)
        var i = 0
        while i < cleaned.count {
            guard pureCounts[i] != nil, (cleaned[i].endSec - cleaned[i].startSec) <= 3.0 else {
                i += 1
                continue
            }
            var j = i + 1
            while j < cleaned.count {
                let dur = cleaned[j].endSec - cleaned[j].startSec
                let gap = cleaned[j].startSec - cleaned[j - 1].endSec
                guard pureCounts[j] != nil, dur <= 3.0, gap >= -0.5, gap <= 12.0 else { break }
                j += 1
            }
            if (j - i) >= 3 { for k in i..<j { drop[k] = true } }
            i = j
        }

        // 2c: isolated short pure-hotword hallucinations in silence or a verified P15 noise floor
        if samples.count >= sampleRate / 10 {
            let clipDurationSec = Double(samples.count) / Double(max(1, sampleRate))
            let clipLevels = AudioDecoder.frameLevelPercentilesDb(samples, sampleRate: sampleRate)
            // Only treat P15 as an acoustic noise floor when the clip is long enough to contain background
            // and P15 itself is genuinely quiet (never continuous foreground speech on short/dense clips).
            let hasReliableNoiseFloor = clipDurationSec >= 5.0
                && clipLevels.p15Db <= -36.0
                && ((clipLevels.p90Db - clipLevels.p15Db) >= 10.0 || clipLevels.p90Db <= -36.0)
            for idx in 0..<cleaned.count where !drop[idx] && pureCounts[idx] != nil {
                let seg = cleaned[idx]
                guard (seg.endSec - seg.startSec) <= 2.5 else { continue }
                let slice = AudioDecoder.slice(samples, startSec: seg.startSec, endSec: seg.endSec, sampleRate: sampleRate)
                guard slice.count >= 320 else { continue }
                let segLevels = AudioDecoder.frameLevelPercentilesDb(slice, sampleRate: sampleRate)
                if segLevels.rmsDb <= -52.0 || (
                    hasReliableNoiseFloor
                        && segLevels.rmsDb <= clipLevels.p15Db + 3.0
                        && segLevels.p90Db <= clipLevels.p15Db + 6.0
                ) {
                    drop[idx] = true
                }
            }
        }

        return cleaned.enumerated().compactMap { drop[$0.offset] ? nil : $0.element }
    }

    /// Detects incrementing-timestamp empty-tag hallucination loops such as:
    /// `[2.91][S01][3.13][3.81][S01][4.03]...` or `[2.91][S01]\n[3.81][S01]...`
    public static func hasEmptyTagLoop(_ text: String, threshold: Int = 6) -> Bool {
        let ns = text as NSString
        let matches = speakerTagRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard matches.count >= threshold else { return false }
        var consecutiveEmpty = 0
        for i in 0..<matches.count {
            let start = matches[i].range.location + matches[i].range.length
            let end = (i + 1 < matches.count) ? matches[i + 1].range.location : ns.length
            if end < start { continue }
            let between = ns.substring(with: NSRange(location: start, length: end - start))
            let stripped = stripTags(between)
            if stripped.isEmpty {
                consecutiveEmpty += 1
                if consecutiveEmpty >= threshold {
                    return true
                }
            } else {
                consecutiveEmpty = 0
            }
        }
        return false
    }

    /// Detects phrase/character repetition loops at the tail of streaming text (even across BPE boundaries).
    public static func hasTrailingPhraseRepetition(_ text: String) -> Bool {
        let plain = stripTags(text)
        let chars = Array(plain)
        let n = chars.count
        guard n >= 12 else { return false }
        let maxPeriod = min(32, n / 4)
        for period in 1...maxPeriod {
            let minRepeats = period == 1 ? 8 : 4
            let span = period * minRepeats
            guard n >= span else { continue }
            let base = n - span
            var match = true
            for k in 0..<(span - period) {
                if chars[base + k] != chars[base + k + period] {
                    match = false
                    break
                }
            }
            if match {
                return true
            }
        }
        return false
    }

    /// Collapses a hallucinated repeating suffix from an unclosed segment while preserving the valid prefix.
    public static func stripTrailingRepetitionLoop(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var chars = Array(trimmed)
        let n = chars.count
        guard n >= 8 else { return trimmed }

        let maxPeriod = min(40, n / 3)
        for period in 1...maxPeriod {
            let minRepeats = period == 1 ? 6 : 4
            guard n >= period * minRepeats else { continue }
            var repeats = 1
            while n >= period * (repeats + 1) {
                let leftStart = n - period * (repeats + 1)
                let rightStart = n - period * repeats
                var same = true
                for k in 0..<period {
                    if chars[leftStart + k] != chars[rightStart + k] {
                        same = false
                        break
                    }
                }
                if same {
                    repeats += 1
                } else {
                    break
                }
            }
            if repeats >= minRepeats {
                // Keep a single copy of the unit and discard the hallucinated repeats
                let keepCount = n - period * (repeats - 1)
                chars = Array(chars.prefix(keepCount))
                return String(chars).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    internal static func detectRepetitionAnomaly(
        _ rawText: String,
        segments: [MOSSSegment],
        parsedEmpty: Bool = false
    ) -> Bool {
        if segments.count >= 6 {
            // Check 4+ consecutive identical short utterances (classic decoder loop)
            var streak = 1
            for i in 1..<segments.count {
                if segments[i].text == segments[i - 1].text && segments[i].text.count >= 2 {
                    streak += 1
                    if streak >= 4 { return true }
                } else {
                    streak = 1
                }
            }
        }
        if rawText.count >= 240 && parsedEmpty && !Self.hasEmptyTagLoop(rawText) {
            return true
        }
        return false
    }
}
