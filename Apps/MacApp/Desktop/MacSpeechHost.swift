import Foundation
import Observation
import MoMoMacSpeech

/// Hosts the native Apple Silicon CoreML speech engine (`SileroVAD`, `MOSS-Transcribe-Diarize 0.9B`,
/// `ReDimNet2+ LMFT B6`, `AudioSetAST`) in-process inside `MoMoAgentMac` on `127.0.0.1:<port + 4>`,
/// and automatically downloads and SHA-256 verifies missing models from the app-pinned catalog.
@MainActor @Observable
final class MacSpeechHost {
    enum ModelDownloadState: Equatable {
        case idle
        case downloading(receivedBytes: Int64, totalBytes: Int64, currentFile: String)
        case verifying(receivedBytes: Int64, totalBytes: Int64, currentFile: String)
        case failed(String)

        var isActive: Bool {
            switch self {
            case .downloading, .verifying: return true
            case .idle, .failed: return false
            }
        }
    }

    private(set) var isRunning = false
    private(set) var port: UInt16 = 0
    private(set) var status: SpeechBundleStatus?
    private(set) var lastError: String?
    private(set) var downloadState: ModelDownloadState = .idle

    var hasMissingModels: Bool {
        guard let status else { return false }
        return !status.allCatalogModelsAvailable
    }

    var missingModelNames: [String] {
        guard let status else { return [] }
        var names: [String] = []
        if !status.sileroAvailable { names.append("SileroVAD") }
        if !status.redimnetAvailable { names.append("ReDimNet2Plus") }
        if !status.mossAvailable { names.append("MOSSCoreML") }
        if !status.audioSetAvailable { names.append("AudioSetAST") }
        return names
    }

    @ObservationIgnored private var server: MacSpeechHTTPServer?
    @ObservationIgnored private var bundleManager: CoreMLBundleManager?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    func start(port: UInt16, apiKey: String, dataDirectory: URL) {
        if isRunning && self.port == port {
            refreshStatus()
            if hasMissingModels && !downloadState.isActive {
                ensureModelsDownloaded()
            }
            return
        }
        stop()
        let modelsRoot = Self.resolveModelsRoot(dataDirectory: dataDirectory)
        let manager = CoreMLBundleManager(modelsRoot: modelsRoot, idleEvictionSeconds: 1800)
        let srv = MacSpeechHTTPServer(port: port, authToken: apiKey, bundleManager: manager)
        do {
            try srv.start()
            self.bundleManager = manager
            self.server = srv
            self.port = port
            self.isRunning = true
            self.lastError = nil
            let currentStatus = manager.status()
            self.status = currentStatus
            if currentStatus.allAvailable {
                manager.warmUpInBackground()
            }
            if !currentStatus.allCatalogModelsAvailable {
                ensureModelsDownloaded()
            }
        } catch {
            self.lastError = error.localizedDescription
            self.isRunning = false
        }
    }

    func stop() {
        cancelModelDownload()
        server?.stop()
        server = nil
        bundleManager?.unloadAll()
        bundleManager = nil
        isRunning = false
        port = 0
    }

    func refreshStatus() {
        status = bundleManager?.status()
    }

    func unloadHeavyModels() {
        bundleManager?.unloadHeavyModels()
        refreshStatus()
    }

    func ensureModelsDownloaded() {
        guard let manager = bundleManager else { return }
        refreshStatus()
        if manager.allCatalogModelsAvailable {
            downloadState = .idle
            return
        }
        guard downloadTask == nil else { return }

        let modelsRoot = manager.modelsRoot
        let catalog: MacSpeechModelCatalog
        do {
            catalog = try MacSpeechModelCatalog.bundled()
        } catch {
            downloadState = .failed(error.localizedDescription)
            return
        }

        downloadState = .downloading(receivedBytes: 0, totalBytes: catalog.totalBytes, currentFile: "")
        let hostBox = WeakSpeechHostBox(self)
        downloadTask = Task(priority: .utility) {
            let throttle = DownloadProgressThrottle()
            do {
                let installer = try MacSpeechModelInstaller(catalog: catalog, modelsRoot: modelsRoot)
                try await installer.install(
                    onProgress: { progress in
                        guard throttle.shouldEmit(
                            validating: progress.validating,
                            completed: progress.receivedBytes >= progress.totalBytes
                        ) else {
                            return
                        }
                        Task { @MainActor in
                            guard let host = hostBox.host else { return }
                            if progress.validating {
                                host.downloadState = .verifying(
                                    receivedBytes: progress.receivedBytes,
                                    totalBytes: progress.totalBytes,
                                    currentFile: progress.currentFile
                                )
                            } else {
                                host.downloadState = .downloading(
                                    receivedBytes: progress.receivedBytes,
                                    totalBytes: progress.totalBytes,
                                    currentFile: progress.currentFile
                                )
                            }
                        }
                    },
                    onFileInstalled: { _ in
                        Task { @MainActor in
                            hostBox.host?.refreshStatus()
                        }
                    }
                )
                await MainActor.run {
                    guard let host = hostBox.host else { return }
                    host.downloadTask = nil
                    host.downloadState = .idle
                    host.refreshStatus()
                    host.bundleManager?.warmUpInBackground()
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let host = hostBox.host else { return }
                    host.downloadTask = nil
                    host.downloadState = .idle
                    host.refreshStatus()
                }
            } catch {
                await MainActor.run {
                    guard let host = hostBox.host else { return }
                    host.downloadTask = nil
                    host.downloadState = .failed(error.localizedDescription)
                    host.refreshStatus()
                }
            }
        }
    }

    func cancelModelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        if downloadState.isActive {
            downloadState = .idle
        }
    }

    private static func resolveModelsRoot(dataDirectory: URL) -> URL {
        let local = dataDirectory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("speech-coreml-v1", isDirectory: true)
        if FileManager.default.fileExists(atPath: local.path) {
            return local
        }
        let fallback = CoreMLBundleManager.defaultModelsRoot
        if FileManager.default.fileExists(atPath: fallback.path) {
            return fallback
        }
        return local
    }
}

private final class WeakSpeechHostBox: @unchecked Sendable {
    weak var host: MacSpeechHost?
    init(_ host: MacSpeechHost) { self.host = host }
}

private final class DownloadProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: Date = .distantPast
    private var lastValidating = false

    func shouldEmit(validating: Bool, completed: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if completed || validating != lastValidating || now.timeIntervalSince(lastEmit) >= 0.25 {
            lastEmit = now
            lastValidating = validating
            return true
        }
        return false
    }
}
