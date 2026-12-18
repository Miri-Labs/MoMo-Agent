import CryptoKit
import Foundation

/// Privacy-safe direct diagnostics uploader used by iOS when the paired Mac is unreachable
/// (for example after an `NSURLErrorDomain -1005` link drop or before Mac pairing completes).
///
/// Privacy invariants (matching `diagnostics_bundle.py`):
/// - Strictly allowlisted metadata only: app version/build, sanitized client connection state,
///   user note, sanitized Mac failure domain/code, and bounded `network-timing.json`.
/// - Never includes transcripts, chat text, memory notes, credentials, or raw URLs/paths.
/// - Disables HTTP redirects and uploads only to HTTPS (or loopback HTTP in unit tests).
public enum DirectDiagnosticsUploader {
    public static let defaultGatewayURL = URL(string: "https://diag.momoagent.im")!
    public static let maxBundleBytes = 3_500_000
    public static let maxNetworkTimingBytes = 256 * 1024

    public static func validateGatewayURL(_ url: URL) throws -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            throw AgentClientError.invalidEndpoint
        }
        let isLoopback = scheme == "http" && (host == "127.0.0.1" || host == "localhost")
        guard (scheme == "https" || isLoopback),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            throw AgentClientError.invalidEndpoint
        }
        var normalized = components
        normalized.path = ""
        guard let result = normalized.url else { throw AgentClientError.invalidEndpoint }
        return result
    }

    /// Builds a privacy-safe diagnostic `.zip` containing only client-side metadata and optional
    /// bounded `network-timing.json` telemetry.
    public static func buildZipArchive(
        payload: DiagnosticsUploadPayload,
        networkTimingJSON: Data? = nil,
        macFailure: Error? = nil,
        now: Date = Date()
    ) throws -> (zipData: Data, sha256: String, includedFiles: [String]) {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let generatedAt = iso.string(from: now)

        var entries: [(name: String, data: Data)] = []
        var optionalTiming: Data?
        if let timing = networkTimingJSON, !timing.isEmpty, timing.count <= maxNetworkTimingBytes {
            optionalTiming = timing
        }

        func buildSummary(extraFiles: [(name: String, data: Data)]) throws -> Data {
            var clientContext: [String: Any] = [
                "platform": "\(payload.platform)-direct"
            ]
            if let v = payload.clientVersion, !v.isEmpty { clientContext["client_version"] = String(v.prefix(32)) }
            if let b = payload.clientBuild, !b.isEmpty { clientContext["client_build"] = String(b.prefix(32)) }
            if let n = payload.note, !n.isEmpty { clientContext["note"] = String(n.prefix(280)) }

            var summary: [String: Any] = [
                "schema_version": 1,
                "upload_scope": "ios-direct-fallback",
                "generated_at_utc": generatedAt,
                "client_context": clientContext,
                "included_files": extraFiles.map { ["name": $0.name, "uncompressed_bytes": $0.data.count] },
            ]
            if let diag = payload.clientDiagnostics, !diag.isEmpty {
                var sanitizedDiag: [String: String] = [:]
                for (k, v) in diag {
                    sanitizedDiag[String(k.prefix(64))] = String(v.prefix(240))
                }
                summary["client_diagnostics"] = sanitizedDiag
            }
            if let macFailure {
                summary["mac_upload_failure"] = sanitizedErrorSummary(macFailure)
            }
            let json = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
            return json + Data("\n".utf8)
        }

        if let timing = optionalTiming {
            entries.append(("logs/network-timing.json", timing))
        }
        var summaryData = try buildSummary(extraFiles: entries)
        var allEntries: [(name: String, data: Data)] = [("summary.json", summaryData)] + entries
        var zipData = MinimalZipArchive.encode(entries: allEntries)
        if zipData.count > maxBundleBytes && !entries.isEmpty {
            entries.removeAll()
            summaryData = try buildSummary(extraFiles: [])
            allEntries = [("summary.json", summaryData)]
            zipData = MinimalZipArchive.encode(entries: allEntries)
        }
        let digest = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
        return (zipData, digest, allEntries.map(\.name))
    }

    public static func upload(
        payload: DiagnosticsUploadPayload,
        networkTimingJSON: Data? = nil,
        macFailure: Error? = nil,
        gatewayURL: URL = defaultGatewayURL,
        configuration: URLSessionConfiguration? = nil,
        timeout: TimeInterval = 30
    ) async throws -> DiagnosticsUploadResult {
        let baseURL = try validateGatewayURL(gatewayURL)
        let built = try buildZipArchive(
            payload: payload,
            networkTimingJSON: networkTimingJSON,
            macFailure: macFailure
        )
        guard built.zipData.count <= maxBundleBytes else {
            throw AgentClientError.http(
                status: 413,
                code: "payload_too_large",
                message: String(localized: "诊断日志压缩包过大，请稍后重试。"),
                retryAfter: nil
            )
        }

        let endpoint = baseURL.appendingPathComponent("v1").appendingPathComponent("bundles")
        let appVer = (payload.clientVersion?.isEmpty == false ? payload.clientVersion! : "unknown")
        let appBuild = (payload.clientBuild?.isEmpty == false ? payload.clientBuild! : "0")
        let platformLabel = "\(payload.platform)-direct"

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = built.zipData
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        request.setValue("MoMoAgent/\(appVer) (\(platformLabel))", forHTTPHeaderField: "User-Agent")
        request.setValue("\(appVer) (\(appBuild))", forHTTPHeaderField: "X-MoMo-App-Version")
        request.setValue(platformLabel, forHTTPHeaderField: "X-MoMo-Platform")
        if let note = payload.note, !note.isEmpty {
            let encoded = percentEncodeNote(note)
            if !encoded.isEmpty {
                request.setValue(encoded, forHTTPHeaderField: "X-MoMo-Note")
            }
        }

        let managed = ManagedURLSession(configuration: configuration)
        defer { _ = managed }

        let (data, response) = try await performWithRetry(request: request, session: managed.session)
        let status = response.statusCode
        guard status == 200 || status == 201 else {
            throw mappedGatewayHTTPError(status: status)
        }

        struct GatewayResponse: Decodable {
            let id: String?
            let created_at: String?
            let expires_at: String?
            let sha256: String?
            let size_bytes: Int?
        }

        guard let decoded = try? JSONDecoder().decode(GatewayResponse.self, from: data),
              let bundleID = decoded.id?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else {
            throw AgentClientError.http(
                status: 502,
                code: "invalid_response",
                message: String(localized: "诊断服务未返回有效的诊断码，请稍后重试。"),
                retryAfter: nil
            )
        }

        let iso = ISO8601DateFormatter()
        let uploadedAt = decoded.created_at ?? iso.string(from: Date())
        let notice = String(localized: "已直接从手机上传诊断日志（本次未连上 Mac，含手机端连接与状态日志），请将上方诊断码发给开发者排查。")
        return DiagnosticsUploadResult(
            ok: true,
            bundleID: bundleID,
            uploadedAt: uploadedAt,
            expiresAt: decoded.expires_at ?? "",
            sizeBytes: decoded.size_bytes ?? built.zipData.count,
            sha256: decoded.sha256 ?? built.sha256,
            includedFiles: built.includedFiles,
            gateway: baseURL.absoluteString,
            partialNotice: notice
        )
    }

    private static func performWithRetry(
        request: URLRequest,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                let (data, response) = try await session.data(for: request, delegate: NoRedirects.shared)
                guard let http = response as? HTTPURLResponse else {
                    throw AgentClientError.invalidResponse
                }
                return (data, http)
            } catch {
                if AgentTransportFailure.isCancelled(error) { throw error }
                lastError = error
                let nsError = error as NSError
                let retryable = nsError.domain == NSURLErrorDomain && [
                    URLError.Code.networkConnectionLost,
                    .cannotConnectToHost,
                    .timedOut,
                ].contains(URLError.Code(rawValue: nsError.code))
                if attempt == 0 && retryable {
                    try await Task.sleep(for: .milliseconds(350))
                    continue
                }
                throw error
            }
        }
        throw lastError ?? URLError(.networkConnectionLost)
    }

    private static func mappedGatewayHTTPError(status: Int) -> AgentClientError {
        switch status {
        case 429:
            return .http(status: 429, code: "rate_limited", message: String(localized: "上传过于频繁，请稍后再试。"), retryAfter: nil)
        case 413:
            return .http(status: 413, code: "payload_too_large", message: String(localized: "诊断包超出服务器大小限制，请稍后重试。"), retryAfter: nil)
        case 503:
            return .http(status: 503, code: "service_unavailable", message: String(localized: "诊断接收服务暂未就绪，请稍后再试。"), retryAfter: nil)
        default:
            return .http(status: 502, code: "http_error", message: String(localized: "上传失败（HTTP \(status)），请稍后重试。"), retryAfter: nil)
        }
    }

    private static func percentEncodeNote(_ raw: String) -> String {
        let trimmed = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(280))
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_.,:;!?()/"))
        return trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    /// Captures strictly safe domain/code identifiers for a Mac link failure without leaking URLs or tokens.
    static func sanitizedErrorSummary(_ error: Error) -> [String: String] {
        if case let AgentClientError.http(status, code, _, _) = error {
            return ["kind": "http", "status": String(status), "code": code ?? "unknown"]
        }
        if let relayError = error as? RelayError {
            return ["kind": "relay", "code": String(describing: relayError)]
        }
        let nsError = error as NSError
        let allowedDomains: Set<String> = [
            NSURLErrorDomain, NSPOSIXErrorDomain, NSCocoaErrorDomain,
            "kCFErrorDomainCFNetwork", "kCFErrorDomainNetwork"
        ]
        let domain = allowedDomains.contains(nsError.domain) ? nsError.domain : "other"
        return ["kind": "transport", "domain": domain, "code": String(nsError.code)]
    }
}

/// Minimal standards-compliant ZIP archive encoder (method 0 / STORE + IEEE CRC-32).
enum MinimalZipArchive {
    private static let crc32Table: [UInt32] = {
        (0..<256).map { index in
            var c = UInt32(index)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    static func encode(entries: [(name: String, data: Data)]) -> Data {
        var archive = Data()
        var centralDirectory = Data()
        var entryCount: UInt16 = 0

        for (rawName, content) in entries {
            guard entryCount < UInt16.max else { break }
            let nameData = Data(rawName.utf8)
            guard nameData.count <= Int(UInt16.max), content.count <= Int(UInt32.max) else { continue }
            let localHeaderOffset = UInt32(archive.count)
            let checksum = crc32(content)
            let size = UInt32(content.count)
            let nameLen = UInt16(nameData.count)

            // Local file header (PK\x03\x04)
            archive.appendLE32(0x04034b50)
            archive.appendLE16(20)      // version needed: 2.0
            archive.appendLE16(0x0800)  // UTF-8 filename flag
            archive.appendLE16(0)       // compression method: STORE
            archive.appendLE16(0)       // mod time
            archive.appendLE16(0)       // mod date
            archive.appendLE32(checksum)
            archive.appendLE32(size)
            archive.appendLE32(size)
            archive.appendLE16(nameLen)
            archive.appendLE16(0)       // extra field length
            archive.append(nameData)
            archive.append(content)

            // Central directory header (PK\x01\x02)
            centralDirectory.appendLE32(0x02014b50)
            centralDirectory.appendLE16(20)      // version made by
            centralDirectory.appendLE16(20)      // version needed
            centralDirectory.appendLE16(0x0800)  // UTF-8 filename flag
            centralDirectory.appendLE16(0)       // compression method: STORE
            centralDirectory.appendLE16(0)       // mod time
            centralDirectory.appendLE16(0)       // mod date
            centralDirectory.appendLE32(checksum)
            centralDirectory.appendLE32(size)
            centralDirectory.appendLE32(size)
            centralDirectory.appendLE16(nameLen)
            centralDirectory.appendLE16(0)       // extra length
            centralDirectory.appendLE16(0)       // comment length
            centralDirectory.appendLE16(0)       // disk number start
            centralDirectory.appendLE16(0)       // internal file attrs
            centralDirectory.appendLE32(0)       // external file attrs
            centralDirectory.appendLE32(localHeaderOffset)
            centralDirectory.append(nameData)

            entryCount += 1
        }

        let centralOffset = UInt32(archive.count)
        let centralSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of central directory record (PK\x05\x06)
        archive.appendLE32(0x06054b50)
        archive.appendLE16(0)             // disk number
        archive.appendLE16(0)             // central dir start disk
        archive.appendLE16(entryCount)
        archive.appendLE16(entryCount)
        archive.appendLE32(centralSize)
        archive.appendLE32(centralOffset)
        archive.appendLE16(0)             // comment length

        return archive
    }
}

private extension Data {
    mutating func appendLE16(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE32(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
