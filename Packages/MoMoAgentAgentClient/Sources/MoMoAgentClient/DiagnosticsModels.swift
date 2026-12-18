import Foundation

public struct DiagnosticsUploadPayload: Codable, Equatable, Sendable {
    public let note: String?
    public let platform: String
    public let clientVersion: String?
    public let clientBuild: String?
    public let clientDiagnostics: [String: String]?
    /// Privacy-safe bounded client-side log attachments (e.g. `ios-network-timing.json`,
    /// `ios-earphone-capture.jsonl`, `ios-keyboard-diag.log`) bundled alongside Mac logs.
    public let clientLogs: [String: String]?

    public init(
        note: String? = nil,
        platform: String,
        clientVersion: String? = nil,
        clientBuild: String? = nil,
        clientDiagnostics: [String: String]? = nil,
        clientLogs: [String: String]? = nil
    ) {
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = (trimmedNote?.isEmpty == false) ? String(trimmedNote!.prefix(280)) : nil
        self.platform = platform
        self.clientVersion = clientVersion
        self.clientBuild = clientBuild
        self.clientDiagnostics = (clientDiagnostics?.isEmpty == false) ? clientDiagnostics : nil
        self.clientLogs = (clientLogs?.isEmpty == false) ? clientLogs : nil
    }

    public func withMergedContext(
        extraDiagnostics: [String: String] = [:],
        extraLogs: [String: String]? = nil
    ) -> DiagnosticsUploadPayload {
        var mergedDiag = clientDiagnostics ?? [:]
        for (key, value) in extraDiagnostics {
            mergedDiag[key] = value
        }
        var mergedLogs = clientLogs ?? [:]
        if let extraLogs {
            for (key, value) in extraLogs where !value.isEmpty {
                mergedLogs[key] = value
            }
        }
        return DiagnosticsUploadPayload(
            note: note,
            platform: platform,
            clientVersion: clientVersion,
            clientBuild: clientBuild,
            clientDiagnostics: mergedDiag.isEmpty ? nil : mergedDiag,
            clientLogs: mergedLogs.isEmpty ? nil : mergedLogs
        )
    }

    enum CodingKeys: String, CodingKey {
        case note
        case platform
        case clientVersion = "client_version"
        case clientBuild = "client_build"
        case clientDiagnostics = "client_diagnostics"
        case clientLogs = "client_logs"
    }
}

public struct DiagnosticsUploadResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let bundleID: String
    public let uploadedAt: String
    public let expiresAt: String
    public let sizeBytes: Int
    public let sha256: String
    public let includedFiles: [String]
    public let gateway: String
    /// Device sides included in the uploaded ZIP archive (e.g. `["ios", "mac"]` or `["mac"]`).
    public let includedSides: [String]?

    public init(
        ok: Bool,
        bundleID: String,
        uploadedAt: String,
        expiresAt: String,
        sizeBytes: Int,
        sha256: String,
        includedFiles: [String],
        gateway: String,
        includedSides: [String]? = nil
    ) {
        self.ok = ok
        self.bundleID = bundleID
        self.uploadedAt = uploadedAt
        self.expiresAt = expiresAt
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.includedFiles = includedFiles
        self.gateway = gateway
        self.includedSides = includedSides
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case bundleID = "bundle_id"
        case uploadedAt = "uploaded_at"
        case expiresAt = "expires_at"
        case sizeBytes = "size_bytes"
        case sha256
        case includedFiles = "included_files"
        case gateway
        case includedSides = "included_sides"
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, sizeBytes)), countStyle: .file)
    }

    public var includesBothPhoneAndMac: Bool {
        let sides = Set((includedSides ?? []).map { $0.lowercased() })
        return sides.contains("mac") && (sides.contains("ios") || sides.contains("android"))
    }
}

/// Persisted iOS diagnostics snapshot waiting for the paired Mac to reconnect so both
/// phone-side and Mac-side logs can be bundled and uploaded together.
public struct PendingDiagnosticsUpload: Codable, Equatable, Sendable {
    public static let defaultMaxAge: TimeInterval = 24 * 60 * 60

    public let operationID: UUID
    public let createdAt: Date
    public let payload: DiagnosticsUploadPayload
    public let lastFailureMessage: String
    public let attemptCount: Int

    public init(
        operationID: UUID,
        createdAt: Date = Date(),
        payload: DiagnosticsUploadPayload,
        lastFailureMessage: String,
        attemptCount: Int = 1
    ) {
        self.operationID = operationID
        self.createdAt = createdAt
        self.payload = payload
        self.lastFailureMessage = lastFailureMessage
        self.attemptCount = max(1, attemptCount)
    }

    public func isExpired(now: Date = Date(), maxAge: TimeInterval = defaultMaxAge) -> Bool {
        now.timeIntervalSince(createdAt) > maxAge
    }
}

public enum DualDiagnosticsUploadOutcome: Equatable, Sendable {
    /// Both iOS and Mac diagnostics were merged by Mac and uploaded as one bundle.
    case uploaded(DiagnosticsUploadResult)
    /// Mac could not be reached right now; iOS snapshot was saved locally and queued
    /// to auto-merge with Mac logs once connection restores.
    case queuedWaitingForMac(PendingDiagnosticsUpload)
}

/// Atomic file-backed persistence for a queued dual-side diagnostics upload and the latest
/// completed dual-side upload receipt (so background auto-flush results stay visible in UI).
public struct PendingDiagnosticsUploadStore: Sendable {
    private let pendingURL: URL
    private let lastCompletedURL: URL

    public init(directory: URL) {
        self.pendingURL = directory.appendingPathComponent("pending-diagnostics-upload.json")
        self.lastCompletedURL = directory.appendingPathComponent("last-diagnostics-upload.json")
    }

    public func loadPending(now: Date = Date()) -> PendingDiagnosticsUpload? {
        guard let data = try? Data(contentsOf: pendingURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let pending = try? decoder.decode(PendingDiagnosticsUpload.self, from: data) else {
            clearPending()
            return nil
        }
        if pending.isExpired(now: now) {
            clearPending()
            return nil
        }
        return pending
    }

    public func savePending(_ pending: PendingDiagnosticsUpload) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(pending) else { return }
        Self.atomicWrite(data, to: pendingURL)
    }

    public func clearPending() {
        try? FileManager.default.removeItem(at: pendingURL)
    }

    public func loadLastCompleted() -> DiagnosticsUploadResult? {
        guard let data = try? Data(contentsOf: lastCompletedURL) else { return nil }
        return try? JSONDecoder().decode(DiagnosticsUploadResult.self, from: data)
    }

    public func saveLastCompleted(_ result: DiagnosticsUploadResult) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(result) else { return }
        Self.atomicWrite(data, to: lastCompletedURL)
    }

    public func clearLastCompleted() {
        try? FileManager.default.removeItem(at: lastCompletedURL)
    }

    private static func atomicWrite(_ data: Data, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #endif
    }
}

/// Orchestrates dual-side (iOS + Mac) diagnostics uploads:
/// 1. Pre-reconnects if the Mac link is not `.ready` so uploads never stall 60s on a dead socket.
/// 2. Sends the iOS diagnostics snapshot to Mac with a stable `Idempotency-Key` so Mac merges
///    both sides into a single ZIP and deduplicates retries.
/// 3. On link drop (`-1005`, internal transport `CancellationError`, 502/503/504), reconnects once
///    and retries with the same `Idempotency-Key`.
/// 4. If Mac is still unreachable, NEVER fakes a phone-only success — queues the iOS snapshot for
///    automatic dual-side upload once Mac reconnects.
public enum DualDiagnosticsUploadExecutor {
    public static func execute(
        payload: DiagnosticsUploadPayload,
        operationID: UUID = UUID(),
        now: Date = Date(),
        isReady: @Sendable () async -> Bool,
        reconnect: @Sendable () async -> Void,
        upload: @Sendable (DiagnosticsUploadPayload, UUID) async throws -> DiagnosticsUploadResult
    ) async throws -> DualDiagnosticsUploadOutcome {
        var attemptedReconnect = false
        var attempts = 0
        var lastMacFailure: Error?

        if await !isReady() {
            attemptedReconnect = true
            await reconnect()
        }

        if await isReady() {
            attempts += 1
            do {
                let result = try await upload(payload, operationID)
                return .uploaded(result)
            } catch {
                if Task.isCancelled && AgentTransportFailure.isCancelled(error) {
                    throw CancellationError()
                }
                guard DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(error, taskCancelled: Task.isCancelled) else {
                    throw error
                }
                lastMacFailure = error
                if !attemptedReconnect {
                    attemptedReconnect = true
                    await reconnect()
                    if await isReady() {
                        attempts += 1
                        do {
                            let result = try await upload(payload, operationID)
                            return .uploaded(result)
                        } catch {
                            if Task.isCancelled && AgentTransportFailure.isCancelled(error) {
                                throw CancellationError()
                            }
                            guard DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(error, taskCancelled: Task.isCancelled) else {
                                throw error
                            }
                            lastMacFailure = error
                        }
                    }
                }
            }
        }

        let failureReason = lastMacFailure.map { DiagnosticsUploadErrorFormatting.message(for: $0) }
            ?? String(localized: "当前未能连上 Mac，请确认 Mac 端 MoMo 保持在线。")
        let pending = PendingDiagnosticsUpload(
            operationID: operationID,
            createdAt: now,
            payload: payload,
            lastFailureMessage: failureReason,
            attemptCount: max(1, attempts)
        )
        return .queuedWaitingForMac(pending)
    }
}

public enum DiagnosticsUploadErrorFormatting {
    /// Returns true when a failure from the Mac upload endpoint indicates that the Mac
    /// could not be reached (as opposed to the remote diagnostics gateway rejecting the upload),
    /// so iOS should reconnect/retry and, if still unreachable, queue for dual-side upload upon reconnect.
    public static func isMacUnavailableFailure(_ error: Error, taskCancelled: Bool = false) -> Bool {
        if AgentTransportFailure.isCancelled(error) {
            // Internal transport resets (e.g. RelayTransport network path switch or Tailnet node rotation)
            // throw CancellationError while the caller's Task is NOT cancelled; treat as link drop.
            return !taskCancelled
        }
        if AgentTransportFailure.isSocketOrLinkFailure(error) { return true }
        if AgentTransportFailure.isConfigurationFailure(error) { return true }
        if error is any TransientTransportError { return true }
        if case let AgentClientError.http(status, code, _, _) = error {
            if status == 503 && (code == "unavailable" || code == "access_denied" || code == nil) { return true }
            if status == 502 && (code == "unavailable" || code == nil) { return true }
            if status == 504 && (code == "unavailable" || code == "gateway_timeout" || code == nil) { return true }
            if status == 408 && (code == "request_timeout" || code == nil) { return true }
            return false
        }
        return false
    }

    /// Formats transport and HTTP errors into clear, actionable user-facing copy instead of raw
    /// CFNetwork / `NSURLErrorDomain` codes such as `-1005`.
    public static func message(for error: Error) -> String {
        if case let AgentClientError.http(status, code, message, _) = error {
            if code == "access_denied" {
                return String(localized: "Mac 端已关闭远程访问，请在 Mac 端开启后重试。")
            }
            if let message, !message.isEmpty {
                return message
            }
            switch status {
            case 429:
                return String(localized: "上传过于频繁，请稍后再试。")
            case 413:
                return String(localized: "诊断日志压缩包过大，请稍后重试。")
            case 408:
                return String(localized: "连接 Mac 诊断服务超时，请确认 Mac 在线后重试。")
            case 401, 403:
                return String(localized: "与 Mac 的身份校验已失效，请重新连接 Mac 后重试。")
            case 502, 503, 504:
                return String(localized: "暂时无法连上 Mac 诊断服务（HTTP \(status)），请确认 Mac 在线后重试。")
            default:
                return String(localized: "上传诊断日志失败（HTTP \(status)），请稍后重试。")
            }
        }
        if AgentTransportFailure.isCancelled(error) {
            return String(localized: "网络连接在上传过程中发生切换，未能完成与 Mac 的连接。")
        }
        if let relayError = error as? RelayError {
            return relayError.localizedDescription
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: nsError.code) {
            case .networkConnectionLost:
                return String(localized: "与 Mac 的网络连接中断，未能完成双端上传。")
            case .timedOut:
                return String(localized: "连接 Mac 上传诊断日志超时。")
            case .notConnectedToInternet, .dataNotAllowed:
                return String(localized: "当前网络不可用，请检查 Wi-Fi 或蜂窝网络。")
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return String(localized: "暂时无法连接到 Mac，请确认 Mac 在线且网络通畅。")
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .appTransportSecurityRequiresSecureConnection:
                return String(localized: "安全连接校验失败，请检查代理或 VPN 设置。")
            default:
                return String(localized: "网络异常（错误码 \(nsError.code)），未能完成与 Mac 的连接。")
            }
        }
        if let localized = error as? LocalizedError, let description = localized.errorDescription, !description.isEmpty {
            return description
        }
        return String(localized: "上传诊断日志失败，请稍后重试。")
    }
}

public struct DiagnosticsExportResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let path: String
    public let filename: String
    public let sizeBytes: Int
    public let sha256: String
    public let includedFiles: [String]
    public let includedSides: [String]?

    public init(
        ok: Bool,
        path: String,
        filename: String,
        sizeBytes: Int,
        sha256: String,
        includedFiles: [String],
        includedSides: [String]? = nil
    ) {
        self.ok = ok
        self.path = path
        self.filename = filename
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.includedFiles = includedFiles
        self.includedSides = includedSides
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case path
        case filename
        case sizeBytes = "size_bytes"
        case sha256
        case includedFiles = "included_files"
        case includedSides = "included_sides"
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, sizeBytes)), countStyle: .file)
    }
}
