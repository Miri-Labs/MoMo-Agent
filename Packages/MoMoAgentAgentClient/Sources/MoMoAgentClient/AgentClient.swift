import CryptoKit
import Foundation

final class AttachmentUploadOffsetCache: @unchecked Sendable {
    struct Entry: Sendable { var offset: Int; var needsProbe: Bool }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:], order: [String] = []

    func entry(for sha256: String) -> Entry { lock.withLock { entries[sha256] ?? Entry(offset: 0, needsProbe: false) } }

    func set(offset: Int, needsProbe: Bool, for sha256: String) {
        lock.withLock {
            if entries[sha256] == nil {
                order.append(sha256)
                if order.count > 64 { entries.removeValue(forKey: order.removeFirst()) }
            }
            entries[sha256] = Entry(offset: max(0, offset), needsProbe: needsProbe)
        }
    }

    func markNeedsProbe(for sha256: String) { set(offset: entry(for: sha256).offset, needsProbe: true, for: sha256) }
    func remove(_ sha256: String) { lock.withLock { entries.removeValue(forKey: sha256); order.removeAll { $0 == sha256 } } }
}

/// Hot-swappable Mac Backend route endpoint (LAN / Tailscale / E2EE Relay).
public final class RoutedBackendEndpoint: @unchecked Sendable {
    public struct Route: Sendable {
        public let baseURL: URL, transport: (any AgentTransport)?
        public init(baseURL: URL, transport: (any AgentTransport)?) throws {
            try AgentClient.validateEndpoint(baseURL, transport: transport)
            self.baseURL = baseURL; self.transport = transport
        }
    }

    private let lock = NSLock()
    private var current: Route
    let attachmentUploadOffsets = AttachmentUploadOffsetCache()

    public init(baseURL: URL, transport: (any AgentTransport)? = nil) throws {
        self.current = try Route(baseURL: baseURL, transport: transport)
    }

    public var route: Route { lock.withLock { current } }
    public var baseURL: URL { route.baseURL }
    public var transport: (any AgentTransport)? { route.transport }

    public func update(baseURL: URL, transport: (any AgentTransport)?) throws {
        let next = try Route(baseURL: baseURL, transport: transport)
        lock.withLock { current = next }
    }
}

/// Transport only. The caller persists operation/session IDs before submitting.
public struct AgentClient: Sendable {
    public static let maxAttachmentDownloadBytes = 50 * 1024 * 1024
    public static let maxAttachmentUploadBytes = 50 * 1024 * 1024
    public static let resumableAttachmentChunkBytes = 192 * 1024

    public struct UploadedAttachmentReceipt: Codable, Sendable, Equatable {
        public let assetSHA256: String, byteCount: Int, mediaType: String
        enum CodingKeys: String, CodingKey { case assetSHA256 = "asset_sha256", byteCount = "byte_count", mediaType = "media_type" }
    }
    private struct ResumableUploadProgress: Decodable, Sendable {
        let receivedBytes: Int
        enum CodingKeys: String, CodingKey { case receivedBytes = "received_bytes" }
    }
    struct SubmissionFeed: Sendable { let receipt: AgentRun; let events: AsyncThrowingStream<AgentRunEvent, Error> }

    private let endpoint: RoutedBackendEndpoint
    private let credential: String
    private let assistantID: UUID
    private let managedSession: ManagedURLSession
    private var session: URLSession { managedSession.session }

    public var supportsLargePayloads: Bool { !(endpoint.transport is RelayTransport) }

    static func validateEndpoint(_ baseURL: URL, transport: (any AgentTransport)?) throws {
        let host = baseURL.host?.lowercased() ?? ""
        let loopback = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
        let privateRoute = transport?.requiresExclusiveRouting == true && TailnetEndpoint.accepts(baseURL)
        guard baseURL.scheme == "https" || (baseURL.scheme == "http" && loopback) || privateRoute,
              !host.isEmpty, baseURL.user == nil, baseURL.password == nil, baseURL.query == nil, baseURL.fragment == nil else {
            throw AgentClientError.invalidEndpoint
        }
    }

    public init(endpoint: RoutedBackendEndpoint, credential: String, assistantID: UUID, configuration: URLSessionConfiguration? = nil) throws {
        guard !credential.isEmpty, !credential.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentClientError.invalidCredential
        }
        self.endpoint = endpoint; self.credential = credential; self.assistantID = assistantID
        self.managedSession = ManagedURLSession(configuration: configuration)
    }

    public init(baseURL: URL, credential: String, assistantID: UUID, configuration: URLSessionConfiguration? = nil, transport: (any AgentTransport)? = nil) throws {
        try self.init(endpoint: try RoutedBackendEndpoint(baseURL: baseURL, transport: transport),
                      credential: credential, assistantID: assistantID, configuration: configuration)
    }

    static func snakeDecoder() -> JSONDecoder { let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; return d }
    static func snakeEncoder() -> JSONEncoder { let e = JSONEncoder(); e.keyEncodingStrategy = .convertToSnakeCase; e.outputFormatting = .sortedKeys; return e }

    func decode<T: Decodable>(_ type: T.Type, path: [String], method: String = "GET", body: Data? = nil,
                              operationID: UUID? = nil, query: [URLQueryItem] = [], timeout: TimeInterval? = nil,
                              extraHeaders: [String: String] = [:], networkServiceType: URLRequest.NetworkServiceType? = nil,
                              snakeCase: Bool = false) async throws -> T {
        let data = try await request(path: path, method: method, body: body, operationID: operationID, query: query,
                                     timeout: timeout, extraHeaders: extraHeaders, networkServiceType: networkServiceType)
        return try (snakeCase ? Self.snakeDecoder() : JSONDecoder()).decode(type, from: data)
    }

    func post<Body: Encodable, Res: Decodable>(_ type: Res.Type, path: [String], payload: Body, operationID: UUID? = nil,
                                               timeout: TimeInterval? = nil, extraHeaders: [String: String] = [:], snakeCase: Bool = false) async throws -> Res {
        let body = try (snakeCase ? Self.snakeEncoder() : JSONEncoder()).encode(payload)
        return try await decode(type, path: path, method: "POST", body: body, operationID: operationID, timeout: timeout, extraHeaders: extraHeaders, snakeCase: snakeCase)
    }

    func rawDecode<T: Decodable>(_ type: T.Type, path: [String], method: String = "GET", body: Data? = nil,
                                 contentType: String = "application/json", extraHeaders: [String: String] = [:],
                                 query: [URLQueryItem] = [], timeout: TimeInterval = 90, bypassDataChannel: Bool = false,
                                 snakeCase: Bool = true) async throws -> T {
        let data = try await rawRequest(path: path, method: method, body: body, contentType: contentType,
                                        extraHeaders: extraHeaders, query: query, timeout: timeout, bypassDataChannel: bypassDataChannel)
        return try (snakeCase ? Self.snakeDecoder() : JSONDecoder()).decode(type, from: data)
    }

    func postJSON<T: Decodable>(_ type: T.Type, path: [String], json: [String: Any], operationID: UUID? = nil, timeout: TimeInterval? = nil) async throws -> T {
        let body = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        return try await decode(type, path: path, method: "POST", body: body, operationID: operationID, timeout: timeout)
    }

    public func capabilities() async throws -> AgentCapabilities { try await decode(AgentCapabilities.self, path: ["v1", "capabilities"]) }
    public func modelQuota(refresh: Bool = false) async throws -> ModelQuotaSnapshot {
        try await decode(ModelQuotaSnapshot.self, path: ["momo", "v1", "model", "quota"],
                         query: refresh ? [.init(name: "refresh", value: "1")] : [], timeout: 15)
    }
    public func uploadDiagnostics(_ payload: DiagnosticsUploadPayload) async throws -> DiagnosticsUploadResult {
        try await decode(DiagnosticsUploadResult.self, path: ["momo", "v1", "diagnostics", "upload"], method: "POST", body: try JSONEncoder().encode(payload), timeout: 45)
    }
    public func exportDiagnostics(_ payload: DiagnosticsUploadPayload) async throws -> DiagnosticsExportResult {
        try await decode(DiagnosticsExportResult.self, path: ["momo", "v1", "diagnostics", "export"], method: "POST", body: try JSONEncoder().encode(payload), timeout: 30)
    }

    public func desktopFrames() -> AsyncThrowingStream<DesktopPicture, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { cont in
            let worker = Task {
                do {
                    let route = endpoint.route
                    var req = try makeRequest(baseURL: route.baseURL, path: ["desktop", "v1", "frames"])
                    req.setValue("multipart/x-mixed-replace", forHTTPHeaderField: "Accept")
                    let stream = try await openByteStream(req, transport: route.transport)
                    defer { stream.cancel() }
                    guard stream.status == 200 else { throw AgentClientError.http(status: stream.status, code: nil, message: nil, retryAfter: nil) }
                    guard stream.contentType == "multipart/x-mixed-replace" else { throw AgentClientError.invalidResponse }
                    var parser = DesktopJPEGParser()
                    for try await chunk in stream.chunks {
                        try Task.checkCancellation()
                        for pic in try parser.append(chunk) { cont.yield(pic) }
                    }
                    throw URLError(.networkConnectionLost)
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in worker.cancel() }
        }
    }

    func warmSubmission() async throws {
        let route = endpoint.route
        var req = try makeRequest(baseURL: route.baseURL, path: ["v1", "capabilities"])
        req.networkServiceType = .responsiveData; req.timeoutInterval = 5
        if let stream = try await route.transport?.open(req) {
            var size = 0
            for try await chunk in stream.chunks {
                try Task.checkCancellation(); size += chunk.count
                guard size <= 256 * 1024 else { throw AgentClientError.responseTooLarge }
            }
        } else {
            guard route.transport?.requiresExclusiveRouting != true else { throw URLError(.notConnectedToInternet) }
            _ = try await session.data(for: req, delegate: NoRedirects.shared)
        }
    }

    public func submit(input: String, sessionID: String, operationID: UUID) async throws -> AgentRun {
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !sessionID.isEmpty else { throw AgentClientError.invalidInput }
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        return try await decode(AgentRun.self, path: ["v1", "runs"], method: "POST",
                                body: try enc.encode(Submission(input: input, sessionID: sessionID)), operationID: operationID)
    }

    public func run(id: String) async throws -> AgentRun { try await decode(AgentRun.self, path: ["v1", "runs", id]) }
    public func requestStop(runID: String) async throws { _ = try await request(path: ["v1", "runs", runID, "stop"], method: "POST", body: Data("{}".utf8)) }

    public func uploadConversationAttachment(_ data: Data, mediaType: String, filename: String, operationID: UUID,
                                             timeout: TimeInterval? = nil, resumable: Bool = false,
                                             probeServerOffsetFirst: Bool = false,
                                             chunkSize: Int = AgentClient.resumableAttachmentChunkBytes,
                                             onProgress: (@Sendable (_ receivedBytes: Int, _ totalBytes: Int) -> Void)? = nil) async throws -> UploadedAttachmentReceipt {
        guard !data.isEmpty, data.count <= Self.maxAttachmentUploadBytes,
              !mediaType.isEmpty, !mediaType.unicodeScalars.contains(where: { $0.value < 32 }) else { throw AgentClientError.invalidInput }
        let safe = String((filename.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "attachment").prefix(256))
        if resumable {
            return try await uploadResumable(data, mediaType: mediaType, safeFilename: safe, operationID: operationID,
                                             timeout: timeout, probeServerOffsetFirst: probeServerOffsetFirst, chunkSize: chunkSize,
                                             onProgress: onProgress)
        }
        onProgress?(0, data.count)
        let resolvedTimeout = timeout ?? min(300, max(60, 30 + TimeInterval(data.count) / (64 * 1024)))
        let resp = try await rawRequest(path: ["momo", "v1", "conversation", "attachments"], method: "POST", body: data, contentType: mediaType,
                                        extraHeaders: ["Idempotency-Key": operationID.uuidString.lowercased(), "X-MoMo-Filename": safe], timeout: resolvedTimeout, bypassDataChannel: true)
        let receipt = try JSONDecoder().decode(UploadedAttachmentReceipt.self, from: resp)
        guard receipt.assetSHA256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil, receipt.byteCount == data.count else {
            throw AgentClientError.invalidResponse
        }
        onProgress?(data.count, data.count)
        return receipt
    }

    private func uploadResumable(_ data: Data, mediaType: String, safeFilename: String, operationID: UUID,
                                 timeout: TimeInterval?, probeServerOffsetFirst: Bool, chunkSize: Int,
                                 onProgress: (@Sendable (_ receivedBytes: Int, _ totalBytes: Int) -> Void)?) async throws -> UploadedAttachmentReceipt {
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let step = max(16 * 1024, min(chunkSize, 4 * 1024 * 1024))
        let chunkTimeout = timeout ?? min(90, max(35, 20 + TimeInterval(step) / (16 * 1024)))
        let total = data.count, cached = endpoint.attachmentUploadOffsets.entry(for: sha)
        var offset = min(cached.offset, total), needsProbe = cached.needsProbe || (probeServerOffsetFirst && offset == 0 && total > step)
        var conflictSeeks = 0, digestRetries = 0
        if offset > 0 { onProgress?(offset, total) }

        while true {
            try Task.checkCancellation()
            let probe = needsProbe || offset >= total
            let sendOffset = probe ? 0 : offset
            let body = probe ? Data() : Data(data[offset..<min(total, offset + step)])
            let headers = [
                "Idempotency-Key": "\(operationID.uuidString.lowercased())-\(probe ? "probe" : String(sendOffset))",
                "X-MoMo-Filename": safeFilename, "X-MoMo-Upload-SHA256": sha,
                "X-MoMo-Upload-Offset": String(sendOffset), "X-MoMo-Upload-Total": String(total),
            ]
            let res: (data: Data, status: Int, retryAfter: String?, etag: String?)
            do {
                res = try await sendRaw(path: ["momo", "v1", "conversation", "attachments"], method: "POST", body: body,
                                        contentType: mediaType, extraHeaders: headers, timeout: probe ? min(30, chunkTimeout) : chunkTimeout, bypassDataChannel: true)
            } catch {
                if !probe { endpoint.attachmentUploadOffsets.markNeedsProbe(for: sha) }
                throw error
            }
            switch res.status {
            case 200:
                let r = try JSONDecoder().decode(UploadedAttachmentReceipt.self, from: res.data)
                guard r.assetSHA256 == sha, r.byteCount == total else { throw AgentClientError.invalidResponse }
                endpoint.attachmentUploadOffsets.remove(sha)
                onProgress?(total, total)
                return r
            case 202:
                let p = try JSONDecoder().decode(ResumableUploadProgress.self, from: res.data)
                guard p.receivedBytes >= (probe ? 0 : offset + 1), p.receivedBytes < total else { throw AgentClientError.invalidResponse }
                offset = p.receivedBytes; needsProbe = false; if !probe { conflictSeeks = 0 }
                endpoint.attachmentUploadOffsets.set(offset: offset, needsProbe: false, for: sha)
                onProgress?(offset, total)
            case 409:
                guard let p = try? JSONDecoder().decode(ResumableUploadProgress.self, from: res.data),
                      (0...total).contains(p.receivedBytes), conflictSeeks < 4 else {
                    throw Self.httpError(status: res.status, data: res.data, retryAfter: res.retryAfter)
                }
                conflictSeeks += 1; offset = p.receivedBytes; needsProbe = (offset >= total)
                endpoint.attachmentUploadOffsets.set(offset: min(offset, total), needsProbe: needsProbe, for: sha)
                onProgress?(min(offset, total), total)
            default:
                let err = Self.httpError(status: res.status, data: res.data, retryAfter: res.retryAfter)
                if case AgentClientError.http(400, "digest_mismatch", _, _) = err {
                    endpoint.attachmentUploadOffsets.remove(sha)
                    if digestRetries < 1 {
                        digestRetries += 1; offset = 0; needsProbe = false; conflictSeeks = 0
                        onProgress?(0, total)
                        continue
                    }
                }
                throw err
            }
        }
    }

    public func conversationAttachment(sha256: String, timeout: TimeInterval = 180) async throws -> Data {
        guard sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { throw AgentClientError.invalidInput }
        return try await request(path: ["momo", "v1", "conversation", "attachments", sha256], timeout: timeout, maxResponseBytes: Self.maxAttachmentDownloadBytes, bypassDataChannel: true)
    }

    public func streamConversationAttachment(
        sha256: String,
        range: ClosedRange<Int64>? = nil,
        timeout: TimeInterval = 180
    ) async throws -> AgentByteStream {
        guard sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { throw AgentClientError.invalidInput }
        if let range, range.lowerBound < 0 { throw AgentClientError.invalidInput }
        let route = endpoint.route
        var req = try makeRequest(baseURL: route.baseURL, path: ["momo", "v1", "conversation", "attachments", sha256], method: "GET")
        req.timeoutInterval = timeout
        if let range {
            req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        let stream = try await openByteStream(req, transport: route.transport)
        guard stream.status == 200 || stream.status == 206 else {
            var errData = Data()
            for try await chunk in stream.chunks {
                errData.append(chunk.prefix(max(0, 65_536 - errData.count)))
                if errData.count >= 65_536 { break }
            }
            stream.cancel()
            throw Self.httpError(status: stream.status, data: errData, retryAfter: stream.retryAfter)
        }
        return stream
    }

    func request(path: [String], method: String = "GET", body: Data? = nil, operationID: UUID? = nil,
                 query: [URLQueryItem] = [], timeout: TimeInterval? = nil, extraHeaders: [String: String] = [:],
                 networkServiceType: URLRequest.NetworkServiceType? = nil,
                 maxResponseBytes: Int = 8 * 1024 * 1024, bypassDataChannel: Bool = false) async throws -> Data {
        let res = try await sendRaw(path: path, method: method, body: body, operationID: operationID,
                                    extraHeaders: extraHeaders, query: query, timeout: timeout,
                                    networkServiceType: networkServiceType, maxResponseBytes: maxResponseBytes,
                                    bypassDataChannel: bypassDataChannel, capNonExclusiveBody: false)
        guard (200..<300).contains(res.status) else { throw Self.httpError(status: res.status, data: res.data, retryAfter: res.retryAfter) }
        return res.data
    }

    func rawRequest(path: [String], method: String = "GET", body: Data? = nil, contentType: String = "application/json",
                    extraHeaders: [String: String] = [:], query: [URLQueryItem] = [], timeout: TimeInterval = 90,
                    bypassDataChannel: Bool = false) async throws -> Data {
        let res = try await sendRaw(path: path, method: method, body: body, contentType: contentType,
                                    extraHeaders: extraHeaders, query: query, timeout: timeout,
                                    bypassDataChannel: bypassDataChannel, capNonExclusiveBody: true)
        guard (200..<300).contains(res.status) else { throw Self.httpError(status: res.status, data: res.data, retryAfter: res.retryAfter) }
        return res.data
    }

    func sendRaw(path: [String], method: String = "GET", body: Data? = nil, operationID: UUID? = nil,
                 contentType: String? = nil, extraHeaders: [String: String] = [:], query: [URLQueryItem] = [],
                 timeout: TimeInterval? = nil, networkServiceType: URLRequest.NetworkServiceType? = nil,
                 maxResponseBytes: Int = 8 * 1024 * 1024,
                 bypassDataChannel: Bool = false, capNonExclusiveBody: Bool = true) async throws -> (data: Data, status: Int, retryAfter: String?, etag: String?) {
        let route = endpoint.route
        var req = try makeRequest(baseURL: route.baseURL, path: path, method: method, body: body, operationID: operationID, query: query)
        if let timeout { req.timeoutInterval = timeout }
        if let networkServiceType { req.networkServiceType = networkServiceType }
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        extraHeaders.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        let useTransport = route.transport.map { $0.requiresExclusiveRouting || (!bypassDataChannel && (!capNonExclusiveBody || (body?.count ?? 0) <= 24 * 1024)) } ?? false
        if useTransport, let stream = try await route.transport?.open(req) {
            var received = Data()
            for try await chunk in stream.chunks {
                try Task.checkCancellation()
                guard received.count + chunk.count <= maxResponseBytes else { throw AgentClientError.responseTooLarge }
                received.append(chunk)
            }
            return (received, stream.status, stream.retryAfter, stream.etag)
        }
        guard route.transport?.requiresExclusiveRouting != true else { throw URLError(.notConnectedToInternet) }
        defer { _ = managedSession }
        let (data, response) = try await session.data(for: req, delegate: NoRedirects.shared)
        guard let http = response as? HTTPURLResponse else { throw AgentClientError.invalidResponse }
        guard data.count <= maxResponseBytes else { throw AgentClientError.responseTooLarge }
        return (data, http.statusCode, http.value(forHTTPHeaderField: "Retry-After"), http.value(forHTTPHeaderField: "ETag"))
    }

    private func openByteStream(_ req: URLRequest, transport: (any AgentTransport)?) async throws -> AgentByteStream {
        if let routed = try await transport?.open(req) { return routed }
        guard transport?.requiresExclusiveRouting != true else { throw URLError(.notConnectedToInternet) }
        return try await AgentHTTPStream.open(req, configuration: session.configuration)
    }

    static func httpError(status: Int, data: Data, retryAfter: String?) -> AgentClientError {
        let failure = try? JSONDecoder().decode(FailureEnvelope.self, from: data)
        return .http(status: status, code: failure?.error.code, message: failure?.error.message, retryAfter: retryDelay(retryAfter))
    }

    public func authorizedURLRequest(path: [String], query: [URLQueryItem] = []) throws -> URLRequest {
        try makeRequest(baseURL: endpoint.baseURL, path: path, method: "GET", query: query)
    }

    func submitMessageFeed(input: String, operationID: UUID, targetRunID: String?, generation: Int?, workID: String?,
                           attachments: [AgentAttachment]? = nil, replyTo: ChatReplyReference? = nil) async throws -> SubmissionFeed {
        let route = endpoint.route
        let body = try messageBody(input: input, operationID: operationID, targetRunID: targetRunID, generation: generation, workID: workID, attachments: attachments, replyTo: replyTo)
        let req = try makeRequest(baseURL: route.baseURL, path: ["momo", "v1", "conversation", "messages"], method: "POST", body: body)
        let feed: AsyncThrowingStream<AgentRunEvent, Error> = decodedEvents(for: req, transport: route.transport)
        for try await event in feed {
            guard event.event == "run.accepted", let receipt = event.receipt, !receipt.runID.isEmpty, receipt.runID == event.runID else {
                throw AgentClientError.invalidResponse
            }
            return SubmissionFeed(receipt: receipt, events: feed)
        }
        throw AgentClientError.invalidResponse
    }

    public func observe(runID: String, after sequence: Int?, receive: @Sendable (AgentRunEvent) async throws -> Void) async throws {
        let route = endpoint.route
        var req = try makeRequest(baseURL: route.baseURL, path: ["v1", "runs", runID, "events"])
        if let sequence { req.setValue(String(sequence), forHTTPHeaderField: "Last-Event-ID") }
        let stream: AsyncThrowingStream<AgentRunEvent, Error> = decodedEvents(for: req, transport: route.transport)
        for try await event in stream {
            guard event.runID == runID else { throw AgentClientError.invalidResponse }
            try await receive(event)
        }
    }

    func conversationEvents(after cursor: Int, includeDomains: Bool = false, idleTimeout: TimeInterval = 45) throws -> AsyncThrowingStream<ConversationEvent, Error> {
        let route = endpoint.route
        var query = [URLQueryItem(name: "after", value: String(cursor))]
        if includeDomains { query.append(.init(name: "domains", value: "1")) }
        var req = try makeRequest(baseURL: route.baseURL, path: ["momo", "v1", "conversation", "subscribe"], query: query)
        req.networkServiceType = .responsiveData; req.timeoutInterval = idleTimeout
        return decodedEvents(for: req, transport: route.transport, idleTimeout: idleTimeout, frameLimit: 8 * 1024 * 1024)
    }

    private func decodedEvents<Event: Decodable & Sendable>(for original: URLRequest, transport: (any AgentTransport)?,
                                                            idleTimeout: TimeInterval = 45, frameLimit: Int = 512 * 1024) -> AsyncThrowingStream<Event, Error> {
        var req = original; req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let eventReq = req
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(128)) { cont in
            let worker = Task {
                do {
                    let activity = StreamActivity()
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            var parser = SSEFrameParser(maximumBytes: frameLimit)
                            func consume(_ byte: UInt8) throws {
                                try Task.checkCancellation()
                                if let data = try parser.append(byte), case .dropped = cont.yield(try JSONDecoder().decode(Event.self, from: data)) {
                                    throw AgentClientError.responseTooLarge
                                }
                            }
                            if let stream = try await transport?.open(eventReq) {
                                guard stream.status == 200 else { throw AgentClientError.http(status: stream.status, code: nil, message: nil, retryAfter: Self.retryDelay(stream.retryAfter)) }
                                guard stream.contentType == "text/event-stream" else { throw AgentClientError.invalidResponse }
                                for try await chunk in stream.chunks { activity.touch(); for b in chunk { try consume(b) } }
                            } else {
                                guard transport?.requiresExclusiveRouting != true else { throw URLError(.notConnectedToInternet) }
                                defer { _ = managedSession }
                                let (bytes, response) = try await session.bytes(for: eventReq, delegate: NoRedirects.shared)
                                guard let http = response as? HTTPURLResponse else { throw AgentClientError.invalidResponse }
                                guard http.statusCode == 200 else {
                                    throw AgentClientError.http(status: http.statusCode, code: nil, message: nil, retryAfter: Self.retryDelay(http.value(forHTTPHeaderField: "Retry-After")))
                                }
                                guard http.mimeType == "text/event-stream" else { throw AgentClientError.invalidResponse }
                                var n = 0
                                for try await b in bytes { n += 1; if b == 10 || n >= 4096 { activity.touch(); n = 0 }; try consume(b) }
                            }
                        }
                        group.addTask {
                            while !Task.isCancelled {
                                let rem = idleTimeout - activity.idle
                                if rem <= 0 { throw URLError(.timedOut) }
                                try await Task.sleep(for: .seconds(max(1.0, rem)))
                                if activity.idle >= idleTimeout { throw URLError(.timedOut) }
                            }
                        }
                        defer { group.cancelAll() }
                        try await group.next()
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in worker.cancel() }
        }
    }

    public static func retryDelay(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = Double(value), seconds.isFinite { return min(3600, max(0, seconds)) }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return f.date(from: value).map { min(3600, max(0, $0.timeIntervalSince(now))) }
    }

    private func makeRequest(baseURL: URL, path: [String], method: String = "GET", body: Data? = nil,
                             operationID: UUID? = nil, query: [URLQueryItem] = []) throws -> URLRequest {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw AgentClientError.invalidInput }
        let suffix = path.map { $0.addingPercentEncoding(withAllowedCharacters: safe)! }.joined(separator: "/")
        let prefix = baseURL.absoluteString.hasSuffix("/") ? baseURL.absoluteString : baseURL.absoluteString + "/"
        guard let url = URL(string: prefix + suffix), var comp = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw AgentClientError.invalidEndpoint }
        if !query.isEmpty { comp.queryItems = query }
        guard let target = comp.url else { throw AgentClientError.invalidEndpoint }
        var req = URLRequest(url: target)
        req.httpMethod = method; req.httpBody = body; req.timeoutInterval = 30; req.cachePolicy = .reloadIgnoringLocalCacheData
        if (method == "POST" && (path == ["momo", "v1", "conversation", "messages"] || path == ["v1", "runs"])) || path.last == "events" {
            req.networkServiceType = .responsiveData
        }
        if path.first == "desktop" {
            req.timeoutInterval = path.starts(with: ["desktop", "v2"]) ? 12 : 8
            req.networkServiceType = (path.last == "frames" || path.last == "frame") ? .responsiveAV : .responsiveData
        }
        req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("momo:\(assistantID.uuidString.lowercased())", forHTTPHeaderField: "X-MoMo-Session-Key")
        req.setValue(Self.preferredAppLanguageHeader, forHTTPHeaderField: "X-MoMo-Language")
        if let operationID { req.setValue(operationID.uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key") }
        return req
    }

    private static let preferredAppLanguageHeader: String = {
        for id in Bundle.main.preferredLocalizations + Locale.preferredLanguages {
            switch id.replacingOccurrences(of: "_", with: "-").lowercased().split(separator: "-").first {
            case "zh": return "zh-Hans"
            case "en": return "en"
            case "ja": return "ja"
            case "ko": return "ko"
            default: continue
            }
        }
        return "en"
    }()
}

private struct Submission: Encodable {
    let input: String, sessionID: String
    enum CodingKeys: String, CodingKey { case input, sessionID = "session_id" }
}
private struct FailureEnvelope: Decodable { struct Failure: Decodable { let code: String?, message: String? }; let error: Failure }

final class ManagedURLSession: Sendable {
    static let sharedEphemeral = URLSession(configuration: .ephemeral)
    let session: URLSession
    private let ownsSession: Bool
    init(configuration: URLSessionConfiguration?) {
        self.session = configuration.map { URLSession(configuration: $0) } ?? Self.sharedEphemeral
        self.ownsSession = configuration != nil
    }
    deinit { if ownsSession { session.finishTasksAndInvalidate() } }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirects()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

private final class StreamActivity: @unchecked Sendable {
    private let lock = NSLock(); private var last = ContinuousClock.now
    func touch() { lock.withLock { last = ContinuousClock.now } }
    var idle: TimeInterval {
        let d = lock.withLock { last.duration(to: .now) }
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}
