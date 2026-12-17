import Foundation

public struct SpeechBundleStatus: Codable, Sendable {
    public let modelsRoot: String
    public let sileroAvailable: Bool
    public let mossAvailable: Bool
    public let redimnetAvailable: Bool
    public let audioSetAvailable: Bool
    public let soundAnalysisAvailable: Bool
    public let sileroLoaded: Bool
    public let mossLoaded: Bool
    public let redimnetLoaded: Bool
    public let audioSetLoaded: Bool
    public let mossAcceleratorMask: Int32
    public let redimnetAcceleratorMask: Int32
    public let idleEvictionSeconds: Double
    public let lastUsedUnix: Double?
    public let thermalState: String

    public var allAvailable: Bool {
        sileroAvailable && mossAvailable && redimnetAvailable
    }

    /// True when both the core transcription models and optional ambient AudioSet AST bundle are installed.
    public var allCatalogModelsAvailable: Bool {
        allAvailable && audioSetAvailable
    }
}

/// Manages lazy loading, per-model single-flight CoreML initialization, and automatic idle eviction of
/// `SileroVAD.mlmodelc`, `MOSSCoreML` (`MOSSAudioEncoder` + `MOSSDecoder` + `embedding.int8.bin`),
/// `ReDimNet2Plus` (`ReDimNet2Plus.mlmodelc`), and `AudioSetAST` (`AudioSetAST.mlmodelc`).
///
/// Locking invariant:
/// - `stateLock` protects ONLY microsecond in-memory cache/generation reads & swaps.
/// - Heavy CoreML model compilation/loading (`MOSSTranscriber`, `ReDimNetVoiceEncoder`, `AudioSetASTRunner`,
///   `SileroVADRunner`), CoreML handle deallocation, and filesystem `FileManager.fileExists` checks MUST NEVER
///   run while holding `stateLock`.
/// - Each model family has its own load lock (`vadLoadLock`, `mossLoadLock`, `redimnetLoadLock`, `audioSetLoadLock`)
///   so a slow MOSS E5RT/ANE compile never blocks `status()`, `/internal/v1/health`, `getVAD()`, or `unload*()`.
public final class CoreMLBundleManager: @unchecked Sendable {
    public let modelsRoot: URL
    public let idleEvictionSeconds: TimeInterval

    private let stateLock = NSLock()
    private let vadLoadLock = NSLock()
    private let mossLoadLock = NSLock()
    private let redimnetLoadLock = NSLock()
    private let audioSetLoadLock = NSLock()

    private var vad: SileroVADRunner?
    private var moss: MOSSTranscriber?
    private var redimnet: ReDimNetVoiceEncoder?
    private var audioSet: AudioSetASTRunner?
    private var vadGeneration: UInt64 = 0
    private var mossGeneration: UInt64 = 0
    private var redimnetGeneration: UInt64 = 0
    private var audioSetGeneration: UInt64 = 0
    private var lastUsedDate: Date?
    private var idleTimer: DispatchSourceTimer?

    private let vadLoader: @Sendable (URL?) -> SileroVADRunner
    private let mossLoader: @Sendable (URL) throws -> MOSSTranscriber
    private let redimnetLoader: @Sendable (URL) throws -> ReDimNetVoiceEncoder
    private let audioSetLoader: @Sendable (URL) throws -> AudioSetASTRunner

    public static var defaultModelsRoot: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("MoMoAgent", isDirectory: true)
            .appendingPathComponent("Agent", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("speech-coreml-v1", isDirectory: true)
    }

    public convenience init(
        modelsRoot: URL = CoreMLBundleManager.defaultModelsRoot,
        idleEvictionSeconds: TimeInterval = 1800
    ) {
        self.init(
            modelsRoot: modelsRoot,
            idleEvictionSeconds: idleEvictionSeconds,
            vadLoader: { SileroVADRunner(modelURL: $0) },
            mossLoader: { try MOSSTranscriber(bundleDirectory: $0) },
            redimnetLoader: { try ReDimNetVoiceEncoder(bundleDirectory: $0) },
            audioSetLoader: { try AudioSetASTRunner(bundleDirectory: $0) }
        )
    }

    internal init(
        modelsRoot: URL,
        idleEvictionSeconds: TimeInterval,
        vadLoader: @escaping @Sendable (URL?) -> SileroVADRunner = { SileroVADRunner(modelURL: $0) },
        mossLoader: @escaping @Sendable (URL) throws -> MOSSTranscriber = { try MOSSTranscriber(bundleDirectory: $0) },
        redimnetLoader: @escaping @Sendable (URL) throws -> ReDimNetVoiceEncoder = { try ReDimNetVoiceEncoder(bundleDirectory: $0) },
        audioSetLoader: @escaping @Sendable (URL) throws -> AudioSetASTRunner = { try AudioSetASTRunner(bundleDirectory: $0) }
    ) {
        self.modelsRoot = modelsRoot
        self.idleEvictionSeconds = idleEvictionSeconds
        self.vadLoader = vadLoader
        self.mossLoader = mossLoader
        self.redimnetLoader = redimnetLoader
        self.audioSetLoader = audioSetLoader
        startIdleWatchdog()
    }

    deinit {
        idleTimer?.cancel()
    }

    public var sileroDir: URL { modelsRoot.appendingPathComponent("SileroVAD", isDirectory: true) }
    public var mossDir: URL { modelsRoot.appendingPathComponent("MOSSCoreML", isDirectory: true) }
    public var redimnetDir: URL { modelsRoot.appendingPathComponent("ReDimNet2Plus", isDirectory: true) }
    public var audioSetDir: URL { modelsRoot.appendingPathComponent("AudioSetAST", isDirectory: true) }

    public var sileroAvailable: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: sileroDir.appendingPathComponent("SileroVAD.mlmodelc/weights/weight.bin").path)
            && fm.fileExists(atPath: sileroDir.appendingPathComponent("SileroVAD.mlmodelc/model.mil").path)
    }

    public var mossAvailable: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: mossDir.appendingPathComponent("MOSSAudioEncoder.mlmodelc/weights/weight.bin").path)
            && fm.fileExists(atPath: mossDir.appendingPathComponent("MOSSDecoder.mlmodelc/weights/weight.bin").path)
            && fm.fileExists(atPath: mossDir.appendingPathComponent("embedding.int8.bin").path)
            && fm.fileExists(atPath: mossDir.appendingPathComponent("moss_coreml_config.json").path)
            && fm.fileExists(atPath: mossDir.appendingPathComponent("whisper_mel_filters_80x201.bin").path)
            && fm.fileExists(atPath: mossDir.appendingPathComponent("vocab.json").path)
            && fm.fileExists(atPath: mossDir.appendingPathComponent("merges.txt").path)
    }

    public var redimnetAvailable: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: redimnetDir.appendingPathComponent("ReDimNet2Plus.mlmodelc/weights/weight.bin").path)
            && fm.fileExists(atPath: redimnetDir.appendingPathComponent("redimnet2_config.json").path)
            && fm.fileExists(atPath: redimnetDir.appendingPathComponent("mel_filterbank_72x256.bin").path)
            && fm.fileExists(atPath: redimnetDir.appendingPathComponent("hamming_window_400.bin").path)
    }

    public var audioSetAvailable: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: audioSetDir.appendingPathComponent("AudioSetAST.mlmodelc/weights/weight.bin").path)
            && fm.fileExists(atPath: audioSetDir.appendingPathComponent("ast_config.json").path)
            && fm.fileExists(atPath: audioSetDir.appendingPathComponent("audioset_labels.json").path)
            && fm.fileExists(atPath: audioSetDir.appendingPathComponent("kaldi_mel_128x257.bin").path)
            && fm.fileExists(atPath: audioSetDir.appendingPathComponent("hanning_window_400.bin").path)
    }

    public var allAvailable: Bool {
        sileroAvailable && mossAvailable && redimnetAvailable
    }

    /// True when both the core transcription models and optional ambient AudioSet AST bundle are installed.
    public var allCatalogModelsAvailable: Bool {
        allAvailable && audioSetAvailable
    }

    public func status() -> SpeechBundleStatus {
        let sileroAvail = sileroAvailable
        let mossAvail = mossAvailable
        let redimnetAvail = redimnetAvailable
        let audioSetAvail = audioSetAvailable

        stateLock.lock()
        let sileroLoaded = vad?.usesCoreML ?? false
        let mossLoaded = moss != nil
        let redimnetLoaded = redimnet != nil
        let audioSetLoaded = audioSet != nil
        let mossMask = moss?.acceleratorMask ?? 0
        let redimnetMask = redimnet?.acceleratorMask ?? 0
        let lastUsed = lastUsedDate?.timeIntervalSince1970
        stateLock.unlock()

        return SpeechBundleStatus(
            modelsRoot: modelsRoot.path,
            sileroAvailable: sileroAvail,
            mossAvailable: mossAvail,
            redimnetAvailable: redimnetAvail,
            audioSetAvailable: audioSetAvail,
            soundAnalysisAvailable: true,
            sileroLoaded: sileroLoaded,
            mossLoaded: mossLoaded,
            redimnetLoaded: redimnetLoaded,
            audioSetLoaded: audioSetLoaded,
            mossAcceleratorMask: mossMask,
            redimnetAcceleratorMask: redimnetMask,
            idleEvictionSeconds: idleEvictionSeconds,
            lastUsedUnix: lastUsed,
            thermalState: Self.thermalStateString()
        )
    }

    public func getVAD() -> SileroVADRunner {
        let available = sileroAvailable
        stateLock.lock()
        lastUsedDate = Date()
        if let existing = vad, (existing.usesCoreML || !available) {
            stateLock.unlock()
            return existing
        }
        stateLock.unlock()

        vadLoadLock.lock()
        defer { vadLoadLock.unlock() }

        let availableNow = sileroAvailable
        stateLock.lock()
        lastUsedDate = Date()
        if let existing = vad, (existing.usesCoreML || !availableNow) {
            stateLock.unlock()
            return existing
        }
        let loadGen = vadGeneration
        stateLock.unlock()

        let url = availableNow ? sileroDir.appendingPathComponent("SileroVAD.mlmodelc") : nil
        let runner = vadLoader(url)

        var evicted: SileroVADRunner?
        stateLock.lock()
        lastUsedDate = Date()
        if vadGeneration == loadGen {
            evicted = vad
            vad = runner
        }
        stateLock.unlock()
        withExtendedLifetime(evicted) {}
        return runner
    }

    public func getMOSS() throws -> MOSSTranscriber {
        stateLock.lock()
        lastUsedDate = Date()
        if let existing = moss {
            stateLock.unlock()
            return existing
        }
        stateLock.unlock()

        mossLoadLock.lock()
        defer { mossLoadLock.unlock() }

        stateLock.lock()
        lastUsedDate = Date()
        if let existing = moss {
            stateLock.unlock()
            return existing
        }
        let loadGen = mossGeneration
        stateLock.unlock()

        guard mossAvailable else {
            throw SpeechEngineError.invalidBundle(
                "MOSSCoreML bundle missing in \(mossDir.path). Download Mac speech models in Settings (Voiceprints & Transcription) or run: uv run Native/SpeechVendor/prepare-mac-speech-models.py"
            )
        }
        let engine = try mossLoader(mossDir)

        stateLock.lock()
        lastUsedDate = Date()
        if mossGeneration == loadGen {
            moss = engine
        }
        stateLock.unlock()
        return engine
    }

    /// Evicts the cached MOSS CoreML handle so the next call reloads fresh CoreML/ANE state.
    public func invalidateMOSS() {
        stateLock.lock()
        mossGeneration &+= 1
        let oldMoss = moss
        moss = nil
        stateLock.unlock()
        withExtendedLifetime(oldMoss) {}
    }

    /// Creates a one-shot fallback MOSS transcriber (e.g. CPU+GPU or CPU-only) without replacing
    /// the cached ANE handle permanently. Callers should call `invalidateMOSS()` first to avoid
    /// holding two full model instances in unified memory simultaneously.
    public func makeFallbackMOSS(computeMode: MOSSTranscriber.ComputeMode) throws -> MOSSTranscriber {
        guard mossAvailable else {
            throw SpeechEngineError.invalidBundle(
                "MOSSCoreML bundle missing in \(mossDir.path). Download Mac speech models in Settings (Voiceprints & Transcription) or run: uv run Native/SpeechVendor/prepare-mac-speech-models.py"
            )
        }
        return try MOSSTranscriber(bundleDirectory: mossDir, computeMode: computeMode)
    }

    public func getReDimNet() throws -> ReDimNetVoiceEncoder {
        stateLock.lock()
        lastUsedDate = Date()
        if let existing = redimnet {
            stateLock.unlock()
            return existing
        }
        stateLock.unlock()

        redimnetLoadLock.lock()
        defer { redimnetLoadLock.unlock() }

        stateLock.lock()
        lastUsedDate = Date()
        if let existing = redimnet {
            stateLock.unlock()
            return existing
        }
        let loadGen = redimnetGeneration
        stateLock.unlock()

        guard redimnetAvailable else {
            throw SpeechEngineError.invalidBundle(
                "ReDimNet2Plus bundle missing in \(redimnetDir.path). Download Mac speech models in Settings (Voiceprints & Transcription) or run: uv run Native/SpeechVendor/prepare-mac-speech-models.py"
            )
        }
        let encoder = try redimnetLoader(redimnetDir)

        stateLock.lock()
        lastUsedDate = Date()
        if redimnetGeneration == loadGen {
            redimnet = encoder
        }
        stateLock.unlock()
        return encoder
    }

    public func getAudioSetAST() throws -> AudioSetASTRunner {
        stateLock.lock()
        lastUsedDate = Date()
        if let existing = audioSet {
            stateLock.unlock()
            return existing
        }
        stateLock.unlock()

        audioSetLoadLock.lock()
        defer { audioSetLoadLock.unlock() }

        stateLock.lock()
        lastUsedDate = Date()
        if let existing = audioSet {
            stateLock.unlock()
            return existing
        }
        let loadGen = audioSetGeneration
        stateLock.unlock()

        guard audioSetAvailable else {
            throw SpeechEngineError.invalidBundle(
                "AudioSetAST bundle missing in \(audioSetDir.path). Export via Tools/AudioSetASTCoreML/export_ast_audioset_coreml.py or download Mac speech models."
            )
        }
        let runner = try audioSetLoader(audioSetDir)

        stateLock.lock()
        lastUsedDate = Date()
        if audioSetGeneration == loadGen {
            audioSet = runner
        }
        stateLock.unlock()
        return runner
    }

    /// Pre-loads CoreML bundles quietly on a utility background queue so first-time e5rt specialization
    /// finishes before the user's first recording or dictation arrives.
    public func warmUpInBackground() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let thermal = ProcessInfo.processInfo.thermalState
            guard thermal == .nominal || thermal == .fair else { return }
            _ = self.getVAD()
            if self.audioSetAvailable {
                _ = try? self.getAudioSetAST()
            }
            if self.redimnetAvailable {
                _ = try? self.getReDimNet()
            }
            if self.mossAvailable {
                _ = try? self.getMOSS()
            }
        }
    }

    /// Unloads heavy CoreML handles (MOSS + ReDimNet2+ + AudioSetAST) to release unified memory.
    public func unloadHeavyModels() {
        stateLock.lock()
        mossGeneration &+= 1
        redimnetGeneration &+= 1
        audioSetGeneration &+= 1
        let oldMoss = moss
        let oldReDimNet = redimnet
        let oldAudioSet = audioSet
        moss = nil
        redimnet = nil
        audioSet = nil
        stateLock.unlock()
        withExtendedLifetime((oldMoss, oldReDimNet, oldAudioSet)) {}
    }

    public func unloadAll() {
        stateLock.lock()
        vadGeneration &+= 1
        mossGeneration &+= 1
        redimnetGeneration &+= 1
        audioSetGeneration &+= 1
        let oldVad = vad
        let oldMoss = moss
        let oldReDimNet = redimnet
        let oldAudioSet = audioSet
        vad = nil
        moss = nil
        redimnet = nil
        audioSet = nil
        stateLock.unlock()
        withExtendedLifetime((oldVad, oldMoss, oldReDimNet, oldAudioSet)) {}
    }

    private func startIdleWatchdog() {
        guard idleEvictionSeconds > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let shouldEvict: Bool
            if let last = self.lastUsedDate, (self.moss != nil || self.redimnet != nil || self.audioSet != nil) {
                shouldEvict = Date().timeIntervalSince(last) >= self.idleEvictionSeconds
            } else {
                shouldEvict = false
            }
            var oldMoss: MOSSTranscriber?
            var oldReDimNet: ReDimNetVoiceEncoder?
            var oldAudioSet: AudioSetASTRunner?
            if shouldEvict {
                self.mossGeneration &+= 1
                self.redimnetGeneration &+= 1
                self.audioSetGeneration &+= 1
                oldMoss = self.moss
                oldReDimNet = self.redimnet
                oldAudioSet = self.audioSet
                self.moss = nil
                self.redimnet = nil
                self.audioSet = nil
            }
            self.stateLock.unlock()
            withExtendedLifetime((oldMoss, oldReDimNet, oldAudioSet)) {}
        }
        timer.resume()
        self.idleTimer = timer
    }

    private static func thermalStateString() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}
