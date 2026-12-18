import Foundation

public struct DiagnosticsUploadPayload: Encodable, Equatable, Sendable {
    public let note: String?
    public let platform: String
    public let clientVersion: String?
    public let clientBuild: String?
    public let clientDiagnostics: [String: String]?

    public init(
        note: String? = nil,
        platform: String,
        clientVersion: String? = nil,
        clientBuild: String? = nil,
        clientDiagnostics: [String: String]? = nil
    ) {
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = (trimmedNote?.isEmpty == false) ? String(trimmedNote!.prefix(280)) : nil
        self.platform = platform
        self.clientVersion = clientVersion
        self.clientBuild = clientBuild
        self.clientDiagnostics = (clientDiagnostics?.isEmpty == false) ? clientDiagnostics : nil
    }

    enum CodingKeys: String, CodingKey {
        case note
        case platform
        case clientVersion = "client_version"
        case clientBuild = "client_build"
        case clientDiagnostics = "client_diagnostics"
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
    /// Optional human-readable notice when only a partial scope was uploaded
    /// (for example, direct iPhone-only fallback when the paired Mac was unreachable).
    public let partialNotice: String?

    public init(
        ok: Bool,
        bundleID: String,
        uploadedAt: String,
        expiresAt: String,
        sizeBytes: Int,
        sha256: String,
        includedFiles: [String],
        gateway: String,
        partialNotice: String? = nil
    ) {
        self.ok = ok
        self.bundleID = bundleID
        self.uploadedAt = uploadedAt
        self.expiresAt = expiresAt
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.includedFiles = includedFiles
        self.gateway = gateway
        self.partialNotice = partialNotice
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
        case partialNotice = "partial_notice"
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, sizeBytes)), countStyle: .file)
    }
}

public enum DiagnosticsUploadErrorFormatting {
    /// Returns true when a failure from the Mac upload endpoint indicates that the Mac
    /// could not be reached (as opposed to the remote diagnostics gateway rejecting the upload),
    /// so iOS may retry after reconnecting or fall back to uploading phone diagnostics directly.
    public static func shouldFallbackToDirectUpload(after error: Error) -> Bool {
        if AgentTransportFailure.isCancelled(error) { return false }
        if AgentTransportFailure.isSocketOrLinkFailure(error) { return true }
        if AgentTransportFailure.isConfigurationFailure(error) { return true }
        if error is any TransientTransportError { return true }
        if case let AgentClientError.http(status, code, _, _) = error {
            if status == 503 && (code == "unavailable" || code == nil) { return true }
            if status == 408 && code == "request_timeout" { return true }
            if status == 502 && code == "unavailable" { return true }
            return false
        }
        return false
    }

    /// Formats transport and HTTP errors into clear, actionable user-facing copy instead of raw
    /// CFNetwork / `NSURLErrorDomain` codes such as `-1005`.
    public static func message(for error: Error) -> String {
        if case let AgentClientError.http(_, _, message, _) = error, let message, !message.isEmpty {
            return message
        }
        if let relayError = error as? RelayError {
            return relayError.localizedDescription
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: nsError.code) {
            case .networkConnectionLost:
                return String(localized: "网络连接中断，未能完成上传。请确认网络通畅后重试，或直接在 Mac「设置 → 高级与诊断」上传。")
            case .timedOut:
                return String(localized: "上传诊断日志超时，请稍后重试，或直接在 Mac「设置 → 高级与诊断」上传。")
            case .notConnectedToInternet, .dataNotAllowed:
                return String(localized: "当前网络不可用，请检查 Wi-Fi 或蜂窝网络后重试。")
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return String(localized: "暂时无法连接诊断服务，请检查网络或代理设置后重试。")
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .appTransportSecurityRequiresSecureConnection:
                return String(localized: "安全连接校验失败，请检查代理或 VPN 设置后重试。")
            default:
                return String(localized: "网络异常（错误码 \(nsError.code)），未能完成上传，请稍后重试。")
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

    public init(
        ok: Bool,
        path: String,
        filename: String,
        sizeBytes: Int,
        sha256: String,
        includedFiles: [String]
    ) {
        self.ok = ok
        self.path = path
        self.filename = filename
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.includedFiles = includedFiles
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case path
        case filename
        case sizeBytes = "size_bytes"
        case sha256
        case includedFiles = "included_files"
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, sizeBytes)), countStyle: .file)
    }
}
