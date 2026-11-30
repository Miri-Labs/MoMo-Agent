import Foundation

public struct RemoteSummaryReceipt: Codable, Sendable, Equatable {
    public let id: String
    public let revision: String
    public let state: String
    public let text: String?
    public let error: String?
}

public struct RemoteSummaryResolveQuery: Encodable, Sendable, Equatable {
    public let window_id: String
    public let revision: String
    public let text_fingerprint: String

    public init(windowID: String, revision: String, textFingerprint: String) {
        self.window_id = windowID
        self.revision = revision
        self.text_fingerprint = textFingerprint
    }
}

public struct RemoteSummaryResolveResponse: Decodable, Sendable, Equatable {
    public let receipts: [String: RemoteSummaryReceipt]
    public let in_progress: [String]
}

extension AgentClient {
    /// Queue on the paired Mac. A repeated source revision returns the same durable job.
    public func summarizeRecording(libraryID: UUID, windowID: String, revision: String, text: String) async throws -> RemoteSummaryReceipt {
        struct Input: Encodable { let library_id: String; let window_id: String; let revision: String; let text: String }
        let body = try JSONEncoder().encode(Input(library_id: libraryID.uuidString.lowercased(), window_id: windowID, revision: revision, text: text))
        return try JSONDecoder().decode(RemoteSummaryReceipt.self, from: await request(path: ["v1", "summaries"], method: "POST", body: body))
    }

    /// Lightweight batch lookup by `(window_id, revision, text_fingerprint)` without uploading transcript text.
    public func resolveRecordingSummaries(
        libraryID: UUID,
        items: [RemoteSummaryResolveQuery],
        timeout: TimeInterval = 15
    ) async throws -> RemoteSummaryResolveResponse {
        struct Input: Encodable {
            let library_id: String
            let items: [RemoteSummaryResolveQuery]
        }
        let body = try JSONEncoder().encode(Input(library_id: libraryID.uuidString.lowercased(), items: items))
        let data = try await rawRequest(
            path: ["v1", "summaries", "resolve"],
            method: "POST",
            body: body,
            timeout: timeout
        )
        return try JSONDecoder().decode(RemoteSummaryResolveResponse.self, from: data)
    }

    public func recordingSummary(id: String) async throws -> RemoteSummaryReceipt {
        try JSONDecoder().decode(RemoteSummaryReceipt.self, from: await request(path: ["v1", "summaries"], query: [.init(name: "id", value: id)]))
    }
}
