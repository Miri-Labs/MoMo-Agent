import Foundation
import Testing
@testable import MoMoAgentClient

struct SpaceModelsTests {
    @Test func decodeSpaceSnapshotAndCanonicalIDs() throws {
        let json = """
        {
          "items": [
            {
              "id": "att:11111111-2222-3333-4444-555555555555",
              "item_type": "html",
              "badge": "交互页",
              "source": "momo",
              "title": "首尔周六不折返行程卡",
              "excerpt": "含布丁狗咖啡与圣水洞路线",
              "preview_lines": ["10:30 布丁狗咖啡", "13:30 圣水洞"],
              "starred": true,
              "created_at": 1735732800.0,
              "message_id": "asst-1",
              "attachment": {
                "id": "11111111-2222-3333-4444-555555555555",
                "name": "首尔周六不折返行程卡.html",
                "kind": "document",
                "media_type": "text/html",
                "byte_count": 4096,
                "asset_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
              },
              "is_chat_snippet": false
            }
          ],
          "starred_ids": ["att:11111111-2222-3333-4444-555555555555"],
          "server_ts": 1735732810.5
        }
        """
        let snapshot = try JSONDecoder().decode(SpaceSnapshot.self, from: Data(json.utf8))
        #expect(snapshot.items.count == 1)
        #expect(snapshot.items[0].itemType == .html)
        #expect(snapshot.items[0].previewLines == ["10:30 布丁狗咖啡", "13:30 圣水洞"])
        #expect(snapshot.items[0].attachment?.displayTitleWithoutExtension == "首尔周六不折返行程卡")
        #expect(snapshot.starredIDs == ["att:11111111-2222-3333-4444-555555555555"])

        let uuid = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        #expect(SpaceItem.attachmentItemID(for: uuid) == "att:11111111-2222-3333-4444-555555555555")
        #expect(SpaceItem.messageItemID(for: "11111111-2222-3333-4444-555555555555:user") == "msg:user-11111111-2222-3333-4444-555555555555")
        #expect(ConversationDomainResource(rawValue: "space") == .space)
    }

    @Test func decodeProfilePreferencesDocument() throws {
        let json = """
        {
          "path": "PROACTIVE_PREFERENCES.md",
          "content": "# 偏好\\n- 极简直接",
          "updated_at": 1735732800.0,
          "companion_days": 68,
          "memory_count": 40,
          "is_default": false
        }
        """
        let doc = try JSONDecoder().decode(ProfilePreferencesDocument.self, from: Data(json.utf8))
        #expect(doc.path == "PROACTIVE_PREFERENCES.md")
        #expect(doc.companionDays == 68)
        #expect(doc.memoryCount == 40)
        #expect(!doc.isDefault)
    }

    @MainActor
    @Test func scopeIsolationAndInvalidatePreventsCrossWorkspaceLeak() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("space-scope-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transportA = SpaceMockTransport(
            items: [SpaceItem(id: "att:a", itemType: .html, badge: "交互页", source: .momo, title: "Workspace A Item", excerpt: "A", createdAt: 100)],
            starredIDs: ["att:a"],
            prefsContent: "# Workspace A Prefs"
        )
        let transportB = SpaceMockTransport(
            items: [SpaceItem(id: "att:b", itemType: .note, badge: "笔记", source: .user, title: "Workspace B Item", excerpt: "B", createdAt: 200)],
            starredIDs: [],
            prefsContent: "# Workspace B Prefs"
        )
        let clientA = try makeSpaceClient(transport: transportA)
        let clientB = try makeSpaceClient(transport: transportB)

        let store = SpaceStore(cacheDirectory: dir)
        store.configure(client: clientA, scope: "workspace-A")
        await store.refresh(force: true)
        await store.refreshProfilePreferences(force: true)
        #expect(store.items.map(\.id) == ["att:a"])
        #expect(store.starredIDs == ["att:a"])
        #expect(store.profilePreferences?.content == "# Workspace A Prefs")

        // Switch to workspace B -> must clear workspace A in-memory state immediately before network finishes.
        store.configure(client: clientB, scope: "workspace-B")
        #expect(store.items.isEmpty)
        #expect(store.starredIDs.isEmpty)
        #expect(store.profilePreferences == nil)

        await store.refresh(force: true)
        await store.refreshProfilePreferences(force: true)
        #expect(store.items.map(\.id) == ["att:b"])
        #expect(store.starredIDs.isEmpty)
        #expect(store.profilePreferences?.content == "# Workspace B Prefs")

        // Invalidate / resetForMigration clears all in-memory state & drains disk cache.
        await store.resetForMigration()
        #expect(store.items.isEmpty)
        #expect(store.starredIDs.isEmpty)
        #expect(store.profilePreferences == nil)
        #expect(!store.hasUnseenItems)

        // Fresh store restores each scope cleanly from its isolated disk directory.
        let coldA = SpaceStore(cacheDirectory: dir, scope: "workspace-A")
        #expect(coldA.items.map(\.id) == ["att:a"])
        #expect(coldA.starredIDs == ["att:a"])
        #expect(coldA.profilePreferences?.content == "# Workspace A Prefs")

        let coldB = SpaceStore(cacheDirectory: dir, scope: "workspace-B")
        #expect(coldB.items.map(\.id) == ["att:b"])
        #expect(coldB.starredIDs.isEmpty)
        #expect(coldB.profilePreferences?.content == "# Workspace B Prefs")
    }

    @MainActor
    @Test func concurrentStarTogglesIsolateFailureAndPreserveOrder() async throws {
        let transport = SpaceMockTransport(
            items: [
                SpaceItem(id: "att:a", itemType: .doc, badge: "文档", source: .momo, title: "A", excerpt: "", createdAt: 100),
                SpaceItem(id: "att:b", itemType: .doc, badge: "文档", source: .momo, title: "B", excerpt: "", createdAt: 90),
            ],
            starredIDs: [],
            prefsContent: "# Prefs"
        )
        await transport.setFailingStarItemIDs(["att:a"])
        await transport.setStarDelayMilliseconds(40)
        let client = try makeSpaceClient(transport: transport)
        let store = SpaceStore()
        store.configure(client: client, scope: "ws-star-race")
        await store.refresh(force: true)

        // Fire star A (will fail) and star B (will succeed) concurrently.
        async let resA = store.toggleStar(itemID: "att:a")
        async let resB = store.toggleStar(itemID: "att:b")
        let (finalA, finalB) = await (resA, resB)

        #expect(!finalA)
        #expect(finalB)
        #expect(!store.isStarred("att:a"))
        #expect(store.isStarred("att:b"))
        #expect(store.items.first(where: { $0.id == "att:a" })?.starred == false)
        #expect(store.items.first(where: { $0.id == "att:b" })?.starred == true)

        // Rapid double-toggle on B: unstar then re-star -> executed strictly in order.
        await transport.clearRecordedStarRequests()
        async let t1 = store.toggleStar(itemID: "att:b")
        async let t2 = store.toggleStar(itemID: "att:b")
        _ = await (t1, t2)
        let recorded = await transport.recordedStarRequests()
        #expect(recorded.map(\.starred) == [false, true])
        #expect(store.isStarred("att:b"))
        #expect(store.items.first(where: { $0.id == "att:b" })?.starred == true)

        // Rapid double-toggle on A when BOTH fail -> must roll back to true server baseline (false), not stale optimistic true.
        await transport.clearRecordedStarRequests()
        async let f1 = store.toggleStar(itemID: "att:a")
        async let f2 = store.toggleStar(itemID: "att:a")
        let (_, finalF2) = await (f1, f2)
        #expect(!finalF2)
        #expect(!store.isStarred("att:a"))
        #expect(store.items.first(where: { $0.id == "att:a" })?.starred == false)
    }

    @MainActor
    @Test func concurrentForcedRefreshesCoalesceWithoutOverlap() async throws {
        let transport = SpaceMockTransport(
            items: [SpaceItem(id: "att:1", itemType: .doc, badge: "文档", source: .momo, title: "One", excerpt: "", createdAt: 100)],
            starredIDs: [],
            prefsContent: "# Prefs"
        )
        await transport.setSpaceDelayMilliseconds(60)
        let client = try makeSpaceClient(transport: transport)
        let store = SpaceStore()
        store.configure(client: client, scope: "ws-refresh-race")

        let first = Task { @MainActor in await store.refresh(force: true) }
        try await Task.sleep(for: .milliseconds(15))
        let second = Task { @MainActor in await store.refresh(force: true) }
        let third = Task { @MainActor in await store.refresh(force: true) }
        await first.value
        await second.value
        await third.value

        let stats = await transport.spaceFetchStats()
        #expect(stats.maxConcurrent == 1)
        #expect(stats.total == 2)
    }

    @MainActor
    @Test func offlineCreateNoteAndSavePreferencesSurfaceErrors() async {
        let store = SpaceStore()
        let created = await store.createNote(kind: .note, title: "离线笔记", content: "内容")
        #expect(created == nil)
        #expect(store.lastError != nil)

        let saved = await store.saveProfilePreferences(content: "# 离线偏好")
        #expect(!saved)
        #expect(store.preferencesError != nil)
    }
}

private func makeSpaceClient(transport: SpaceMockTransport) throws -> AgentClient {
    try AgentClient(
        baseURL: URL(string: "https://mac.local")!,
        credential: "test-token",
        assistantID: UUID(),
        transport: transport
    )
}

private actor SpaceMockTransport: AgentTransport {
    struct StarRequest: Sendable {
        let itemID: String
        let starred: Bool
    }

    nonisolated var requiresExclusiveRouting: Bool { true }

    private var items: [SpaceItem]
    private var starredIDs: Set<String>
    private var prefsContent: String
    private var failingStarItemIDs: Set<String> = []
    private var starDelayMs: UInt64 = 0
    private var spaceDelayMs: UInt64 = 0
    private var activeSpaceFetches = 0
    private var maxConcurrentSpaceFetches = 0
    private var totalSpaceFetches = 0
    private var starLog: [StarRequest] = []

    init(items: [SpaceItem], starredIDs: Set<String>, prefsContent: String) {
        self.items = items
        self.starredIDs = starredIDs
        self.prefsContent = prefsContent
    }

    func setFailingStarItemIDs(_ ids: Set<String>) { failingStarItemIDs = ids }
    func setStarDelayMilliseconds(_ ms: UInt64) { starDelayMs = ms }
    func setSpaceDelayMilliseconds(_ ms: UInt64) { spaceDelayMs = ms }
    func clearRecordedStarRequests() { starLog.removeAll() }
    func recordedStarRequests() -> [StarRequest] { starLog }
    func spaceFetchStats() -> (total: Int, maxConcurrent: Int) { (totalSpaceFetches, maxConcurrentSpaceFetches) }

    func open(_ request: URLRequest) async throws -> AgentByteStream? {
        guard let path = request.url?.path else {
            return jsonStream(status: 400, data: Data("{}".utf8))
        }
        switch path {
        case "/momo/v1/space":
            totalSpaceFetches += 1
            activeSpaceFetches += 1
            maxConcurrentSpaceFetches = max(maxConcurrentSpaceFetches, activeSpaceFetches)
            defer { activeSpaceFetches -= 1 }
            if spaceDelayMs > 0 {
                try? await Task.sleep(for: .milliseconds(spaceDelayMs))
            }
            let currentItems = items.map { item -> SpaceItem in
                var copy = item
                copy.starred = starredIDs.contains(item.id)
                return copy
            }
            let snap = SpaceSnapshot(items: currentItems, starredIDs: Array(starredIDs).sorted(), serverTs: Date().timeIntervalSince1970)
            return jsonStream(status: 200, data: try JSONEncoder().encode(snap))

        case "/momo/v1/profile/preferences":
            let doc = ProfilePreferencesDocument(
                path: "PROACTIVE_PREFERENCES.md",
                content: prefsContent,
                updatedAt: Date().timeIntervalSince1970,
                companionDays: 7,
                memoryCount: 12,
                isDefault: false
            )
            return jsonStream(status: 200, data: try JSONEncoder().encode(doc))

        case "/momo/v1/space/star":
            if starDelayMs > 0 {
                try? await Task.sleep(for: .milliseconds(starDelayMs))
            }
            let obj = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
            let itemID = obj["item_id"] as? String ?? ""
            let starred = obj["starred"] as? Bool ?? false
            starLog.append(StarRequest(itemID: itemID, starred: starred))
            if failingStarItemIDs.contains(itemID) {
                return jsonStream(status: 500, data: Data(#"{"error":{"code":"server_error","message":"star failed"}}"#.utf8))
            }
            if starred { starredIDs.insert(itemID) } else { starredIDs.remove(itemID) }
            let resp = SpaceStarResponse(ok: true, itemID: itemID, starred: starred, starredIDs: Array(starredIDs).sorted(), serverTs: Date().timeIntervalSince1970)
            return jsonStream(status: 200, data: try JSONEncoder().encode(resp))

        default:
            return jsonStream(status: 404, data: Data("{}".utf8))
        }
    }

    private func jsonStream(status: Int, data: Data) -> AgentByteStream {
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return AgentByteStream(status: status, contentType: "application/json", chunks: stream)
    }
}
