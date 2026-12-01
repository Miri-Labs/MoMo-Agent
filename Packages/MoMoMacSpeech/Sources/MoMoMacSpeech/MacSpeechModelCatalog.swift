import CryptoKit
import Foundation

/// Immutable, app-pinned catalog for the Mac CoreML speech bundle (`speech-coreml-v1`).
/// Remote servers cannot change destination paths, byte counts, or SHA-256 checksums.
public struct MacSpeechModelCatalog: Codable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        public let path: String
        public let asset: String
        public let byteCount: Int64
        public let sha256: String

        public init(path: String, asset: String, byteCount: Int64, sha256: String) {
            self.path = path
            self.asset = asset
            self.byteCount = byteCount
            self.sha256 = sha256
        }
    }

    public static let defaultIdentifier = "momo-mac-speech-coreml-v1"

    public let identifier: String
    public let baseURL: URL
    public let files: [File]

    public var totalBytes: Int64 {
        files.reduce(0) { $0 + $1.byteCount }
    }

    public init(identifier: String, baseURL: URL, files: [File]) {
        self.identifier = identifier
        self.baseURL = baseURL
        self.files = files
    }

    public static func bundled() throws -> MacSpeechModelCatalog {
        guard let url = Bundle.module.url(forResource: "mac-speech-coreml-v1", withExtension: "json") else {
            throw MacSpeechModelInstallerError.invalidCatalog
        }
        let data = try Data(contentsOf: url)
        let catalog = try JSONDecoder().decode(MacSpeechModelCatalog.self, from: data)
        try catalog.validate()
        return catalog
    }

    public func validate() throws {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let hex = CharacterSet(charactersIn: "0123456789abcdef")

        func isSafeComponent(_ value: String) -> Bool {
            !value.isEmpty && value != "." && value != ".."
                && value.unicodeScalars.allSatisfy(safe.contains)
        }

        func isValidSHA256(_ value: String) -> Bool {
            value.count == 64 && value.unicodeScalars.allSatisfy(hex.contains)
        }

        guard isSafeComponent(identifier),
              baseURL.scheme == "https",
              baseURL.host != nil,
              baseURL.user == nil,
              baseURL.password == nil,
              baseURL.query == nil,
              baseURL.fragment == nil,
              baseURL.absoluteString.hasSuffix("/"),
              !files.isEmpty,
              files.count <= 64,
              Set(files.map(\.path)).count == files.count,
              Set(files.map(\.asset)).count == files.count else {
            throw MacSpeechModelInstallerError.invalidCatalog
        }

        for file in files {
            let pathComponents = file.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let assetComponents = file.asset.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard pathComponents.allSatisfy(isSafeComponent),
                  !assetComponents.isEmpty,
                  assetComponents.allSatisfy(isSafeComponent),
                  (1...4_294_967_296).contains(file.byteCount),
                  isValidSHA256(file.sha256),
                  !file.path.hasPrefix("."),
                  !file.path.hasSuffix(".partial"),
                  !files.contains(where: { $0.path.hasPrefix(file.path + "/") }) else {
                throw MacSpeechModelInstallerError.invalidCatalog
            }
        }
    }
}

public enum MacSpeechModelInstallerError: Error, LocalizedError, Equatable, Sendable {
    case invalidCatalog
    case alreadyDownloading
    case insufficientSpace(requiredBytes: Int64)
    case invalidResponse(statusCode: Int?, asset: String)
    case fileMismatch(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCatalog:
            return "Invalid Mac CoreML speech model catalog."
        case .alreadyDownloading:
            return "Mac CoreML speech models are already downloading."
        case .insufficientSpace(let requiredBytes):
            let mb = max(1, requiredBytes / (1024 * 1024))
            return "Not enough disk space to download speech models (need ~\(mb) MB free)."
        case .invalidResponse(let statusCode, let asset):
            if let statusCode {
                return "Unexpected HTTP \(statusCode) while downloading \(asset)."
            }
            return "Unexpected network response while downloading \(asset)."
        case .fileMismatch(let path):
            return "SHA-256 verification failed for \(path)."
        }
    }
}

/// Resumable, SHA-256 verified downloader for the Mac CoreML speech bundle (`speech-coreml-v1`).
/// Downloads files in catalog order (`SileroVAD` -> `ReDimNet2Plus` -> `MOSSCoreML`) into a hidden
/// `.downloads/` staging directory using bounded HTTP Range chunks and atomically moves each file
/// into place only after its pinned SHA-256 matches.
public actor MacSpeechModelInstaller {
    public struct Progress: Equatable, Sendable {
        public let receivedBytes: Int64
        public let totalBytes: Int64
        public let completedFiles: Int
        public let totalFiles: Int
        public let currentFile: String
        public let validating: Bool

        public var fractionCompleted: Double {
            guard totalBytes > 0 else { return 1.0 }
            return min(1.0, max(0.0, Double(receivedBytes) / Double(totalBytes)))
        }
    }

    private let catalog: MacSpeechModelCatalog
    private let modelsRoot: URL
    private let session: URLSession
    private let rangeBytes: Int64
    private let minimumFreeHeadroomBytes: Int64
    private let maxChunkAttempts: Int
    private var downloading = false

    public init(
        catalog: MacSpeechModelCatalog,
        modelsRoot: URL = CoreMLBundleManager.defaultModelsRoot,
        session: URLSession = .shared,
        rangeBytes: Int64 = 32 * 1_024 * 1_024,
        minimumFreeHeadroomBytes: Int64 = 64 * 1_024 * 1_024,
        maxChunkAttempts: Int = 3
    ) throws {
        try catalog.validate()
        guard rangeBytes > 0, rangeBytes <= 64 * 1_024 * 1_024 else {
            throw MacSpeechModelInstallerError.invalidCatalog
        }
        self.catalog = catalog
        self.modelsRoot = modelsRoot
        self.session = session
        self.rangeBytes = rangeBytes
        self.minimumFreeHeadroomBytes = max(0, minimumFreeHeadroomBytes)
        self.maxChunkAttempts = max(1, maxChunkAttempts)
    }

    /// Returns files that are missing, wrong size, or fail SHA-256 verification.
    public func missingOrInvalidFiles(verifyHashes: Bool = true) throws -> [MacSpeechModelCatalog.File] {
        var missing: [MacSpeechModelCatalog.File] = []
        for file in catalog.files {
            try Task.checkCancellation()
            let target = modelsRoot.appendingPathComponent(file.path)
            if try Self.isVerifiedFile(at: target, expected: file, verifyHash: verifyHashes) {
                continue
            }
            missing.append(file)
        }
        return missing
    }

    /// Downloads any missing or invalid files from the pinned catalog into `modelsRoot`.
    @discardableResult
    public func install(
        onProgress: (@Sendable (Progress) -> Void)? = nil,
        onFileInstalled: (@Sendable (String) -> Void)? = nil
    ) async throws -> URL {
        guard !downloading else {
            throw MacSpeechModelInstallerError.alreadyDownloading
        }
        downloading = true
        defer { downloading = false }

        let fm = FileManager.default
        try fm.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        let stagingDir = modelsRoot.appendingPathComponent(".downloads", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        // Pre-scan already-verified files so resumed/repair runs accurately compute remaining disk space & progress.
        var verifiedPaths: Set<String> = []
        var remainingBytes: Int64 = 0
        for file in catalog.files {
            try Task.checkCancellation()
            let target = modelsRoot.appendingPathComponent(file.path)
            if try Self.isVerifiedFile(at: target, expected: file, verifyHash: true) {
                verifiedPaths.insert(file.path)
            } else {
                let partial = stagingDir.appendingPathComponent(Self.stagingFilename(for: file.asset))
                let existingPartial = (try? Self.fileSize(at: partial)) ?? 0
                let clampedPartial = min(existingPartial, file.byteCount)
                remainingBytes += max(0, file.byteCount - clampedPartial)
            }
        }

        if verifiedPaths.count == catalog.files.count {
            try? Self.removeDirectoryIfEmpty(stagingDir)
            onProgress?(Progress(
                receivedBytes: catalog.totalBytes,
                totalBytes: catalog.totalBytes,
                completedFiles: catalog.files.count,
                totalFiles: catalog.files.count,
                currentFile: "",
                validating: false
            ))
            return modelsRoot
        }

        if remainingBytes > 0 {
            let required = remainingBytes + minimumFreeHeadroomBytes
            if let attrs = try? fm.attributesOfFileSystem(forPath: modelsRoot.path),
               let free = attrs[.systemFreeSize] as? NSNumber,
               free.int64Value < required {
                throw MacSpeechModelInstallerError.insufficientSpace(requiredBytes: required)
            }
        }

        var completedBytes: Int64 = 0
        var completedFiles = 0
        let totalBytes = catalog.totalBytes
        let totalFiles = catalog.files.count

        for file in catalog.files {
            try Task.checkCancellation()
            let target = modelsRoot.appendingPathComponent(file.path)

            if verifiedPaths.contains(file.path) {
                completedBytes += file.byteCount
                completedFiles += 1
                onProgress?(Progress(
                    receivedBytes: completedBytes,
                    totalBytes: totalBytes,
                    completedFiles: completedFiles,
                    totalFiles: totalFiles,
                    currentFile: file.path,
                    validating: false
                ))
                continue
            }

            let partial = stagingDir.appendingPathComponent(Self.stagingFilename(for: file.asset))
            var offset = (try? Self.fileSize(at: partial)) ?? 0
            if offset > file.byteCount {
                try? fm.removeItem(at: partial)
                offset = 0
            }

            onProgress?(Progress(
                receivedBytes: min(totalBytes, completedBytes + offset),
                totalBytes: totalBytes,
                completedFiles: completedFiles,
                totalFiles: totalFiles,
                currentFile: file.path,
                validating: false
            ))

            while offset < file.byteCount {
                try Task.checkCancellation()
                let end = min(file.byteCount, offset + rangeBytes) - 1
                let chunkResult = try await downloadChunkWithRetry(
                    file: file,
                    offset: offset,
                    end: end,
                    completedBeforeFile: completedBytes,
                    completedFiles: completedFiles,
                    onProgress: onProgress
                )
                defer { try? fm.removeItem(at: chunkResult.tempURL) }
                try Task.checkCancellation()

                if chunkResult.isCompleteFile {
                    if fm.fileExists(atPath: partial.path) {
                        try fm.removeItem(at: partial)
                    }
                    try fm.moveItem(at: chunkResult.tempURL, to: partial)
                    offset = file.byteCount
                } else {
                    try Self.appendFile(from: chunkResult.tempURL, to: partial, expectedOffset: offset)
                    offset = end + 1
                }

                onProgress?(Progress(
                    receivedBytes: min(totalBytes, completedBytes + offset),
                    totalBytes: totalBytes,
                    completedFiles: completedFiles,
                    totalFiles: totalFiles,
                    currentFile: file.path,
                    validating: false
                ))
            }

            onProgress?(Progress(
                receivedBytes: min(totalBytes, completedBytes + file.byteCount),
                totalBytes: totalBytes,
                completedFiles: completedFiles,
                totalFiles: totalFiles,
                currentFile: file.path,
                validating: true
            ))

            try Task.checkCancellation()
            let actualHash = try Self.sha256Hex(of: partial)
            guard actualHash == file.sha256 else {
                try? fm.removeItem(at: partial)
                throw MacSpeechModelInstallerError.fileMismatch(file.path)
            }

            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: partial, to: target)

            completedBytes += file.byteCount
            completedFiles += 1
            onFileInstalled?(file.path)
            onProgress?(Progress(
                receivedBytes: completedBytes,
                totalBytes: totalBytes,
                completedFiles: completedFiles,
                totalFiles: totalFiles,
                currentFile: file.path,
                validating: false
            ))
        }

        try? Self.removeDirectoryIfEmpty(stagingDir)
        return modelsRoot
    }

    // MARK: - Chunk Download

    private struct ChunkDownloadResult {
        let tempURL: URL
        let isCompleteFile: Bool
    }

    private func downloadChunkWithRetry(
        file: MacSpeechModelCatalog.File,
        offset: Int64,
        end: Int64,
        completedBeforeFile: Int64,
        completedFiles: Int,
        onProgress: (@Sendable (Progress) -> Void)?
    ) async throws -> ChunkDownloadResult {
        var lastError: Error?
        let totalBytes = catalog.totalBytes
        let totalFiles = catalog.files.count

        for attempt in 1...maxChunkAttempts {
            try Task.checkCancellation()
            do {
                let assetURL = Self.assetURL(baseURL: catalog.baseURL, asset: file.asset)
                var request = URLRequest(
                    url: assetURL,
                    cachePolicy: .reloadIgnoringLocalCacheData,
                    timeoutInterval: 120
                )
                request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

                let progressDelegate = ChunkProgressDelegate { written, isPartial in
                    guard let onProgress else { return }
                    let base = completedBeforeFile + (isPartial ? offset : 0)
                    onProgress(Progress(
                        receivedBytes: min(totalBytes, base + written),
                        totalBytes: totalBytes,
                        completedFiles: completedFiles,
                        totalFiles: totalFiles,
                        currentFile: file.path,
                        validating: false
                    ))
                }

                let (tempURL, response) = try await session.download(for: request, delegate: progressDelegate)
                do {
                    guard let http = response as? HTTPURLResponse else {
                        throw MacSpeechModelInstallerError.invalidResponse(statusCode: nil, asset: file.asset)
                    }
                    let count = try Self.fileSize(at: tempURL) ?? -1
                    if http.statusCode == 200 && count == file.byteCount {
                        return ChunkDownloadResult(tempURL: tempURL, isCompleteFile: true)
                    }
                    let expectedLen = end - offset + 1
                    let expectedRange = "bytes \(offset)-\(end)/\(file.byteCount)"
                    let contentRange = http.value(forHTTPHeaderField: "Content-Range")
                    if http.statusCode == 206 && count == expectedLen && contentRange == expectedRange {
                        return ChunkDownloadResult(tempURL: tempURL, isCompleteFile: false)
                    }
                    throw MacSpeechModelInstallerError.invalidResponse(statusCode: http.statusCode, asset: file.asset)
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                    throw error
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < maxChunkAttempts {
                    let delayNs = UInt64(attempt) * 1_000_000_000
                    try await Task.sleep(nanoseconds: delayNs)
                }
            }
        }
        throw lastError ?? MacSpeechModelInstallerError.invalidResponse(statusCode: nil, asset: file.asset)
    }

    // MARK: - File Utilities

    private static func stagingFilename(for asset: String) -> String {
        asset.replacingOccurrences(of: "/", with: "__") + ".partial"
    }

    private static func assetURL(baseURL: URL, asset: String) -> URL {
        var url = baseURL
        for component in asset.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        return url
    }

    private static func isVerifiedFile(
        at url: URL,
        expected: MacSpeechModelCatalog.File,
        verifyHash: Bool
    ) throws -> Bool {
        guard let sz = try fileSize(at: url), sz == expected.byteCount else {
            return false
        }
        guard verifyHash else { return true }
        return try sha256Hex(of: url) == expected.sha256
    }

    private static func fileSize(at url: URL) throws -> Int64? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard let type = attrs[.type] as? FileAttributeType, type == .typeRegular else {
            return nil
        }
        return (attrs[.size] as? NSNumber)?.int64Value
    }

    private static func appendFile(from source: URL, to destination: URL, expectedOffset: Int64) throws {
        let fm = FileManager.default
        if expectedOffset == 0 {
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: source, to: destination)
            return
        }
        let currentSize = try fileSize(at: destination) ?? 0
        guard currentSize == expectedOffset else {
            throw MacSpeechModelInstallerError.fileMismatch(destination.lastPathComponent)
        }
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        try writer.seekToEnd()
        while let chunk = try reader.read(upToCount: 1_048_576), !chunk.isEmpty {
            try writer.write(contentsOf: chunk)
        }
    }

    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func removeDirectoryIfEmpty(_ dir: URL) throws {
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        if contents.isEmpty {
            try FileManager.default.removeItem(at: dir)
        }
    }
}

private final class ChunkProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onBytes: @Sendable (Int64, Bool) -> Void

    init(onBytes: @escaping @Sendable (Int64, Bool) -> Void) {
        self.onBytes = onBytes
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let isPartial = (downloadTask.response as? HTTPURLResponse)?.statusCode == 206
        onBytes(totalBytesWritten, isPartial)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
