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

/// Manages lazy loading, serial CoreML execution, and automatic idle eviction of
/// `SileroVAD.mlmodelc`, `MOSSCoreML` (`MOSSAudioEncoder` + `MOSSDecoder` + `embedding.int8.bin`),
/// `ReDimNet2Plus` (`ReDimNet2Plus.mlmodelc`), and `AudioSetAST` (`AudioSetAST.mlmodelc`).
public final class CoreMLBundleManager: @unchecked Sendable {
    public let modelsRoot: URL
    public let idleEvictionSeconds: TimeInterval

    private let lock = NSLock()
    private var vad: SileroVADRunner?
    private var moss: MOSSTranscriber?
    private var redimnet: ReDimNetVoiceEncoder?
    private var audioSet: AudioSetASTRunner?
    private var lastUsedDate: Date?
    private var idleTimer: DispatchSourceTimer?

    public static var defaultModelsRoot: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("MoMoAgent", isDirectory: true)
            .appendingPathComponent("Agent", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("speech-coreml-v1", isDirectory: true)
    }

    public init(modelsRoot: URL = CoreMLBundleManager.defaultModelsRoot, idleEvictionSeconds: TimeInterval = 1800) {
        self.modelsRoot = modelsRoot
        self.idleEvictionSeconds = idleEvictionSeconds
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
        lock.lock()
        defer { lock.unlock() }
        return SpeechBundleStatus(
            modelsRoot: modelsRoot.path,
            sileroAvailable: sileroAvailable,
            mossAvailable: mossAvailable,
            redimnetAvailable: redimnetAvailable,
            audioSetAvailable: audioSetAvailable,
            soundAnalysisAvailable: true,
            sileroLoaded: vad?.usesCoreML ?? false,
            mossLoaded: moss != nil,
            redimnetLoaded: redimnet != nil,
            audioSetLoaded: audioSet != nil,
            mossAcceleratorMask: moss?.acceleratorMask ?? 0,
            redimnetAcceleratorMask: redimnet?.acceleratorMask ?? 0,
            idleEvictionSeconds: idleEvictionSeconds,
            lastUsedUnix: lastUsedDate?.timeIntervalSince1970,
            thermalState: Self.thermalStateString()
        )
    }

    public func getVAD() -> SileroVADRunner {
        lock.lock()
        defer { lock.unlock() }
        lastUsedDate = Date()
        if let existing = vad, (existing.usesCoreML || !sileroAvailable) { return existing }
        let url = sileroAvailable ? sileroDir.appendingPathComponent("SileroVAD.mlmodelc") : nil
        let runner = SileroVADRunner(modelURL: url)
        vad = runner
        return runner
    }

    public func getMOSS() throws -> MOSSTranscriber {
        lock.lock()
        defer { lock.unlock() }
        lastUsedDate = Date()
        if let existing = moss { return existing }
        guard mossAvailable else {
            throw SpeechEngineError.invalidBundle(
                "MOSSCoreML bundle missing in \(mossDir.path). Download Mac speech models in Settings (Voiceprints & Transcription) or run: uv run Native/SpeechVendor/prepare-mac-speech-models.py"
            )
        }
        let engine = try MOSSTranscriber(bundleDirectory: mossDir)
        moss = engine
        return engine
    }

    /// Evicts the cached MOSS CoreML handle so the next call reloads fresh CoreML/ANE state.
    public func invalidateMOSS() {
        lock.lock()
        moss = nil
        lock.unlock()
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
        lock.lock()
        defer { lock.unlock() }
        lastUsedDate = Date()
        if let existing = redimnet { return existing }
        guard redimnetAvailable else {
            throw SpeechEngineError.invalidBundle(
                "ReDimNet2Plus bundle missing in \(redimnetDir.path). Download Mac speech models in Settings (Voiceprints & Transcription) or run: uv run Native/SpeechVendor/prepare-mac-speech-models.py"
            )
        }
        let encoder = try ReDimNetVoiceEncoder(bundleDirectory: redimnetDir)
        redimnet = encoder
        return encoder
    }

    public func getAudioSetAST() throws -> AudioSetASTRunner {
        lock.lock()
        defer { lock.unlock() }
        lastUsedDate = Date()
        if let existing = audioSet { return existing }
        guard audioSetAvailable else {
            throw SpeechEngineError.invalidBundle(
                "AudioSetAST bundle missing in \(audioSetDir.path). Export via Tools/AudioSetASTCoreML/export_ast_audioset_coreml.py or download Mac speech models."
            )
        }
        let runner = try AudioSetASTRunner(bundleDirectory: audioSetDir)
        audioSet = runner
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
        lock.lock()
        moss = nil
        redimnet = nil
        audioSet = nil
        lock.unlock()
    }

    public func unloadAll() {
        lock.lock()
        vad = nil
        moss = nil
        redimnet = nil
        audioSet = nil
        lock.unlock()
    }

    private func startIdleWatchdog() {
        guard idleEvictionSeconds > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldEvict: Bool
            if let last = self.lastUsedDate, (self.moss != nil || self.redimnet != nil || self.audioSet != nil) {
                shouldEvict = Date().timeIntervalSince(last) >= self.idleEvictionSeconds
            } else {
                shouldEvict = false
            }
            if shouldEvict {
                self.moss = nil
                self.redimnet = nil
                self.audioSet = nil
            }
            self.lock.unlock()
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
