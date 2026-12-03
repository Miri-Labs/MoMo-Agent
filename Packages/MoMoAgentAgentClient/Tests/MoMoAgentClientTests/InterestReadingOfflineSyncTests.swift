import Foundation
import XCTest
@testable import MoMoAgentClient

final class InterestReadingOfflineSyncTests: XCTestCase, @unchecked Sendable {
    @MainActor
    func testOfflineTodoToggleConfirmDismissPersistAcrossRelaunchAndFlushOnReconnect() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let transport = TodaySyncMockTransport(initialTodos: [
            TodayTodoItem(id: "t1", day: "2026-12-03", category: .work, title: "确认发布节奏", status: .suggested, completed: false),
            TodayTodoItem(id: "t2", day: "2026-12-03", category: .work, title: "复盘测试报告", status: .confirmed, completed: false),
            TodayTodoItem(id: "t3", day: "2026-12-03", category: .life, title: "买咖啡豆", status: .suggested, completed: false),
        ])
        let client = try makeClient(transport: transport)
        let store = InterestReadingStore(directory: dir)
        store.configure(client: client, scope: "workspace-offline-test")
        await store.refresh(minimumInterval: 0)
        XCTAssertEqual(store.todos.count, 3)

        // Go completely offline (like subway / airplane mode / Mac sleeping).
        await transport.setOffline(true)

        let t1 = try XCTUnwrap(store.todos.first { $0.id == "t1" })
        let t2 = try XCTUnwrap(store.todos.first { $0.id == "t2" })
        let t3 = try XCTUnwrap(store.todos.first { $0.id == "t3" })

        store.confirmTodo(t1)
        store.toggleTodo(t2)
        store.dismissTodo(t3)

        // Optimistic updates apply synchronously with zero error banner.
        XCTAssertEqual(store.todos.first { $0.id == "t1" }?.status, .confirmed)
        XCTAssertEqual(store.todos.first { $0.id == "t2" }?.completed, true)
        XCTAssertNil(store.todos.first { $0.id == "t3" })
        XCTAssertTrue(store.hasPendingMutations)
        XCTAssertEqual(store.pendingMutationCount, 3)

        let flushedOffline = await store.flushPendingMutations()
        XCTAssertFalse(flushedOffline)
        XCTAssertNil(store.error, "Offline todo mutations must not surface an error banner")
        XCTAssertTrue(store.hasDeferredTodoSync)
        await store.waitForPendingDiskWrites()

        // Simulate app termination and cold relaunch while STILL offline.
        let relaunched = InterestReadingStore(directory: dir)
        relaunched.configure(client: client, scope: "workspace-offline-test")
        XCTAssertEqual(relaunched.todos.first { $0.id == "t1" }?.status, .confirmed)
        XCTAssertEqual(relaunched.todos.first { $0.id == "t2" }?.completed, true)
        XCTAssertNil(relaunched.todos.first { $0.id == "t3" })
        XCTAssertTrue(relaunched.hasPendingMutations)
        XCTAssertTrue(relaunched.hasDeferredTodoSync)

        // Mac reconnects: flush pushes queued mutations before refreshing.
        await transport.setOffline(false)
        let flushedOnline = await relaunched.flushPendingMutations()
        XCTAssertTrue(flushedOnline)
        XCTAssertFalse(relaunched.hasPendingMutations)
        XCTAssertFalse(relaunched.hasDeferredTodoSync)

        let serverTodos = await transport.currentTodos()
        XCTAssertEqual(serverTodos.first { $0.id == "t1" }?.status, .confirmed)
        XCTAssertEqual(serverTodos.first { $0.id == "t2" }?.completed, true)
        XCTAssertNil(serverTodos.first { $0.id == "t3" })

        // Subsequent pull from Mac preserves all synced mutations.
        await relaunched.refresh(minimumInterval: 0)
        XCTAssertEqual(relaunched.todos.first { $0.id == "t1" }?.status, .confirmed)
        XCTAssertEqual(relaunched.todos.first { $0.id == "t2" }?.completed, true)
        XCTAssertNil(relaunched.todos.first { $0.id == "t3" })
    }

    @MainActor
    func testRapidDoubleTapDuringWeakNetworkConvergesWithoutSnapBack() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let transport = TodaySyncMockTransport(initialTodos: [
            TodayTodoItem(id: "t1", day: "2026-12-03", category: .work, title: "发周报", status: .confirmed, completed: false),
        ])
        let gate = AsyncStream<Void>.makeStream()
        let firstPostStarted = expectation(description: "First toggle request started")
        await transport.holdFirstToggle(stream: gate.stream) {
            firstPostStarted.fulfill()
        }

        let client = try makeClient(transport: transport)
        let store = InterestReadingStore(directory: dir)
        store.configure(client: client, scope: "workspace-race-test")
        await store.refresh(minimumInterval: 0)

        let t1 = try XCTUnwrap(store.todos.first { $0.id == "t1" })
        // First tap: check off -> starts POST #1 (completed=true) and holds at gate.
        store.toggleTodo(t1)
        XCTAssertEqual(store.todos.first { $0.id == "t1" }?.completed, true)
        await fulfillment(of: [firstPostStarted], timeout: 5)

        // Second tap while POST #1 is still in flight: uncheck -> must NOT snap back when POST #1 finishes.
        store.toggleTodo(t1)
        XCTAssertEqual(store.todos.first { $0.id == "t1" }?.completed, false)

        // Release POST #1; flush loop must ignore stale completed=true reply and send POST #2 (completed=false).
        gate.continuation.finish()
        let flushed = await store.flushPendingMutations()
        XCTAssertTrue(flushed)
        XCTAssertFalse(store.hasPendingMutations)
        XCTAssertEqual(store.todos.first { $0.id == "t1" }?.completed, false)

        let serverState = await transport.currentTodos()
        XCTAssertEqual(serverState.first { $0.id == "t1" }?.completed, false)
        let toggleValues = await transport.recordedToggleValues()
        XCTAssertEqual(toggleValues, [true, false])
    }

    @MainActor
    func testRefreshWithinMinimumIntervalStillFlushesPendingMutations() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let transport = TodaySyncMockTransport(initialTodos: [
            TodayTodoItem(id: "t1", day: "2026-12-03", category: .life, title: "取快递", status: .confirmed, completed: false),
        ])
        let client = try makeClient(transport: transport)
        let store = InterestReadingStore(directory: dir)
        store.configure(client: client, scope: "workspace-throttle-test")
        await store.refresh(minimumInterval: 0)

        await transport.setOffline(true)
        let t1 = try XCTUnwrap(store.todos.first { $0.id == "t1" })
        store.toggleTodo(t1)
        _ = await store.flushPendingMutations()
        XCTAssertTrue(store.hasPendingMutations)

        // Reconnect immediately (within 60s refresh throttle): refresh(minimumInterval: 60) must still flush!
        await transport.setOffline(false)
        await store.refresh(minimumInterval: 60)
        XCTAssertFalse(store.hasPendingMutations)
        let serverTodos = await transport.currentTodos()
        XCTAssertEqual(serverTodos.first { $0.id == "t1" }?.completed, true)
    }

    @MainActor
    func testPermanent404DropsStaleMutationWithoutBlockingRemainingQueue() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let transport = TodaySyncMockTransport(initialTodos: [
            TodayTodoItem(id: "t_gone", day: "2026-12-03", category: .work, title: "已重建移除的待办", status: .confirmed, completed: false),
            TodayTodoItem(id: "t_keep", day: "2026-12-03", category: .work, title: "保留的待办", status: .confirmed, completed: false),
        ])
        let client = try makeClient(transport: transport)
        let store = InterestReadingStore(directory: dir)
        store.configure(client: client, scope: "workspace-404-test")
        await store.refresh(minimumInterval: 0)

        await transport.setOffline(true)
        let gone = try XCTUnwrap(store.todos.first { $0.id == "t_gone" })
        let keep = try XCTUnwrap(store.todos.first { $0.id == "t_keep" })
        store.toggleTodo(gone)
        store.toggleTodo(keep)
        _ = await store.flushPendingMutations()
        XCTAssertEqual(store.pendingMutationCount, 2)

        // While offline, Mac regenerated todos so t_gone no longer exists on server.
        await transport.removeServerTodo(id: "t_gone")
        await transport.setOffline(false)

        let flushed = await store.flushPendingMutations()
        XCTAssertTrue(flushed)
        XCTAssertFalse(store.hasPendingMutations)
        let serverTodos = await transport.currentTodos()
        XCTAssertEqual(serverTodos.first { $0.id == "t_keep" }?.completed, true)
    }

    @MainActor
    func testInvalidatePreservesPendingMutationsAndReconfigureFlushes() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let transport = TodaySyncMockTransport(initialTodos: [
            TodayTodoItem(id: "t1", day: "2026-12-03", category: .work, title: "同步离线待办", status: .confirmed, completed: false),
        ])
        let client = try makeClient(transport: transport)
        let store = InterestReadingStore(directory: dir)
        store.configure(client: client, scope: "workspace-invalidate-test")
        await store.refresh(minimumInterval: 0)

        // Client disconnected / invalidated while user is offline.
        store.invalidate()
        XCTAssertFalse(store.isConfigured)

        let t1 = try XCTUnwrap(store.todos.first { $0.id == "t1" })
        store.toggleTodo(t1)
        XCTAssertEqual(store.todos.first { $0.id == "t1" }?.completed, true)
        XCTAssertTrue(store.hasPendingMutations)
        XCTAssertTrue(store.hasDeferredTodoSync)

        // Re-attaching client for the same scope preserves and flushes queued mutations.
        store.configure(client: client, scope: "workspace-invalidate-test")
        let flushed = await store.flushPendingMutations()
        XCTAssertTrue(flushed)
        XCTAssertFalse(store.hasPendingMutations)
        let serverTodos = await transport.currentTodos()
        XCTAssertEqual(serverTodos.first { $0.id == "t1" }?.completed, true)
    }

    @MainActor
    func testStaleServerEditionOverlayProtectsLocalPendingMutations() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let transport = TodaySyncMockTransport(initialTodos: [
            TodayTodoItem(id: "t1", day: "2026-12-03", category: .work, title: "写发布说明", status: .confirmed, completed: false),
            TodayTodoItem(id: "t2", day: "2026-12-03", category: .life, title: "整理桌面", status: .confirmed, completed: false),
        ])
        let client = try makeClient(transport: transport)
        let store = InterestReadingStore(directory: dir)
        store.configure(client: client, scope: "workspace-overlay-test")
        await store.refresh(minimumInterval: 0)

        // Hold mutation POSTs offline while still allowing edition GET to simulate a stale pull racing an unsent write.
        await transport.setMutationsOffline(true)
        let t1 = try XCTUnwrap(store.todos.first { $0.id == "t1" })
        let t2 = try XCTUnwrap(store.todos.first { $0.id == "t2" })
        store.toggleTodo(t1)
        store.dismissTodo(t2)
        _ = await store.flushPendingMutations()

        // Selecting/refreshing day returns stale server todos (t1 completed=false, t2 still present),
        // yet local overlay must keep t1 completed=true and t2 dismissed!
        await store.selectDay("2026-12-03")
        XCTAssertEqual(store.todos.first { $0.id == "t1" }?.completed, true)
        XCTAssertNil(store.todos.first { $0.id == "t2" })
        XCTAssertTrue(store.hasPendingMutations)
    }

    // MARK: - Helpers

    private func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-today-offline-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeClient(transport: TodaySyncMockTransport) throws -> AgentClient {
        try AgentClient(
            baseURL: XCTUnwrap(URL(string: "https://mac.local")),
            credential: "test-token",
            assistantID: UUID(),
            transport: transport
        )
    }
}

private actor TodaySyncMockTransport: AgentTransport {
    nonisolated var requiresExclusiveRouting: Bool { true }

    private var offline = false
    private var mutationsOffline = false
    private var todos: [TodayTodoItem]
    private var toggleValues: [Bool] = []
    private var firstToggleBarrier: (stream: AsyncStream<Void>, started: @Sendable () -> Void)?
    private var toggleCount = 0

    init(initialTodos: [TodayTodoItem]) {
        self.todos = initialTodos
    }

    func setOffline(_ value: Bool) {
        offline = value
    }

    func setMutationsOffline(_ value: Bool) {
        mutationsOffline = value
    }

    func removeServerTodo(id: String) {
        todos.removeAll { $0.id == id }
    }

    func holdFirstToggle(stream: AsyncStream<Void>, started: @escaping @Sendable () -> Void) {
        firstToggleBarrier = (stream, started)
    }

    func currentTodos() -> [TodayTodoItem] {
        todos
    }

    func recordedToggleValues() -> [Bool] {
        toggleValues
    }

    func open(_ request: URLRequest) async throws -> AgentByteStream? {
        if offline {
            throw URLError(.notConnectedToInternet)
        }
        guard let url = request.url else {
            return jsonStream(status: 400, object: ["error": "missing url"])
        }
        let path = url.path
        if mutationsOffline && path.contains("/todos/") {
            throw URLError(.timedOut)
        }
        let bodyDict = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]

        switch path {
        case "/momo/v1/briefing/edition":
            let edition = TodayEdition(
                day: "2026-12-03",
                briefingMarkdown: "## 今日脉络\n- 正常推进",
                briefingGeneratedAt: 1_764_720_000,
                todosUpdatedAt: 1_764_720_000,
                updatedAt: 1_764_720_000,
                reading: InterestReadingFeed(day: "2026-12-03", status: "empty", generatedAt: 1_764_720_000, items: [], generating: false),
                todos: todos,
                todosGenerating: false,
                availableDays: ["2026-12-03"]
            )
            return try encodableStream(status: 200, value: edition)

        case "/momo/v1/briefing/editions":
            return jsonStream(status: 200, object: ["editions": []])

        case "/momo/v1/briefing/todos/confirm":
            let id = bodyDict["id"] as? String ?? ""
            guard let idx = todos.firstIndex(where: { $0.id == id }) else {
                return jsonStream(status: 404, object: ["error": ["code": "not_found", "message": "Todo not found"]])
            }
            todos[idx].status = .confirmed
            return try encodableStream(status: 200, value: TodoItemEnvelope(item: todos[idx]))

        case "/momo/v1/briefing/todos/delegate":
            let id = bodyDict["id"] as? String ?? ""
            guard let idx = todos.firstIndex(where: { $0.id == id }) else {
                return jsonStream(status: 404, object: ["error": ["code": "not_found", "message": "Todo not found"]])
            }
            todos[idx].status = .confirmed
            return try encodableStream(status: 200, value: TodoItemEnvelope(item: todos[idx]))

        case "/momo/v1/briefing/todos/toggle":
            toggleCount += 1
            let id = bodyDict["id"] as? String ?? ""
            let completed = bodyDict["completed"] as? Bool ?? true
            toggleValues.append(completed)
            if toggleCount == 1, let barrier = firstToggleBarrier {
                firstToggleBarrier = nil
                barrier.started()
                for await _ in barrier.stream {}
            }
            guard let idx = todos.firstIndex(where: { $0.id == id }) else {
                return jsonStream(status: 404, object: ["error": ["code": "not_found", "message": "Todo not found"]])
            }
            todos[idx].completed = completed
            if completed { todos[idx].status = .confirmed }
            return try encodableStream(status: 200, value: TodoItemEnvelope(item: todos[idx]))

        case "/momo/v1/briefing/todos/dismiss":
            let id = bodyDict["id"] as? String ?? ""
            todos.removeAll { $0.id == id }
            return jsonStream(status: 200, object: ["ok": true])

        default:
            return jsonStream(status: 404, object: ["error": ["code": "not_found", "message": path]])
        }
    }

    private struct TodoItemEnvelope: Encodable {
        let item: TodayTodoItem
    }

    private func encodableStream<T: Encodable>(status: Int, value: T) throws -> AgentByteStream {
        let data = try JSONEncoder().encode(value)
        return byteStream(status: status, data: data)
    }

    private func jsonStream(status: Int, object: Any) -> AgentByteStream {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return byteStream(status: status, data: data)
    }

    private func byteStream(status: Int, data: Data) -> AgentByteStream {
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return AgentByteStream(status: status, contentType: "application/json", chunks: stream)
    }
}
