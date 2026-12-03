import Foundation

public struct ConnectorsStatusSnapshot: Codable, Sendable, Equatable {
    public struct FeishuStatus: Codable, Sendable, Equatable {
        public let enabled: Bool
        public let connected: Bool
        public let domain: String
        public let appId: String
        public let hasSecret: Bool
        public let accountLabel: String
        public let lastSynced: Double?
        public let lastError: String?
        public let itemCount: Int

        enum CodingKeys: String, CodingKey {
            case enabled, connected, domain
            case appId = "app_id"
            case hasSecret = "has_secret"
            case accountLabel = "account_label"
            case lastSynced = "last_synced"
            case lastError = "last_error"
            case itemCount = "item_count"
        }
    }

    public struct EmailStatus: Codable, Sendable, Equatable {
        public let enabled: Bool
        public let connected: Bool
        public let provider: String
        public let pending: Bool
        public let hasApiKey: Bool
        public let needsReconnect: Bool
        public let accountLabel: String
        public let lastSynced: Double?
        public let lastError: String?
        public let itemCount: Int

        enum CodingKeys: String, CodingKey {
            case enabled, connected, provider, pending
            case hasApiKey = "has_api_key"
            case needsReconnect = "needs_reconnect"
            case accountLabel = "account_label"
            case lastSynced = "last_synced"
            case lastError = "last_error"
            case itemCount = "item_count"
        }
    }

    public struct ConnectorsBlock: Codable, Sendable, Equatable {
        public let feishu: FeishuStatus
        public let email: EmailStatus
    }

    public let connectors: ConnectorsBlock
}

public struct EmailConnectorOAuthCheck: Codable, Sendable, Equatable {
    public let connected: Bool
    public let pending: Bool
    public let newConnection: Bool?

    enum CodingKeys: String, CodingKey {
        case connected, pending
        case newConnection = "new_connection"
    }
}

public extension AgentClientError {
    var isComposioKeyRejected: Bool {
        if case let .http(_, code, _, _) = self {
            return code == "composio_key_rejected"
        }
        return false
    }

    var connectorDisplayMessage: String {
        if case let .http(_, _, message, _) = self, let message, !message.isEmpty {
            return message
        }
        return localizedDescription
    }
}

public extension AgentClient {
    func connectorsStatus() async throws -> ConnectorsStatusSnapshot {
        let data = try await request(path: ["v1", "connectors"], timeout: 30)
        return try JSONDecoder().decode(ConnectorsStatusSnapshot.self, from: data)
    }

    func updateEmailConnectorKey(_ apiKey: String) async throws {
        let body = try JSONEncoder().encode(["api_key": apiKey])
        _ = try await request(
            path: ["v1", "connectors", "email", "key"],
            method: "POST",
            body: body,
            timeout: 90
        )
    }

    func startEmailConnectorOAuth(provider: String, client: String = "ios") async throws -> URL {
        struct Response: Decodable {
            let authorizeURL: URL
            enum CodingKeys: String, CodingKey { case authorizeURL = "authorize_url" }
        }
        let body = try JSONEncoder().encode(["provider": provider, "client": client])
        let data = try await request(
            path: ["v1", "connectors", "email", "oauth", "start"],
            method: "POST",
            body: body,
            timeout: 90
        )
        return try JSONDecoder().decode(Response.self, from: data).authorizeURL
    }

    func checkEmailConnectorOAuth() async throws -> EmailConnectorOAuthCheck {
        let data = try await request(
            path: ["v1", "connectors", "email", "oauth", "check"],
            method: "POST",
            body: Data("{}".utf8),
            timeout: 90
        )
        return try JSONDecoder().decode(EmailConnectorOAuthCheck.self, from: data)
    }

    /// Triggers an immediate sync on the Mac backend and returns an optional connector-level error string.
    func syncConnector(_ connector: String) async throws -> String? {
        struct SyncResponse: Decodable {
            struct Entry: Decodable { let error: String? }
            let results: [String: Entry]
        }
        let body = try JSONEncoder().encode(["connector": connector])
        let data = try await request(
            path: ["v1", "connectors", "sync"],
            method: "POST",
            body: body,
            timeout: 180
        )
        return try JSONDecoder().decode(SyncResponse.self, from: data).results[connector]?.error
    }

    func disconnectConnector(_ connector: String, clearData: Bool = false) async throws {
        struct DisconnectBody: Encodable {
            let connector: String
            let clearData: Bool
            enum CodingKeys: String, CodingKey {
                case connector
                case clearData = "clear_data"
            }
        }
        let body = try JSONEncoder().encode(DisconnectBody(connector: connector, clearData: clearData))
        _ = try await request(
            path: ["v1", "connectors", "disconnect"],
            method: "POST",
            body: body,
            timeout: 90
        )
    }
}
