import Foundation
import Observation

// MARK: - Profile Preferences Document

public struct ProfilePreferencesDocument: Codable, Equatable, Sendable {
    public let path: String
    public let content: String
    public let updatedAt: Double?
    public let companionDays: Int
    public let memoryCount: Int
    public let isDefault: Bool

    public init(
        path: String = "PROACTIVE_PREFERENCES.md",
        content: String,
        updatedAt: Double? = nil,
        companionDays: Int = 1,
        memoryCount: Int = 0,
        isDefault: Bool = false
    ) {
        self.path = path
        self.content = content
        self.updatedAt = updatedAt
        self.companionDays = companionDays
        self.memoryCount = memoryCount
        self.isDefault = isDefault
    }

    enum CodingKeys: String, CodingKey {
        case path, content
        case updatedAt = "updated_at"
        case companionDays = "companion_days"
        case memoryCount = "memory_count"
        case isDefault = "is_default"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? "PROACTIVE_PREFERENCES.md"
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt)
        companionDays = max(1, try c.decodeIfPresent(Int.self, forKey: .companionDays) ?? 1)
        memoryCount = max(0, try c.decodeIfPresent(Int.self, forKey: .memoryCount) ?? 0)
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
    }
}

// MARK: - Space Gallery Models

public enum SpaceItemType: String, Codable, CaseIterable, Sendable, Hashable {
    case html
    case image
    case video
    case doc
    case note
}

public enum SpaceItemSource: String, Codable, Sendable, Hashable {
    case momo
    case user
}

public struct SpaceItem: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let itemType: SpaceItemType
    public let badge: String
    public let source: SpaceItemSource
    public let title: String
    public let excerpt: String
    public let previewLines: [String]
    public var starred: Bool
    public let createdAt: Double
    public let messageID: String?
    public let attachment: AgentAttachment?
    public let content: String?
    public let isChatSnippet: Bool

    public init(
        id: String,
        itemType: SpaceItemType,
        badge: String,
        source: SpaceItemSource,
        title: String,
        excerpt: String,
        previewLines: [String] = [],
        starred: Bool = false,
        createdAt: Double,
        messageID: String? = nil,
        attachment: AgentAttachment? = nil,
        content: String? = nil,
        isChatSnippet: Bool = false
    ) {
        self.id = id
        self.itemType = itemType
        self.badge = badge
        self.source = source
        self.title = title
        self.excerpt = excerpt
        self.previewLines = previewLines
        self.starred = starred
        self.createdAt = createdAt
        self.messageID = messageID
        self.attachment = attachment
        self.content = content
        self.isChatSnippet = isChatSnippet
    }

    enum CodingKeys: String, CodingKey {
        case id
        case itemType = "item_type"
        case badge, source, title, excerpt
        case previewLines = "preview_lines"
        case starred
        case createdAt = "created_at"
        case messageID = "message_id"
        case attachment, content
        case isChatSnippet = "is_chat_snippet"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        itemType = try c.decodeIfPresent(SpaceItemType.self, forKey: .itemType) ?? .doc
        badge = try c.decodeIfPresent(String.self, forKey: .badge) ?? ""
        source = try c.decodeIfPresent(SpaceItemSource.self, forKey: .source) ?? .user
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        excerpt = try c.decodeIfPresent(String.self, forKey: .excerpt) ?? ""
        previewLines = try c.decodeIfPresent([String].self, forKey: .previewLines) ?? []
        starred = try c.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        messageID = try c.decodeIfPresent(String.self, forKey: .messageID)
        attachment = try c.decodeIfPresent(AgentAttachment.self, forKey: .attachment)
        content = try c.decodeIfPresent(String.self, forKey: .content)
        isChatSnippet = try c.decodeIfPresent(Bool.self, forKey: .isChatSnippet) ?? false
    }

    public static func attachmentItemID(for attachmentID: UUID) -> String {
        "att:\(attachmentID.uuidString.lowercased())"
    }

    public static func messageItemID(for canonicalMessageID: String) -> String {
        "msg:\(ChatReplyReference.canonicalMessageID(canonicalMessageID))"
    }

    public var isManualNote: Bool {
        id.hasPrefix("note:")
    }
}

public struct SpaceSnapshot: Codable, Equatable, Sendable {
    public let items: [SpaceItem]
    public let starredIDs: [String]
    public let serverTs: Double

    enum CodingKeys: String, CodingKey {
        case items
        case starredIDs = "starred_ids"
        case serverTs = "server_ts"
    }

    public init(items: [SpaceItem], starredIDs: [String], serverTs: Double = 0) {
        self.items = items
        self.starredIDs = starredIDs
        self.serverTs = serverTs
    }
}

public struct SpaceStarResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let itemID: String
    public let starred: Bool
    public let starredIDs: [String]
    public let serverTs: Double

    enum CodingKeys: String, CodingKey {
        case ok
        case itemID = "item_id"
        case starred
        case starredIDs = "starred_ids"
        case serverTs = "server_ts"
    }
}

public struct SpaceNoteCreateResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let item: SpaceItem
    public let serverTs: Double

    enum CodingKeys: String, CodingKey {
        case ok, item
        case serverTs = "server_ts"
    }
}

public struct SpaceNoteDeleteResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let itemID: String
    public let deleted: Bool
    public let serverTs: Double

    enum CodingKeys: String, CodingKey {
        case ok
        case itemID = "item_id"
        case deleted
        case serverTs = "server_ts"
    }
}

// MARK: - AgentClient Endpoints

extension AgentClient {
    public func fetchProfilePreferences() async throws -> ProfilePreferencesDocument {
        try await decode(ProfilePreferencesDocument.self, path: ["momo", "v1", "profile", "preferences"])
    }

    public func saveProfilePreferences(content: String, operationID: UUID = UUID()) async throws -> ProfilePreferencesDocument {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentClientError.invalidInput
        }
        return try await postJSON(
            ProfilePreferencesDocument.self,
            path: ["momo", "v1", "profile", "preferences"],
            json: ["content": content],
            operationID: operationID
        )
    }

    public func fetchSpace(limit: Int = 200) async throws -> SpaceSnapshot {
        let clamped = max(1, min(500, limit))
        return try await decode(
            SpaceSnapshot.self,
            path: ["momo", "v1", "space"],
            query: [URLQueryItem(name: "limit", value: String(clamped))]
        )
    }

    public func setSpaceStar(
        itemID: String,
        starred: Bool,
        messageID: String? = nil,
        title: String? = nil,
        content: String? = nil,
        source: SpaceItemSource? = nil,
        operationID: UUID = UUID()
    ) async throws -> SpaceStarResponse {
        var payload: [String: Any] = [
            "item_id": itemID,
            "starred": starred,
        ]
        if let messageID { payload["message_id"] = messageID }
        if let title { payload["title"] = title }
        if let content { payload["content"] = content }
        if let source { payload["source"] = source.rawValue }
        return try await postJSON(
            SpaceStarResponse.self,
            path: ["momo", "v1", "space", "star"],
            json: payload,
            operationID: operationID
        )
    }

    public func createSpaceNote(
        kind: SpaceItemType = .note,
        title: String,
        content: String,
        operationID: UUID = UUID()
    ) async throws -> SpaceNoteCreateResponse {
        let wireKind = kind == .doc ? "doc" : "note"
        return try await postJSON(
            SpaceNoteCreateResponse.self,
            path: ["momo", "v1", "space", "notes"],
            json: [
                "kind": wireKind,
                "title": title,
                "content": content,
            ],
            operationID: operationID
        )
    }

    public func deleteSpaceNote(itemID: String, operationID: UUID = UUID()) async throws -> SpaceNoteDeleteResponse {
        try await postJSON(
            SpaceNoteDeleteResponse.self,
            path: ["momo", "v1", "space", "notes", "delete"],
            json: ["item_id": itemID],
            operationID: operationID
        )
    }
}

// MARK: - Space & Profile Store (Local-First Disk Cache + Live Sync)

@MainActor @Observable
public final class SpaceStore {
    public private(set) var items: [SpaceItem] = []
    public private(set) var starredIDs: Set<String> = []
    public private(set) var isLoading = false
    public private(set) var lastError: String?
    public private(set) var hasUnseenItems = false

    public private(set) var profilePreferences: ProfilePreferencesDocument?
    public private(set) var isLoadingPreferences = false
    public private(set) var isSavingPreferences = false
    public private(set) var preferencesError: String?

    @ObservationIgnored private var client: AgentClient?
    @ObservationIgnored private let cacheURL: URL?
    @ObservationIgnored private let prefsCacheURL: URL?
    @ObservationIgnored private var lastSpaceRefreshAt: Date = .distantPast
    @ObservationIgnored private var lastPrefsRefreshAt: Date = .distantPast
    @ObservationIgnored private var inFlightSpaceTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightPrefsTask: Task<Void, Never>?
    @ObservationIgnored private var knownItemIDs: Set<String> = []
    @ObservationIgnored private let persistenceQueue = DispatchQueue(label: "com.momo.space.cache", qos: .utility)

    public init(cacheDirectory: URL? = nil, client: AgentClient? = nil) {
        self.client = client
        if let dir = cacheDirectory {
            self.cacheURL = dir.appendingPathComponent("space-cache-v1.json")
            self.prefsCacheURL = dir.appendingPathComponent("profile-prefs-cache-v1.json")
            loadCachedState()
        } else {
            self.cacheURL = nil
            self.prefsCacheURL = nil
        }
    }

    public func configure(client: AgentClient?) {
        self.client = client
        if client == nil {
            inFlightSpaceTask?.cancel()
            inFlightSpaceTask = nil
            inFlightPrefsTask?.cancel()
            inFlightPrefsTask = nil
        }
    }

    public func isStarred(_ itemID: String) -> Bool {
        starredIDs.contains(itemID)
    }

    public func isAttachmentStarred(_ attachmentID: UUID) -> Bool {
        starredIDs.contains(SpaceItem.attachmentItemID(for: attachmentID))
    }

    public func isMessageStarred(_ messageID: String) -> Bool {
        starredIDs.contains(SpaceItem.messageItemID(for: messageID))
    }

    public func markSpaceSeen() {
        hasUnseenItems = false
        knownItemIDs = Set(items.map(\.id))
    }

    public func refresh(minimumInterval: TimeInterval = 0, force: Bool = false) async {
        guard let client else { return }
        if !force, minimumInterval > 0, Date().timeIntervalSince(lastSpaceRefreshAt) < minimumInterval {
            return
        }
        if let existing = inFlightSpaceTask {
            await existing.value
            if !force { return }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoading = self.items.isEmpty
            defer {
                self.isLoading = false
                self.inFlightSpaceTask = nil
            }
            do {
                let snapshot = try await client.fetchSpace(limit: 200)
                let hadKnown = !self.knownItemIDs.isEmpty
                let incomingIDs = Set(snapshot.items.map(\.id))
                if hadKnown && !incomingIDs.subtracting(self.knownItemIDs).isEmpty {
                    self.hasUnseenItems = true
                }
                if !hadKnown {
                    self.knownItemIDs = incomingIDs
                }
                self.items = snapshot.items
                self.starredIDs = Set(snapshot.starredIDs)
                self.lastError = nil
                self.lastSpaceRefreshAt = Date()
                self.persistSpaceCache(snapshot)
            } catch {
                if !Task.isCancelled {
                    self.lastError = error.localizedDescription
                }
            }
        }
        inFlightSpaceTask = task
        await task.value
    }

    public func refreshProfilePreferences(minimumInterval: TimeInterval = 0, force: Bool = false) async {
        guard let client else { return }
        if !force, minimumInterval > 0, Date().timeIntervalSince(lastPrefsRefreshAt) < minimumInterval {
            return
        }
        if let existing = inFlightPrefsTask {
            await existing.value
            if !force { return }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoadingPreferences = self.profilePreferences == nil
            defer {
                self.isLoadingPreferences = false
                self.inFlightPrefsTask = nil
            }
            do {
                let doc = try await client.fetchProfilePreferences()
                self.profilePreferences = doc
                self.preferencesError = nil
                self.lastPrefsRefreshAt = Date()
                self.persistPrefsCache(doc)
            } catch {
                if !Task.isCancelled {
                    self.preferencesError = error.localizedDescription
                }
            }
        }
        inFlightPrefsTask = task
        await task.value
    }

    @discardableResult
    public func saveProfilePreferences(content: String) async -> Bool {
        guard let client else { return false }
        isSavingPreferences = true
        preferencesError = nil
        defer { isSavingPreferences = false }
        do {
            let updated = try await client.saveProfilePreferences(content: content)
            self.profilePreferences = updated
            self.lastPrefsRefreshAt = Date()
            self.persistPrefsCache(updated)
            return true
        } catch {
            self.preferencesError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func toggleStar(
        itemID: String,
        messageID: String? = nil,
        title: String? = nil,
        content: String? = nil,
        source: SpaceItemSource? = nil
    ) async -> Bool {
        guard let client else { return false }
        let nextStarred = !starredIDs.contains(itemID)
        let prevStars = starredIDs
        let prevItems = items

        // Optimistic update for snappy UI.
        if nextStarred {
            starredIDs.insert(itemID)
        } else {
            starredIDs.remove(itemID)
        }
        if let idx = items.firstIndex(where: { $0.id == itemID }) {
            if !nextStarred && items[idx].isChatSnippet {
                items.remove(at: idx)
            } else {
                items[idx].starred = nextStarred
            }
        }

        do {
            let resp = try await client.setSpaceStar(
                itemID: itemID,
                starred: nextStarred,
                messageID: messageID,
                title: title,
                content: content,
                source: source
            )
            starredIDs = Set(resp.starredIDs)
            lastError = nil
            // If a new chat snippet was starred, refresh list to get authoritative server item.
            if nextStarred && itemID.hasPrefix("msg:") && !items.contains(where: { $0.id == itemID }) {
                hasUnseenItems = true
                await refresh(force: true)
            } else {
                persistSpaceCache(SpaceSnapshot(items: items, starredIDs: Array(starredIDs), serverTs: resp.serverTs))
            }
            return resp.starred
        } catch {
            starredIDs = prevStars
            items = prevItems
            lastError = error.localizedDescription
            return prevStars.contains(itemID)
        }
    }

    @discardableResult
    public func createNote(kind: SpaceItemType = .note, title: String, content: String) async -> SpaceItem? {
        guard let client else { return nil }
        do {
            let resp = try await client.createSpaceNote(kind: kind, title: title, content: content)
            items.removeAll { $0.id == resp.item.id }
            items.insert(resp.item, at: 0)
            knownItemIDs.insert(resp.item.id)
            lastError = nil
            persistSpaceCache(SpaceSnapshot(items: items, starredIDs: Array(starredIDs), serverTs: resp.serverTs))
            return resp.item
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func deleteManualNote(itemID: String) async -> Bool {
        guard let client, itemID.hasPrefix("note:") else { return false }
        let prevItems = items
        let prevStars = starredIDs
        items.removeAll { $0.id == itemID }
        starredIDs.remove(itemID)
        do {
            let resp = try await client.deleteSpaceNote(itemID: itemID)
            lastError = nil
            persistSpaceCache(SpaceSnapshot(items: items, starredIDs: Array(starredIDs), serverTs: resp.serverTs))
            return resp.deleted
        } catch {
            items = prevItems
            starredIDs = prevStars
            lastError = error.localizedDescription
            return false
        }
    }

    private func loadCachedState() {
        if let cacheURL, let data = try? Data(contentsOf: cacheURL),
           let snapshot = try? JSONDecoder().decode(SpaceSnapshot.self, from: data) {
            items = snapshot.items
            starredIDs = Set(snapshot.starredIDs)
            knownItemIDs = Set(snapshot.items.map(\.id))
        }
        if let prefsCacheURL, let data = try? Data(contentsOf: prefsCacheURL),
           let doc = try? JSONDecoder().decode(ProfilePreferencesDocument.self, from: data) {
            profilePreferences = doc
        }
    }

    private func persistSpaceCache(_ snapshot: SpaceSnapshot) {
        guard let cacheURL else { return }
        persistenceQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    private func persistPrefsCache(_ doc: ProfilePreferencesDocument) {
        guard let prefsCacheURL else { return }
        persistenceQueue.async {
            guard let data = try? JSONEncoder().encode(doc) else { return }
            try? FileManager.default.createDirectory(at: prefsCacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: prefsCacheURL, options: .atomic)
        }
    }
}
