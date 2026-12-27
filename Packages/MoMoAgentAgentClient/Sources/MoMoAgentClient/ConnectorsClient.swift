import Foundation

public struct ConnectorsStatusSnapshot: Codable, Sendable, Equatable {
    public struct FeishuStatus: Codable, Sendable, Equatable {
        public let enabled, connected: Bool, domain, appId: String, hasSecret: Bool, accountLabel: String
        public let lastSynced: Double?, lastError: String?, itemCount: Int
        enum CodingKeys: String, CodingKey {
            case enabled, connected, domain, appId = "app_id", hasSecret = "has_secret", accountLabel = "account_label"
            case lastSynced = "last_synced", lastError = "last_error", itemCount = "item_count"
        }
    }
    public struct EmailStatus: Codable, Sendable, Equatable {
        public let enabled, connected: Bool, provider: String, pending, hasApiKey, needsReconnect: Bool
        public let accountLabel: String, lastSynced: Double?, lastError: String?, itemCount: Int
        enum CodingKeys: String, CodingKey {
            case enabled, connected, provider, pending, hasApiKey = "has_api_key", needsReconnect = "needs_reconnect"
            case accountLabel = "account_label", lastSynced = "last_synced", lastError = "last_error", itemCount = "item_count"
        }
    }
    public struct ConnectorsBlock: Codable, Sendable, Equatable { public let feishu: FeishuStatus, email: EmailStatus }
    public let connectors: ConnectorsBlock
}

public struct EmailConnectorOAuthCheck: Codable, Sendable, Equatable {
    public let connected, pending: Bool, newConnection: Bool?
    enum CodingKeys: String, CodingKey { case connected, pending, newConnection = "new_connection" }
}

public extension AgentClientError {
    var isComposioKeyRejected: Bool { if case let .http(_, code, _, _) = self { return code == "composio_key_rejected" }; return false }
    var connectorDisplayMessage: String { if case let .http(_, _, m, _) = self, let m, !m.isEmpty { return m }; return localizedDescription }
}

public extension AgentClient {
    func connectorsStatus() async throws -> ConnectorsStatusSnapshot { try await decode(ConnectorsStatusSnapshot.self, path: ["v1", "connectors"], timeout: 30) }

    func updateEmailConnectorKey(_ apiKey: String) async throws {
        _ = try await request(path: ["v1", "connectors", "email", "key"], method: "POST", body: try JSONEncoder().encode(["api_key": apiKey]), timeout: 90)
    }

    func startEmailConnectorOAuth(provider: String, client: String = "ios") async throws -> URL {
        struct Response: Decodable { let authorizeURL: URL; enum CodingKeys: String, CodingKey { case authorizeURL = "authorize_url" } }
        return try await post(Response.self, path: ["v1", "connectors", "email", "oauth", "start"], payload: ["provider": provider, "client": client], timeout: 90).authorizeURL
    }

    func checkEmailConnectorOAuth() async throws -> EmailConnectorOAuthCheck {
        try await decode(EmailConnectorOAuthCheck.self, path: ["v1", "connectors", "email", "oauth", "check"], method: "POST", body: Data("{}".utf8), timeout: 90)
    }

    func syncConnector(_ connector: String) async throws -> String? {
        struct SyncResponse: Decodable { struct Entry: Decodable { let error: String? }; let results: [String: Entry] }
        return try await post(SyncResponse.self, path: ["v1", "connectors", "sync"], payload: ["connector": connector], timeout: 180).results[connector]?.error
    }

    func disconnectConnector(_ connector: String, clearData: Bool = false) async throws {
        struct Body: Encodable { let connector: String, clearData: Bool; enum CodingKeys: String, CodingKey { case connector, clearData = "clear_data" } }
        _ = try await request(path: ["v1", "connectors", "disconnect"], method: "POST", body: try JSONEncoder().encode(Body(connector: connector, clearData: clearData)), timeout: 90)
    }
}
