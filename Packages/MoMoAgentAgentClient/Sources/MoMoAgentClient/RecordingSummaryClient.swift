import Foundation

public struct RemoteSummaryReceipt: Codable, Sendable, Equatable {
    public let id: String
    public let revision: String
    public let state: String
    public let text: String?
    public let error: String?
    public let retry_at: TimeInterval?

    public init(id: String, revision: String, text: String) {
        self.id = id
        self.revision = revision
        self.state = "done"
        self.text = text
        self.error = nil
        self.retry_at = nil
    }
}

public struct CompletedRecordingSummary: Decodable, Sendable {
    public let id: String
    public let text: String
    public let finished: TimeInterval?
    public let sessionID: String?
    public let firstSpanID: String?
    public let windowID: String?
    public let windowEndAt: TimeInterval?

    private enum CodingKeys: String, CodingKey {
        case id, text, finished
        case sessionID = "session_id"
        case firstSpanID = "first_span_id"
        case windowID = "window_id"
        case windowEndAt = "window_end_at"
    }
}

public struct CompletedRecordingSummaryFeedItem: Codable, Sendable, Equatable {
    public let id: String
    public let fingerprint: String
    public let text: String
    public let finished: TimeInterval?
    public let sessionID: String?
    public let firstSpanID: String?
    public let windowID: String?
    public let windowEndAt: TimeInterval?

    private enum CodingKeys: String, CodingKey {
        case id, fingerprint, text, finished
        case sessionID = "session_id"
        case firstSpanID = "first_span_id"
        case windowID = "window_id"
        case windowEndAt = "window_end_at"
    }

    public init(
        id: String,
        fingerprint: String,
        text: String,
        finished: TimeInterval? = nil,
        sessionID: String? = nil,
        firstSpanID: String? = nil,
        windowID: String? = nil,
        windowEndAt: TimeInterval? = nil
    ) {
        self.id = id
        self.fingerprint = fingerprint
        self.text = text
        self.finished = finished
        self.sessionID = sessionID
        self.firstSpanID = firstSpanID
        self.windowID = windowID
        self.windowEndAt = windowEndAt
    }
}

public struct CompletedRecordingSummariesPage: Decodable, Sendable, Equatable {
    public let items: [CompletedRecordingSummaryFeedItem]
    public let cursor: String?
    public let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case items, cursor
        case hasMore = "has_more"
    }
}

extension AgentClient {
    /// Queue on the paired Mac. A repeated source revision returns the same durable job.
    public func summarizeRecording(
        libraryID: UUID,
        windowID: String,
        revision: String,
        text: String,
        userRequested: Bool = true,
        sessionID: UUID? = nil,
        firstSpanID: UUID? = nil,
        windowEndAt: TimeInterval? = nil
    ) async throws -> RemoteSummaryReceipt {
        struct Input: Encodable {
            let library_id: String
            let window_id: String
            let revision: String
            let text: String
            let user_requested: Bool
            let session_id: String?
            let first_span_id: String?
            let window_end_at: TimeInterval?
        }
        let body = try JSONEncoder().encode(Input(
            library_id: libraryID.uuidString.lowercased(),
            window_id: windowID,
            revision: revision,
            text: text,
            user_requested: userRequested,
            session_id: sessionID?.uuidString.lowercased(),
            first_span_id: firstSpanID?.uuidString.lowercased(),
            window_end_at: windowEndAt
        ))
        return try JSONDecoder().decode(RemoteSummaryReceipt.self, from: await request(path: ["v1", "summaries"], method: "POST", body: body))
    }

    public func completedRecordingSummaries(
        libraryID: UUID,
        revisions: [String: String],
        prefetch: Bool = false
    ) async throws -> [String: CompletedRecordingSummary] {
        struct Input: Encodable { let library_id: String; let revisions: [String: String] }
        let body = try JSONEncoder().encode(Input(library_id: libraryID.uuidString.lowercased(), revisions: revisions))
        let extraHeaders = prefetch ? ["X-MoMo-Prefetch": "1"] : [:]
        let data = try await request(
            path: ["v1", "summaries", "lookup"],
            method: "POST",
            body: body,
            operationID: UUID(),
            timeout: 15,
            extraHeaders: extraHeaders
        )
        return try JSONDecoder().decode([String: CompletedRecordingSummary].self, from: data)
    }

    /// Incremental cursor-paginated feed of completed recording summaries indexed by canonical fingerprint.
    public func completedRecordingSummariesFeed(
        after cursor: String? = nil,
        limit: Int = 100,
        prefetch: Bool = true,
        timeout: TimeInterval = 15
    ) async throws -> CompletedRecordingSummariesPage {
        var query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 200)))]
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "after", value: cursor))
        }
        let extraHeaders = prefetch ? ["X-MoMo-Prefetch": "1"] : [:]
        let data = try await request(
            path: ["v1", "summaries", "completed"],
            query: query,
            timeout: timeout,
            extraHeaders: extraHeaders
        )
        return try JSONDecoder().decode(CompletedRecordingSummariesPage.self, from: data)
    }

    public func recordingSummary(id: String) async throws -> RemoteSummaryReceipt {
        try JSONDecoder().decode(RemoteSummaryReceipt.self, from: await request(path: ["v1", "summaries"], query: [.init(name: "id", value: id)]))
    }
}
