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
    public let thumbSHA256: String?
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
        thumbSHA256: String? = nil,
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
        self.thumbSHA256 = thumbSHA256 ?? ((itemType == .image || itemType == .video) ? attachment?.assetSHA256 : nil)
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
        case attachment
        case thumbSHA256 = "thumb_sha256"
        case content
        case isChatSnippet = "is_chat_snippet"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let decodedType = try c.decodeIfPresent(SpaceItemType.self, forKey: .itemType) ?? .doc
        itemType = decodedType
        badge = try c.decodeIfPresent(String.self, forKey: .badge) ?? ""
        source = try c.decodeIfPresent(SpaceItemSource.self, forKey: .source) ?? .user
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        excerpt = try c.decodeIfPresent(String.self, forKey: .excerpt) ?? ""
        previewLines = try c.decodeIfPresent([String].self, forKey: .previewLines) ?? []
        starred = try c.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        messageID = try c.decodeIfPresent(String.self, forKey: .messageID)
        let decodedAttachment = try c.decodeIfPresent(AgentAttachment.self, forKey: .attachment)
        attachment = decodedAttachment
        let decodedThumb = try c.decodeIfPresent(String.self, forKey: .thumbSHA256)
        thumbSHA256 = decodedThumb ?? ((decodedType == .image || decodedType == .video) ? decodedAttachment?.assetSHA256 : nil)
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

    public var isOptimisticPending: Bool {
        id.hasPrefix("note:pending-")
    }
}

public struct SpaceSnapshot: Codable, Equatable, Sendable {
    public let items: [SpaceItem]
    public let starredIDs: [String]
    public let nextCursor: String?
    public let hasMore: Bool
    public let totalCount: Int?
    public let etag: String?
    public let serverTs: Double

    enum CodingKeys: String, CodingKey {
        case items
        case starredIDs = "starred_ids"
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
        case totalCount = "total_count"
        case etag
        case serverTs = "server_ts"
    }

    public init(
        items: [SpaceItem],
        starredIDs: [String],
        nextCursor: String? = nil,
        hasMore: Bool = false,
        totalCount: Int? = nil,
        etag: String? = nil,
        serverTs: Double = 0
    ) {
        self.items = items
        self.starredIDs = starredIDs
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.totalCount = totalCount
        self.etag = etag
        self.serverTs = serverTs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([SpaceItem].self, forKey: .items) ?? []
        starredIDs = try c.decodeIfPresent([String].self, forKey: .starredIDs) ?? []
        nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor)
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        totalCount = try c.decodeIfPresent(Int.self, forKey: .totalCount)
        etag = try c.decodeIfPresent(String.self, forKey: .etag)
        serverTs = try c.decodeIfPresent(Double.self, forKey: .serverTs) ?? 0
    }
}

public enum SpaceFetchResult: Equatable, Sendable {
    case notModified(etag: String?)
    case snapshot(SpaceSnapshot, etag: String?)
}

public struct SpaceStarResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let itemID: String
    public let starred: Bool
    public let starredIDs: [String]
    public let etag: String?
    public let originOpID: String?
    public let serverTs: Double

    enum CodingKeys: String, CodingKey {
        case ok
        case itemID = "item_id"
        case starred
        case starredIDs = "starred_ids"
        case etag
        case originOpID = "origin_op_id"
        case serverTs = "server_ts"
    }
}

public struct SpaceNoteCreateResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let item: SpaceItem
    public let etag: String?
    public let originOpID: String?
    public let serverTs: Double

    enum CodingKeys: String, CodingKey {
        case ok, item, etag
        case originOpID = "origin_op_id"
        case serverTs = "server_ts"
    }
}

public struct SpaceNoteDeleteResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let itemID: String
    public let deleted: Bool
    public let etag: String?
    public let originOpID: String?
    public let serverTs: Double

    enum CodingKeys: String, CodingKey {
        case ok
        case itemID = "item_id"
        case deleted, etag
        case originOpID = "origin_op_id"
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

    public func fetchSpace(
        limit: Int = 60,
        cursor: String? = nil,
        ifNoneMatch: String? = nil
    ) async throws -> SpaceFetchResult {
        let clamped = max(1, min(500, limit))
        var query = [URLQueryItem(name: "limit", value: String(clamped))]
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        var headers: [String: String] = [:]
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            headers["If-None-Match"] = ifNoneMatch
        }
        let res = try await sendRaw(
            path: ["momo", "v1", "space"],
            method: "GET",
            extraHeaders: headers,
            query: query,
            capNonExclusiveBody: false
        )
        if res.status == 304 {
            return .notModified(etag: res.etag ?? ifNoneMatch)
        }
        guard (200..<300).contains(res.status) else {
            throw Self.httpError(status: res.status, data: res.data, retryAfter: res.retryAfter)
        }
        let snap = try JSONDecoder().decode(SpaceSnapshot.self, from: res.data)
        return .snapshot(snap, etag: res.etag ?? snap.etag)
    }

    public func fetchSpaceThumbnail(sha256: String, timeout: TimeInterval = 30) async throws -> Data {
        guard sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
            throw AgentClientError.invalidInput
        }
        return try await request(
            path: ["momo", "v1", "space", "thumb", sha256],
            timeout: timeout,
            maxResponseBytes: 4 * 1024 * 1024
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

// MARK: - Space & Profile Store (Local-First Async Disk Cache + Conditional ETag + Optimistic UI)

@MainActor @Observable
public final class SpaceStore {
    public static let defaultPageLimit = 60

    public private(set) var items: [SpaceItem] = []
    public private(set) var starredIDs: Set<String> = []
    public private(set) var isLoading = false
    public private(set) var isLoadingMore = false
    public private(set) var hasMore = false
    public private(set) var totalCount: Int?
    public private(set) var lastError: String?
    public private(set) var needsServerUpgrade = false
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
    @ObservationIgnored private var hasLiveSpaceData = false
    @ObservationIgnored private var hasLivePrefsData = false
    @ObservationIgnored private var diskLoadTask: Task<Void, Never>?
    @ObservationIgnored private var spaceRefresh = RefreshGate()
    @ObservationIgnored private var prefsRefresh = RefreshGate()
    @ObservationIgnored private var loadMoreTask: Task<Void, Never>?
    @ObservationIgnored private var currentETag: String?
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var firstPageNextCursor: String?
    @ObservationIgnored private var firstPageHasMore = false
    @ObservationIgnored private var spaceListEpoch: UInt64 = 0
    @ObservationIgnored private var recentLocalOpIDs: [String] = []
    @ObservationIgnored private var starMutationTails: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var starTailIDs: [String: UInt64] = [:]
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
        scopeDirectory?.appendingPathComponent("space-cache-v2.json")
    }

    private var prefsCacheURL: URL? {
        scopeDirectory?.appendingPathComponent("profile-prefs-cache-v1.json")
    }

    public var cacheScopeDirectory: URL? {
        scopeDirectory
    }

    public init(cacheDirectory: URL? = nil, client: AgentClient? = nil, scope: String? = nil) {
        self.baseCacheDirectory = cacheDirectory
        self.client = client
        if let scope, !scope.isEmpty {
            self.activeScope = scope
            self.scopeDirectory = cacheDirectory.map { Self.scopedDirectory(base: $0, scope: scope) }
            scheduleAsyncCacheLoad()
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
        scheduleAsyncCacheLoad()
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

    /// Awaits any in-flight off-MainActor disk hydration (primarily useful for deterministic tests).
    public func awaitDiskHydration() async {
        await diskLoadTask?.value
    }

    private static func scopedDirectory(base: URL, scope: String) -> URL {
        let scopeHash = SHA256.hash(data: Data(scope.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return base.appendingPathComponent(scopeHash, isDirectory: true)
    }

    private func cancelRefreshTasks() {
        spaceRefresh.cancel()
        prefsRefresh.cancel()
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoading = false
        isLoadingMore = false
        isLoadingPreferences = false
    }

    private func resetInMemoryState(clearScope: Bool) {
        stateGeneration &+= 1
        diskLoadTask?.cancel()
        diskLoadTask = nil
        hasLiveSpaceData = false
        hasLivePrefsData = false
        spaceRefresh.reset()
        prefsRefresh.reset()
        loadMoreTask?.cancel()
        loadMoreTask = nil
        isLoading = false
        isLoadingMore = false
        isLoadingPreferences = false
        for (_, task) in starMutationTails { task.cancel() }
        starMutationTails.removeAll()
        starTailIDs.removeAll()
        starVersions.removeAll()
        pendingStarStates.removeAll()
        confirmedStarStates.removeAll()
        removedStarSnippets.removeAll()
        recentLocalOpIDs.removeAll()
        currentETag = nil
        nextCursor = nil
        firstPageNextCursor = nil
        firstPageHasMore = false
        spaceListEpoch &+= 1
        hasMore = false
        totalCount = nil
        items = []
        starredIDs = []
        knownItemIDs = []
        hasUnseenItems = false
        lastError = nil
        needsServerUpgrade = false
        profilePreferences = nil
        isSavingPreferences = false
        preferencesError = nil
        if clearScope {
            activeScope = nil
            scopeDirectory = nil
        }
    }

    private func recordLocalOpID(_ opID: UUID) -> String {
        let key = opID.uuidString.lowercased()
        recentLocalOpIDs.append(key)
        if recentLocalOpIDs.count > 32 {
            recentLocalOpIDs.removeFirst(recentLocalOpIDs.count - 32)
        }
        return key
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

    public func fetchThumbnailData(sha256: String) async throws -> Data {
        guard let activeClient = client else {
            throw AgentClientError.invalidEndpoint
        }
        return try await activeClient.fetchSpaceThumbnail(sha256: sha256)
    }

    /// Suppresses redundant self-triggered reloads when an SSE `resource.changed` echo matches
    /// an operation we just originated or an ETag we already hold.
    public func handleRemoteSpaceChanged(originOpID: String?, etag: String?) {
        if let op = originOpID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !op.isEmpty,
           recentLocalOpIDs.contains(op) {
            if let etag, !etag.isEmpty { currentETag = etag }
            return
        }
        if let etag, !etag.isEmpty, etag == currentETag {
            return
        }
        Task { [weak self] in
            await self?.refresh(minimumInterval: 0, force: true)
        }
    }

    public func refresh(minimumInterval: TimeInterval = 0, force: Bool = false) async {
        await runCoalesced(
            spaceRefresh,
            minimumInterval: minimumInterval,
            force: force,
            targetURL: cacheURL,
            setLoading: { self.isLoading = $0 && self.items.isEmpty },
            fetch: { try await $0.fetchSpace(limit: Self.defaultPageLimit, cursor: nil, ifNoneMatch: self.currentETag) },
            apply: { result, targetURL in
                self.hasLiveSpaceData = true
                self.needsServerUpgrade = false
                self.lastError = nil
                switch result {
                case .notModified(let newETag):
                    if let newETag, !newETag.isEmpty {
                        self.currentETag = newETag
                    }
                case .snapshot(let snapshot, let headerETag):
                    let resolvedETag = headerETag ?? snapshot.etag
                    self.spaceListEpoch &+= 1
                    self.loadMoreTask?.cancel()
                    self.loadMoreTask = nil
                    self.isLoadingMore = false
                    var mergedStars = Set(snapshot.starredIDs)
                    var mergedItems = snapshot.items
                    if !self.pendingStarStates.isEmpty {
                        for (id, desired) in self.pendingStarStates {
                            if desired { mergedStars.insert(id) } else { mergedStars.remove(id) }
                        }
                        mergedItems.removeAll { $0.isChatSnippet && self.pendingStarStates[$0.id] == false }
                    }
                    // Preserve any still-in-flight optimistic manual notes at the top.
                    let pendingNotes = self.items.filter(\.isOptimisticPending)
                    if !pendingNotes.isEmpty {
                        mergedItems.insert(contentsOf: pendingNotes, at: 0)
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
                    self.nextCursor = snapshot.nextCursor
                    self.hasMore = snapshot.hasMore
                    self.firstPageNextCursor = snapshot.nextCursor
                    self.firstPageHasMore = snapshot.hasMore
                    self.totalCount = snapshot.totalCount ?? mergedItems.count
                    self.currentETag = resolvedETag
                    self.persistCurrentSnapshot(serverTs: snapshot.serverTs, to: targetURL)
                }
            },
            onError: { error in
                if Self.isLegacyUpgradeRequired(error) {
                    self.needsServerUpgrade = true
                    self.lastError = nil
                } else {
                    self.lastError = error.localizedDescription
                }
            }
        )
    }

    public func loadMore() async {
        guard let activeClient = client, hasMore, !isLoadingMore, let cursor = nextCursor, !cursor.isEmpty else {
            return
        }
        let capturedGen = stateGeneration
        let capturedEpoch = spaceListEpoch
        isLoadingMore = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.stateGeneration == capturedGen, self.spaceListEpoch == capturedEpoch {
                    self.isLoadingMore = false
                    self.loadMoreTask = nil
                }
            }
            do {
                let result = try await activeClient.fetchSpace(limit: Self.defaultPageLimit, cursor: cursor, ifNoneMatch: nil)
                guard self.stateGeneration == capturedGen, self.spaceListEpoch == capturedEpoch else { return }
                if case .snapshot(let page, _) = result {
                    var existing = Set(self.items.map(\.id))
                    var appended: [SpaceItem] = []
                    for var it in page.items where !existing.contains(it.id) {
                        if it.isChatSnippet && self.pendingStarStates[it.id] == false { continue }
                        it.starred = self.starredIDs.contains(it.id)
                        existing.insert(it.id)
                        appended.append(it)
                    }
                    if !appended.isEmpty {
                        self.items.append(contentsOf: appended)
                        self.knownItemIDs.formUnion(appended.map(\.id))
                    }
                    self.nextCursor = page.nextCursor
                    self.hasMore = page.hasMore
                    if let total = page.totalCount {
                        self.totalCount = total
                    }
                }
            } catch {
                if !Task.isCancelled, self.stateGeneration == capturedGen, self.spaceListEpoch == capturedEpoch {
                    self.lastError = error.localizedDescription
                }
            }
        }
        loadMoreTask = task
        await task.value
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
                self.hasLivePrefsData = true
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
            self.hasLivePrefsData = true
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
        guard !itemID.hasPrefix("note:pending-") else {
            return starredIDs.contains(itemID)
        }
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

        let opID = UUID()
        _ = recordLocalOpID(opID)

        // Optimistic per-item update for 0ms UI feedback.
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
                if let total = totalCount { totalCount = max(0, total - 1) }
            } else {
                items[idx].starred = nextStarred
            }
        }

        // Per-item serialization queue: starring item A never blocks starring item B.
        let previousTail = starMutationTails[itemID]
        let myTailID = (starTailIDs[itemID] ?? 0) &+ 1
        starTailIDs[itemID] = myTailID
        let targetCacheURL = cacheURL
        var resolvedResult = nextStarred
        var shouldRefreshAfterStar = false
        let opTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.starTailIDs[itemID] == myTailID {
                    self.starMutationTails.removeValue(forKey: itemID)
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
                    source: source,
                    operationID: opID
                )
                guard self.stateGeneration == capturedGen else { return }
                if let newETag = resp.etag, !newETag.isEmpty {
                    self.currentETag = newETag
                }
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
                        self.persistCurrentSnapshot(serverTs: resp.serverTs, to: targetCacheURL)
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
                            if let total = self.totalCount { self.totalCount = total + 1 }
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
        starMutationTails[itemID] = opTask
        await opTask.value
        if shouldRefreshAfterStar && stateGeneration == capturedGen {
            currentETag = nil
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
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let resolvedContent = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? cleanTitle : content

        let capturedGen = stateGeneration
        let targetCacheURL = cacheURL
        let opID = UUID()
        let opKey = recordLocalOpID(opID)
        let pendingID = "note:pending-\(opKey)"
        let nowTs = Date().timeIntervalSince1970
        let optimistic = SpaceItem(
            id: pendingID,
            itemType: kind == .doc ? .doc : .note,
            badge: kind == .doc ? String(localized: "文档") : String(localized: "笔记"),
            source: .user,
            title: cleanTitle,
            excerpt: String(resolvedContent.prefix(160)),
            starred: false,
            createdAt: nowTs,
            messageID: nil,
            attachment: nil,
            thumbSHA256: nil,
            content: resolvedContent,
            isChatSnippet: false
        )
        // 0ms optimistic insertion at the top.
        items.insert(optimistic, at: 0)
        if let total = totalCount { totalCount = total + 1 }

        do {
            let resp = try await activeClient.createSpaceNote(kind: kind, title: cleanTitle, content: resolvedContent, operationID: opID)
            guard stateGeneration == capturedGen else { return nil }
            if let newETag = resp.etag, !newETag.isEmpty {
                currentETag = newETag
            }
            if let idx = items.firstIndex(where: { $0.id == pendingID }) {
                items[idx] = resp.item
            } else {
                items.removeAll { $0.id == resp.item.id }
                items.insert(resp.item, at: 0)
            }
            knownItemIDs.insert(resp.item.id)
            lastError = nil
            persistCurrentSnapshot(serverTs: resp.serverTs, to: targetCacheURL)
            return resp.item
        } catch {
            if stateGeneration == capturedGen {
                items.removeAll { $0.id == pendingID }
                if let total = totalCount { totalCount = max(0, total - 1) }
                lastError = error.localizedDescription
            }
            return nil
        }
    }

    @discardableResult
    public func deleteManualNote(itemID: String) async -> Bool {
        guard let activeClient = client, itemID.hasPrefix("note:"), !itemID.hasPrefix("note:pending-") else { return false }
        let capturedGen = stateGeneration
        let targetCacheURL = cacheURL
        let opID = UUID()
        _ = recordLocalOpID(opID)

        let removedIdx = items.firstIndex(where: { $0.id == itemID })
        let removedItem = removedIdx.map { items[$0] }
        let wasStarred = starredIDs.contains(itemID)
        items.removeAll { $0.id == itemID }
        starredIDs.remove(itemID)
        if let total = totalCount { totalCount = max(0, total - 1) }
        do {
            let resp = try await activeClient.deleteSpaceNote(itemID: itemID, operationID: opID)
            guard stateGeneration == capturedGen else { return false }
            if let newETag = resp.etag, !newETag.isEmpty {
                currentETag = newETag
            }
            lastError = nil
            persistCurrentSnapshot(serverTs: resp.serverTs, to: targetCacheURL)
            return resp.deleted
        } catch {
            if stateGeneration == capturedGen {
                if let removedItem, let removedIdx, !items.contains(where: { $0.id == removedItem.id }) {
                    items.insert(removedItem, at: min(removedIdx, items.count))
                    if let total = totalCount { totalCount = total + 1 }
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

    private static func isLegacyUpgradeRequired(_ error: Error) -> Bool {
        if case AgentClientError.http(let status, _, _, _) = error {
            return status == 404 || status == 501
        }
        return false
    }

    private func scheduleAsyncCacheLoad() {
        let capturedGen = stateGeneration
        let spaceURL = cacheURL
        let prefsURL = prefsCacheURL
        diskLoadTask?.cancel()
        guard spaceURL != nil || prefsURL != nil else { return }

        diskLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let decodedSpace: SpaceSnapshot? = spaceURL.flatMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode(SpaceSnapshot.self, from: data)
            }
            let decodedPrefs: ProfilePreferencesDocument? = prefsURL.flatMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode(ProfilePreferencesDocument.self, from: data)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.stateGeneration == capturedGen else { return }
                if let snapshot = decodedSpace, !self.hasLiveSpaceData, self.items.isEmpty {
                    self.items = snapshot.items
                    self.starredIDs = Set(snapshot.starredIDs)
                    self.nextCursor = snapshot.nextCursor
                    self.hasMore = snapshot.hasMore
                    self.firstPageNextCursor = snapshot.nextCursor
                    self.firstPageHasMore = snapshot.hasMore
                    self.totalCount = snapshot.totalCount ?? snapshot.items.count
                    self.currentETag = snapshot.etag
                    self.syncItemStarFlags()
                    self.knownItemIDs = Set(snapshot.items.map(\.id))
                }
                if let doc = decodedPrefs, !self.hasLivePrefsData, self.profilePreferences == nil {
                    self.profilePreferences = doc
                }
            }
        }
    }

    private func persistCurrentSnapshot(serverTs: Double, to targetURL: URL?) {
        // Persist first page metadata (~30-50 KB) so cold launch stays instant and bounded.
        let nonPending = items.filter { !$0.isOptimisticPending }
        let truncatedToFirstPage = nonPending.count > Self.defaultPageLimit
        let persistedItems = Array(nonPending.prefix(Self.defaultPageLimit))
        // If the user has already paginated past page 1, never stamp page-N's `hasMore=false` onto
        // a 60-item disk cache (which combined with a page-1 304 ETag would hide older pages on next launch).
        let persistedCursor = truncatedToFirstPage ? firstPageNextCursor : nextCursor
        let persistedHasMore = truncatedToFirstPage ? (firstPageHasMore || persistedCursor != nil) : hasMore
        let persistedETag = truncatedToFirstPage ? nil : currentETag
        let snapshot = SpaceSnapshot(
            items: persistedItems,
            starredIDs: Array(starredIDs).sorted(),
            nextCursor: persistedCursor,
            hasMore: persistedHasMore,
            totalCount: totalCount,
            etag: persistedETag,
            serverTs: serverTs
        )
        persistCache(snapshot, to: targetURL)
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
