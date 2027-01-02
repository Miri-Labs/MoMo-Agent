import Foundation

public struct RemoteSummaryReceipt: Codable, Sendable, Equatable {
    public let id, revision, state: String, text, icon, error: String?, retry_at: TimeInterval?
    public init(id: String, revision: String, text: String, icon: String? = nil) {
        self.id = id; self.revision = revision; self.state = "done"; self.text = text; self.icon = icon; self.error = nil; self.retry_at = nil
    }
}
public struct CompletedRecordingSummary: Decodable, Sendable {
    public let id, text: String
    public let icon: String?
    public let finished, windowEndAt: TimeInterval?
    public let sessionID, firstSpanID, windowID: String?
    private enum CodingKeys: String, CodingKey {
        case id, text, icon, finished, sessionID = "session_id", firstSpanID = "first_span_id", windowID = "window_id", windowEndAt = "window_end_at"
    }
}

public struct CompletedRecordingSummaryFeedItem: Codable, Sendable, Equatable {
    public let id, fingerprint, text: String
    public let icon: String?
    public let finished, windowEndAt: TimeInterval?
    public let sessionID, firstSpanID, windowID: String?
    private enum CodingKeys: String, CodingKey {
        case id, fingerprint, text, icon, finished, sessionID = "session_id", firstSpanID = "first_span_id", windowID = "window_id", windowEndAt = "window_end_at"
    }
    public init(id: String, fingerprint: String, text: String, icon: String? = nil, finished: TimeInterval? = nil,
                sessionID: String? = nil, firstSpanID: String? = nil, windowID: String? = nil, windowEndAt: TimeInterval? = nil) {
        self.id = id; self.fingerprint = fingerprint; self.text = text; self.icon = icon; self.finished = finished
        self.sessionID = sessionID; self.firstSpanID = firstSpanID; self.windowID = windowID; self.windowEndAt = windowEndAt
    }
}
public struct CompletedRecordingSummariesPage: Decodable, Sendable, Equatable {
    public let items: [CompletedRecordingSummaryFeedItem], cursor: String?, hasMore: Bool
    private enum CodingKeys: String, CodingKey { case items, cursor, hasMore = "has_more" }
}

extension AgentClient {
    public func summarizeRecording(
        libraryID: UUID, windowID: String, revision: String, text: String, userRequested: Bool = true,
        sessionID: UUID? = nil, firstSpanID: UUID? = nil, windowEndAt: TimeInterval? = nil
    ) async throws -> RemoteSummaryReceipt {
        struct Input: Encodable {
            let library_id, window_id, revision, text: String, user_requested: Bool
            let session_id, first_span_id: String?, window_end_at: TimeInterval?
        }
        return try await post(RemoteSummaryReceipt.self, path: ["v1", "summaries"], payload: Input(
            library_id: libraryID.uuidString.lowercased(), window_id: windowID, revision: revision, text: text,
            user_requested: userRequested, session_id: sessionID?.uuidString.lowercased(),
            first_span_id: firstSpanID?.uuidString.lowercased(), window_end_at: windowEndAt
        ))
    }

    public func completedRecordingSummaries(libraryID: UUID, revisions: [String: String], prefetch: Bool = false) async throws -> [String: CompletedRecordingSummary] {
        struct Input: Encodable { let library_id: String, revisions: [String: String] }
        return try await post([String: CompletedRecordingSummary].self, path: ["v1", "summaries", "lookup"],
                              payload: Input(library_id: libraryID.uuidString.lowercased(), revisions: revisions),
                              operationID: UUID(), timeout: 15, extraHeaders: prefetch ? ["X-MoMo-Prefetch": "1"] : [:])
    }

    public func completedRecordingSummariesFeed(after cursor: String? = nil, limit: Int = 100, prefetch: Bool = true, timeout: TimeInterval = 15) async throws -> CompletedRecordingSummariesPage {
        var q = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 200)))]
        if let cursor, !cursor.isEmpty { q.append(.init(name: "after", value: cursor)) }
        return try await decode(CompletedRecordingSummariesPage.self, path: ["v1", "summaries", "completed"],
                                query: q, timeout: timeout, extraHeaders: prefetch ? ["X-MoMo-Prefetch": "1"] : [:])
    }

    public func recordingSummary(id: String) async throws -> RemoteSummaryReceipt {
        try await decode(RemoteSummaryReceipt.self, path: ["v1", "summaries"], query: [.init(name: "id", value: id)])
    }
}
