import CryptoKit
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
    @ObservationIgnored private let baseCacheDirectory: URL?
    @ObservationIgnored private var activeScope: String?
    @ObservationIgnored private var scopeDirectory: URL?
    @ObservationIgnored private var stateGeneration: UInt64 = 0
    @ObservationIgnored private var spaceRefresh = RefreshGate()
    @ObservationIgnored private var prefsRefresh = RefreshGate()
    @ObservationIgnored private var starMutationTail: Task<Void, Never>?
    @ObservationIgnored private var starTailID: UInt64 = 0
    @ObservationIgnored private var starVersions: [String: UInt64] = [:]
    @ObservationIgnored private var pendingStarStates: [String: Bool] = [:]
    @ObservationIgnored private var confirmedStarStates: [String: Bool] = [:]
    @ObservationIgnored private var removedStarSnippets: [String: (item: SpaceItem, index: Int)] = [:]
    @ObservationIgnored private var knownItemIDs: Set<String> = []
    @ObservationIgnored private let persistenceQueue = DispatchQueue(label: "com.momo.space.cache", qos: .utility)

    @MainActor
    private final class RefreshGate {
        var inFlight: Task<Void, Never>?
        var taskID: UInt64 = 0
        var startSeq: UInt64 = 0
        var lastRefreshedAt: Date = .distantPast

        func cancel() {
            taskID &+= 1
            inFlight?.cancel()
            inFlight = nil
        }

        func reset() {
            cancel()
            lastRefreshedAt = .distantPast
        }
    }

    private func runCoalesced<Value: Sendable>(
        _ gate: RefreshGate,
        minimumInterval: TimeInterval,
        force: Bool,
        targetURL: URL?,
        setLoading: @escaping @MainActor (Bool) -> Void,
        fetch: @escaping @MainActor (AgentClient) async throws -> Value,
        apply: @escaping @MainActor (Value, URL?) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async {
        guard client != nil else { return }
        let initialGen = stateGeneration
        let enteredSeq = gate.startSeq
        if !force, minimumInterval > 0, gate.inFlight == nil,
           Date().timeIntervalSince(gate.lastRefreshedAt) < minimumInterval {
            return
        }
        while let existing = gate.inFlight {
            await existing.value
            guard stateGeneration == initialGen else { return }
            if !force || gate.startSeq > enteredSeq { return }
        }
        guard let activeClient = client, stateGeneration == initialGen else { return }
        if !force, minimumInterval > 0, Date().timeIntervalSince(gate.lastRefreshedAt) < minimumInterval {
            return
        }
        gate.startSeq &+= 1
        gate.taskID &+= 1
        let myTaskID = gate.taskID
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            setLoading(true)
            defer {
                if gate.taskID == myTaskID {
                    setLoading(false)
                    gate.inFlight = nil
                }
            }
            do {
                let value = try await fetch(activeClient)
                guard self.stateGeneration == initialGen, gate.taskID == myTaskID else { return }
                apply(value, targetURL)
                gate.lastRefreshedAt = Date()
            } catch {
                if !Task.isCancelled, self.stateGeneration == initialGen, gate.taskID == myTaskID {
                    onError(error)
                }
            }
        }
        gate.inFlight = task
        await task.value
    }

    private var cacheURL: URL? {
        scopeDirectory?.appendingPathComponent("space-cache-v1.json")
    }

    private var prefsCacheURL: URL? {
        scopeDirectory?.appendingPathComponent("profile-prefs-cache-v1.json")
    }

    public init(cacheDirectory: URL? = nil, client: AgentClient? = nil, scope: String? = nil) {
        self.baseCacheDirectory = cacheDirectory
        self.client = client
        if let scope, !scope.isEmpty {
            self.activeScope = scope
            self.scopeDirectory = cacheDirectory.map { Self.scopedDirectory(base: $0, scope: scope) }
            loadCachedState()
        }
    }

    public func configure(client: AgentClient, scope: String) {
        self.client = client
        if activeScope == scope {
            cancelRefreshTasks()
            return
        }
        resetInMemoryState(clearScope: false)
        activeScope = scope
        scopeDirectory = baseCacheDirectory.map { Self.scopedDirectory(base: $0, scope: scope) }
        loadCachedState()
    }

    public func invalidate() {
        client = nil
        resetInMemoryState(clearScope: true)
    }

    public func resetForMigration() async {
        invalidate()
        await withCheckedContinuation { continuation in
            persistenceQueue.async { continuation.resume() }
        }
    }

    private static func scopedDirectory(base: URL, scope: String) -> URL {
        let scopeHash = SHA256.hash(data: Data(scope.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return base.appendingPathComponent(scopeHash, isDirectory: true)
    }

    private func cancelRefreshTasks() {
        spaceRefresh.cancel()
        prefsRefresh.cancel()
        isLoading = false
        isLoadingPreferences = false
    }

    private func resetInMemoryState(clearScope: Bool) {
        stateGeneration &+= 1
        spaceRefresh.reset()
        prefsRefresh.reset()
        isLoading = false
        isLoadingPreferences = false
        starTailID &+= 1
        starMutationTail?.cancel()
        starMutationTail = nil
        starVersions.removeAll()
        pendingStarStates.removeAll()
        confirmedStarStates.removeAll()
        removedStarSnippets.removeAll()
        items = []
        starredIDs = []
        knownItemIDs = []
        hasUnseenItems = false
        lastError = nil
        profilePreferences = nil
        isSavingPreferences = false
        preferencesError = nil
        if clearScope {
            activeScope = nil
            scopeDirectory = nil
        }
    }

    private func syncItemStarFlags() {
        for idx in items.indices {
            let shouldBeStarred = starredIDs.contains(items[idx].id)
            if items[idx].starred != shouldBeStarred {
                items[idx].starred = shouldBeStarred
            }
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
        await runCoalesced(
            spaceRefresh,
            minimumInterval: minimumInterval,
            force: force,
            targetURL: cacheURL,
            setLoading: { self.isLoading = $0 && self.items.isEmpty },
            fetch: { try await $0.fetchSpace(limit: 200) },
            apply: { snapshot, targetURL in
                var mergedStars = Set(snapshot.starredIDs)
                var mergedItems = snapshot.items
                if !self.pendingStarStates.isEmpty {
                    for (id, desired) in self.pendingStarStates {
                        if desired { mergedStars.insert(id) } else { mergedStars.remove(id) }
                    }
                    mergedItems.removeAll { $0.isChatSnippet && self.pendingStarStates[$0.id] == false }
                }
                for idx in mergedItems.indices {
                    mergedItems[idx].starred = mergedStars.contains(mergedItems[idx].id)
                }
                let hadKnown = !self.knownItemIDs.isEmpty
                let incomingIDs = Set(mergedItems.map(\.id))
                if hadKnown && !incomingIDs.subtracting(self.knownItemIDs).isEmpty {
                    self.hasUnseenItems = true
                }
                if !hadKnown {
                    self.knownItemIDs = incomingIDs
                }
                self.items = mergedItems
                self.starredIDs = mergedStars
                self.lastError = nil
                self.persistCache(
                    SpaceSnapshot(items: mergedItems, starredIDs: Array(mergedStars).sorted(), serverTs: snapshot.serverTs),
                    to: targetURL
                )
            },
            onError: { self.lastError = $0.localizedDescription }
        )
    }

    public func refreshProfilePreferences(minimumInterval: TimeInterval = 0, force: Bool = false) async {
        await runCoalesced(
            prefsRefresh,
            minimumInterval: minimumInterval,
            force: force,
            targetURL: prefsCacheURL,
            setLoading: { self.isLoadingPreferences = $0 && self.profilePreferences == nil },
            fetch: { try await $0.fetchProfilePreferences() },
            apply: { doc, targetURL in
                self.profilePreferences = doc
                self.preferencesError = nil
                self.persistCache(doc, to: targetURL)
            },
            onError: { self.preferencesError = $0.localizedDescription }
        )
    }

    @discardableResult
    public func saveProfilePreferences(content: String) async -> Bool {
        guard let activeClient = client else {
            preferencesError = String(localized: "未连接到 MoMo，请稍后重试。")
            return false
        }
        let capturedGen = stateGeneration
        let targetPrefsURL = prefsCacheURL
        isSavingPreferences = true
        preferencesError = nil
        defer {
            if stateGeneration == capturedGen {
                isSavingPreferences = false
            }
        }
        do {
            let updated = try await activeClient.saveProfilePreferences(content: content)
            guard stateGeneration == capturedGen else { return false }
            self.profilePreferences = updated
            self.prefsRefresh.lastRefreshedAt = Date()
            self.persistCache(updated, to: targetPrefsURL)
            return true
        } catch {
            if stateGeneration == capturedGen {
                self.preferencesError = error.localizedDescription
            }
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
        guard let activeClient = client else {
            lastError = String(localized: "未连接到 MoMo，请稍后重试。")
            return starredIDs.contains(itemID)
        }
        let capturedGen = stateGeneration
        let priorStarred = starredIDs.contains(itemID)
        let nextStarred = !priorStarred
        if pendingStarStates[itemID] == nil {
            confirmedStarStates[itemID] = priorStarred
        }
        let itemVersion = (starVersions[itemID] ?? 0) &+ 1
        starVersions[itemID] = itemVersion
        pendingStarStates[itemID] = nextStarred

        // Optimistic per-item update for snappy UI.
        if nextStarred {
            starredIDs.insert(itemID)
        } else {
            starredIDs.remove(itemID)
        }
        if let idx = items.firstIndex(where: { $0.id == itemID }) {
            if !nextStarred && items[idx].isChatSnippet {
                if removedStarSnippets[itemID] == nil {
                    removedStarSnippets[itemID] = (items[idx], idx)
                }
                items.remove(at: idx)
            } else {
                items[idx].starred = nextStarred
            }
        }

        let previousTail = starMutationTail
        starTailID &+= 1
        let myTailID = starTailID
        let targetCacheURL = cacheURL
        var resolvedResult = nextStarred
        var shouldRefreshAfterStar = false
        let opTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.starTailID == myTailID {
                    self.starMutationTail = nil
                }
            }
            await previousTail?.value
            guard let self, self.stateGeneration == capturedGen else { return }
            do {
                let resp = try await activeClient.setSpaceStar(
                    itemID: itemID,
                    starred: nextStarred,
                    messageID: messageID,
                    title: title,
                    content: content,
                    source: source
                )
                guard self.stateGeneration == capturedGen else { return }
                self.confirmedStarStates[itemID] = resp.starred
                if resp.starred {
                    self.removedStarSnippets.removeValue(forKey: itemID)
                }
                if self.starVersions[itemID] == itemVersion {
                    self.pendingStarStates.removeValue(forKey: itemID)
                    self.confirmedStarStates.removeValue(forKey: itemID)
                    self.removedStarSnippets.removeValue(forKey: itemID)
                    if resp.itemID != itemID {
                        self.starredIDs.remove(itemID)
                    }
                    if resp.starred {
                        self.starredIDs.insert(resp.itemID)
                    } else {
                        self.starredIDs.remove(resp.itemID)
                    }
                    self.syncItemStarFlags()
                    self.lastError = nil
                    if nextStarred && resp.itemID.hasPrefix("msg:") && !self.items.contains(where: { $0.id == resp.itemID }) {
                        self.hasUnseenItems = true
                        shouldRefreshAfterStar = true
                    } else {
                        self.persistCache(
                            SpaceSnapshot(items: self.items, starredIDs: Array(self.starredIDs).sorted(), serverTs: resp.serverTs),
                            to: targetCacheURL
                        )
                    }
                }
                resolvedResult = self.starredIDs.contains(resp.itemID)
            } catch {
                guard self.stateGeneration == capturedGen else { return }
                if self.starVersions[itemID] == itemVersion {
                    let rollbackStarred = self.confirmedStarStates.removeValue(forKey: itemID) ?? priorStarred
                    let restoredSnippet = self.removedStarSnippets.removeValue(forKey: itemID)
                    self.pendingStarStates.removeValue(forKey: itemID)
                    if rollbackStarred {
                        self.starredIDs.insert(itemID)
                        if let restored = restoredSnippet, !self.items.contains(where: { $0.id == restored.item.id }) {
                            var snippet = restored.item
                            snippet.starred = true
                            self.items.insert(snippet, at: min(restored.index, self.items.count))
                        }
                    } else {
                        self.starredIDs.remove(itemID)
                    }
                    self.syncItemStarFlags()
                    self.lastError = error.localizedDescription
                }
                resolvedResult = self.starredIDs.contains(itemID)
            }
        }
        starMutationTail = opTask
        await opTask.value
        if shouldRefreshAfterStar && stateGeneration == capturedGen {
            await refresh(force: true)
        }
        return resolvedResult
    }

    @discardableResult
    public func createNote(kind: SpaceItemType = .note, title: String, content: String) async -> SpaceItem? {
        guard let activeClient = client else {
            lastError = String(localized: "未连接到 MoMo，请稍后重试。")
            return nil
        }
        let capturedGen = stateGeneration
        let targetCacheURL = cacheURL
        do {
            let resp = try await activeClient.createSpaceNote(kind: kind, title: title, content: content)
            guard stateGeneration == capturedGen else { return nil }
            items.removeAll { $0.id == resp.item.id }
            items.insert(resp.item, at: 0)
            knownItemIDs.insert(resp.item.id)
            lastError = nil
            persistCache(
                SpaceSnapshot(items: items, starredIDs: Array(starredIDs).sorted(), serverTs: resp.serverTs),
                to: targetCacheURL
            )
            return resp.item
        } catch {
            if stateGeneration == capturedGen {
                lastError = error.localizedDescription
            }
            return nil
        }
    }

    @discardableResult
    public func deleteManualNote(itemID: String) async -> Bool {
        guard let activeClient = client, itemID.hasPrefix("note:") else { return false }
        let capturedGen = stateGeneration
        let targetCacheURL = cacheURL
        let removedIdx = items.firstIndex(where: { $0.id == itemID })
        let removedItem = removedIdx.map { items[$0] }
        let wasStarred = starredIDs.contains(itemID)
        items.removeAll { $0.id == itemID }
        starredIDs.remove(itemID)
        do {
            let resp = try await activeClient.deleteSpaceNote(itemID: itemID)
            guard stateGeneration == capturedGen else { return false }
            lastError = nil
            persistCache(
                SpaceSnapshot(items: items, starredIDs: Array(starredIDs).sorted(), serverTs: resp.serverTs),
                to: targetCacheURL
            )
            return resp.deleted
        } catch {
            if stateGeneration == capturedGen {
                if let removedItem, let removedIdx, !items.contains(where: { $0.id == removedItem.id }) {
                    items.insert(removedItem, at: min(removedIdx, items.count))
                }
                if wasStarred {
                    starredIDs.insert(itemID)
                }
                syncItemStarFlags()
                lastError = error.localizedDescription
            }
            return false
        }
    }

    private func loadCachedState() {
        if let cacheURL, let data = try? Data(contentsOf: cacheURL),
           let snapshot = try? JSONDecoder().decode(SpaceSnapshot.self, from: data) {
            items = snapshot.items
            starredIDs = Set(snapshot.starredIDs)
            syncItemStarFlags()
            knownItemIDs = Set(snapshot.items.map(\.id))
        }
        if let prefsCacheURL, let data = try? Data(contentsOf: prefsCacheURL),
           let doc = try? JSONDecoder().decode(ProfilePreferencesDocument.self, from: data) {
            profilePreferences = doc
        }
    }

    private func persistCache<T: Encodable & Sendable>(_ value: T, to targetURL: URL?) {
        guard let targetURL else { return }
        persistenceQueue.async {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: targetURL, options: .atomic)
        }
    }
}
