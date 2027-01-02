import AVFAudio
import Network
import Security
import UIKit
import UserNotifications
import XCTest
import MoMoAgentClient
import MoMoArchive
@testable import MoMoAgent

@MainActor final class PhoneContextDeliveryTests: XCTestCase {
    func testSuccessfulPassCanKeepFutureStickerChecksScheduledWithoutSpinningOrReportingFailure() async {
        let completed = expectation(description: "This background pass completed")
        var calls = 0, scheduled: [Bool] = []
        let delivery = PhoneContextDelivery(needsDelivery: { true }, deliver: { calls += 1 },
            prepare: {}, suspend: {}, cancel: {}, schedule: { scheduled.append($0) },
            begin: { _ in XCTFail("System supplied execution time"); return .invalid }, end: { _ in XCTFail() })
        delivery.requestWithSystemGrant(id: UUID()) { success in
            XCTAssertTrue(success, "Waiting for a future Mac result is not a failed OS task")
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(scheduled, [true, true])
        XCTAssertFalse(delivery.isActive)
    }

    func testSystemWakeUsesItsOwnGrantAndCompletesExactlyOnce() async {
        let completed = expectation(description: "System task completed")
        var dirty = true, completions: [Bool] = []
        let id = UUID()
        let delivery = PhoneContextDelivery(needsDelivery: { dirty }, deliver: { dirty = false },
            prepare: {}, suspend: {}, cancel: { XCTFail("Completed system work is not cancelled") },
            schedule: { _ in }, begin: { _ in XCTFail("The scheduler already supplied runtime"); return .invalid },
            end: { _ in XCTFail("No UIKit token exists") })
        delivery.requestWithSystemGrant(id: id) { completions.append($0); completed.fulfill() }
        await fulfillment(of: [completed], timeout: 5)
        delivery.expireSystemGrant(id: id)
        XCTAssertEqual(completions, [true])
        XCTAssertFalse(delivery.isActive)
    }

    func testBackgroundChangeUploadsAndCoalescesChangesDuringUpload() async throws {
        let entered = expectation(description: "Upload started")
        let finished = expectation(description: "Transport released")
        let gate = AsyncStream<Void>.makeStream()
        var dirty = true, calls = 0, prepares = 0
        var expirations: [@MainActor @Sendable () -> Void] = []
        var ends: [Int] = [], scheduled: [Bool] = []
        let delivery = PhoneContextDelivery(needsDelivery: { dirty }, deliver: {
            calls += 1
            if calls == 1 {
                entered.fulfill()
                for await _ in gate.stream { break }
            }
            try Task.checkCancellation()
            dirty = false
        }, prepare: { prepares += 1 }, suspend: { finished.fulfill() },
        cancel: {}, schedule: { scheduled.append($0) }, begin: {
            expirations.append($0); return UIBackgroundTaskIdentifier(rawValue: expirations.count)
        }, end: { ends.append($0.rawValue) })
        delivery.request()
        await fulfillment(of: [entered], timeout: 5)
        delivery.request(); delivery.request()
        XCTAssertEqual(prepares, 1)
        XCTAssertTrue(delivery.isActive)
        gate.continuation.yield(()); gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(calls, 2, "Changes during one upload need one follow-up pass, not parallel sends")
        XCTAssertEqual(ends, [1])
        XCTAssertEqual(scheduled, [true, false])
        XCTAssertFalse(delivery.isActive)
    }

    func testDeniedBackgroundTimeKeepsPendingWorkForSystemRetry() {
        var scheduled = false
        let delivery = PhoneContextDelivery(needsDelivery: { true }, deliver: { XCTFail("No OS grant") },
            prepare: { XCTFail("Do not open a transport without OS time") }, suspend: {}, cancel: {},
            schedule: { scheduled = $0 }, begin: { _ in .invalid }, end: { _ in XCTFail("No token to end") })
        delivery.request()
        XCTAssertTrue(scheduled)
        XCTAssertFalse(delivery.isActive)
    }

    func testFailureDoesNotSpinOrAcknowledgePendingWork() async {
        let finished = expectation(description: "Failed delivery released transport")
        var attempts = 0, ends = 0, pending = false
        let delivery = PhoneContextDelivery(needsDelivery: { true }, deliver: {
            attempts += 1; throw URLError(.notConnectedToInternet)
        }, prepare: {}, suspend: { finished.fulfill() }, cancel: {}, schedule: { pending = $0 },
        begin: { _ in UIBackgroundTaskIdentifier(rawValue: 1) }, end: { _ in ends += 1 })
        delivery.request()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(ends, 1)
        XCTAssertTrue(pending)
    }

    func testExpirationEndsImmediatelyAndStaleCallbackCannotCancelNextUpload() async {
        let first = expectation(description: "First upload started")
        let second = expectation(description: "Replacement upload started")
        let released = expectation(description: "Transport released twice"); released.expectedFulfillmentCount = 2
        let gates = [AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream()]
        var calls = 0, ends: [Int] = [], cancellations = 0
        var expirations: [@MainActor @Sendable () -> Void] = []
        let delivery = PhoneContextDelivery(needsDelivery: { true }, deliver: {
            calls += 1
            if calls == 1 { first.fulfill() } else { second.fulfill() }
            for await _ in gates[calls - 1].stream { break }
            try Task.checkCancellation()
        }, prepare: {}, suspend: {
            XCTAssertEqual(cancellations, calls, "Cancel inner synchronization before releasing its transport")
            released.fulfill()
        }, cancel: { cancellations += 1 }, schedule: { _ in },
        begin: { expirations.append($0); return UIBackgroundTaskIdentifier(rawValue: expirations.count) },
        end: { ends.append($0.rawValue) })
        delivery.request()
        await fulfillment(of: [first], timeout: 5)
        expirations[0]()
        XCTAssertEqual(ends, [1])
        XCTAssertEqual(cancellations, 1)
        delivery.request()
        await fulfillment(of: [second], timeout: 5)
        expirations[0]()
        XCTAssertTrue(delivery.isActive)
        XCTAssertEqual(cancellations, 1)
        expirations[1]()
        await fulfillment(of: [released], timeout: 5)
        XCTAssertEqual(ends, [1, 2])
        for gate in gates { gate.continuation.finish() }
    }

    func testTimeBudgetCancelsSlowUploadAndRetainsRetry() async {
        let ended = expectation(description: "Deadline ended the grant")
        let gate = AsyncStream<Void>.makeStream()
        var cancelled = false, pending = false
        let delivery = PhoneContextDelivery(needsDelivery: { true }, deliver: {
            for await _ in gate.stream { break }
            try Task.checkCancellation()
        }, prepare: {}, suspend: {}, cancel: { cancelled = true }, schedule: { pending = $0 },
        begin: { _ in UIBackgroundTaskIdentifier(rawValue: 1) }, end: { _ in ended.fulfill() },
        budget: .milliseconds(30))
        delivery.request()
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertTrue(cancelled)
        XCTAssertTrue(pending)
        XCTAssertFalse(delivery.isActive)
        XCTAssertNil(delivery.currentPassDeadline)
        gate.continuation.finish()
    }

    func testCurrentPassDeadlineIsExposedDuringActivePassAndClearedOnFinish() async {
        let entered = expectation(description: "Pass entered")
        let finished = expectation(description: "Pass finished")
        let gate = AsyncStream<Void>.makeStream()
        var dirty = true
        var observedDeadline: ContinuousClock.Instant?
        var deliveryRef: PhoneContextDelivery?
        let delivery = PhoneContextDelivery(needsDelivery: { dirty }, deliver: {
            observedDeadline = deliveryRef?.currentPassDeadline
            entered.fulfill()
            for await _ in gate.stream { break }
            dirty = false
        }, prepare: {}, suspend: { finished.fulfill() }, cancel: {}, schedule: { _ in },
        begin: { _ in UIBackgroundTaskIdentifier(rawValue: 1) }, end: { _ in },
        budget: .seconds(25))
        deliveryRef = delivery
        XCTAssertNil(delivery.currentPassDeadline)
        let before = ContinuousClock.now
        delivery.request()
        await fulfillment(of: [entered], timeout: 5)
        let deadline = try? XCTUnwrap(observedDeadline)
        XCTAssertNotNil(deadline)
        if let deadline {
            let delta = before.duration(to: deadline)
            XCTAssertGreaterThanOrEqual(delta, .seconds(24))
            XCTAssertLessThanOrEqual(delta, .seconds(27))
        }
        gate.continuation.yield(()); gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertNil(delivery.currentPassDeadline)
    }

    func testHandOffToForegroundReleasesGrantWithoutCancellingOrSuspending() async {
        let entered = expectation(description: "Background pass entered")
        let deliverFinished = expectation(description: "Detached background pass wound down cleanly")
        let gate = AsyncStream<Void>.makeStream()
        var ends = 0, cancels = 0, suspends = 0, sysResults: [Bool] = []
        var taskWasCancelledDuringDeliver: Bool?
        let delivery = PhoneContextDelivery(
            needsDelivery: { true },
            deliver: {
                entered.fulfill()
                for await _ in gate.stream { break }
                taskWasCancelledDuringDeliver = Task.isCancelled
                deliverFinished.fulfill()
            },
            prepare: {},
            suspend: { suspends += 1 },
            cancel: { cancels += 1 },
            schedule: { _ in },
            begin: { _ in UIBackgroundTaskIdentifier(rawValue: 7) },
            end: { _ in ends += 1 },
            budget: .milliseconds(80)
        )
        delivery.request()
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertTrue(delivery.isActive)

        // Foreground takeover must cancel the 25s background deadline and release the UIKit grant
        // WITHOUT cancelling the in-flight chunk, calling cancel(), or calling suspend().
        delivery.handOffToForeground()
        XCTAssertFalse(delivery.isActive)
        XCTAssertNil(delivery.currentPassDeadline)
        XCTAssertEqual(ends, 1)
        XCTAssertEqual(cancels, 0)
        XCTAssertEqual(suspends, 0)

        // Wait past the original 80ms budget to prove the cancelled timer never fires expire().
        try? await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(cancels, 0)
        XCTAssertEqual(suspends, 0)

        // Let the detached background task finish unwinding: it must NOT have been cancelled,
        // and rotated generation must prevent its completion from calling suspend()!
        gate.continuation.yield(())
        gate.continuation.finish()
        await fulfillment(of: [deliverFinished], timeout: 5)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(taskWasCancelledDuringDeliver, false, "handOffToForeground must let in-flight chunk complete without Task cancellation")
        XCTAssertEqual(suspends, 0, "Detached background pass unwinding after handOffToForeground must never suspend foreground transport")

        // Also verify system BGTask grant completes cleanly on handOffToForeground().
        let sysEntered = expectation(description: "System pass entered")
        let sysFinished = expectation(description: "System pass wound down cleanly")
        let sysGate = AsyncStream<Void>.makeStream()
        let sysDelivery = PhoneContextDelivery(
            needsDelivery: { true },
            deliver: {
                sysEntered.fulfill()
                for await _ in sysGate.stream { break }
                sysFinished.fulfill()
            },
            prepare: {},
            suspend: { suspends += 1 },
            cancel: { cancels += 1 },
            schedule: { _ in },
            begin: { _ in .invalid },
            end: { _ in },
            budget: .milliseconds(80)
        )
        sysDelivery.requestWithSystemGrant(id: UUID()) { sysResults.append($0) }
        await fulfillment(of: [sysEntered], timeout: 5)
        sysDelivery.handOffToForeground()
        XCTAssertEqual(sysResults, [true])
        sysGate.continuation.yield(())
        sysGate.continuation.finish()
        await fulfillment(of: [sysFinished], timeout: 5)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(cancels, 0)
        XCTAssertEqual(suspends, 0)
    }
}

@MainActor
final class PhoneNotificationBadgeTests: XCTestCase {
    private final class StubHTTPServer: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "momo.test.badge-http")
        private let lock = NSLock()
        private var activeConnections: [NWConnection] = []
        let port: UInt16
        let workspaceID = UUID()
        let assistantID = UUID()
        let instanceID = UUID()
        private var _readThrough: Int = 1
        private var _readSeqs: [Int] = []
        private var _messages: [[String: Any]] = []

        var readSeqs: [Int] {
            lock.lock(); defer { lock.unlock() }
            return _readSeqs
        }

        func setMessages(_ items: [[String: Any]], readThrough: Int = 1) {
            lock.lock(); defer { lock.unlock() }
            _messages = items
            _readThrough = readThrough
        }

        init() async throws {
            listener = try NWListener(using: .tcp, on: .any)
            let ready = AsyncThrowingStream<UInt16, Error>.makeStream()
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    if let p = listener?.port?.rawValue {
                        ready.continuation.yield(p)
                        ready.continuation.finish()
                    }
                case .failed(let error):
                    ready.continuation.finish(throwing: error)
                default:
                    break
                }
            }
            let box = WeakServerBox()
            listener.newConnectionHandler = { conn in
                box.value?.handle(conn)
            }
            listener.start(queue: queue)
            var resolvedPort: UInt16 = 0
            for try await p in ready.stream { resolvedPort = p; break }
            port = resolvedPort
            box.value = self
        }

        func stop() {
            listener.cancel()
            lock.lock()
            let conns = activeConnections
            activeConnections.removeAll()
            lock.unlock()
            for conn in conns { conn.cancel() }
        }

        private func handle(_ conn: NWConnection) {
            lock.lock()
            activeConnections.append(conn)
            lock.unlock()
            conn.start(queue: queue)
            receive(conn, buffer: Data())
        }

        private func receive(_ conn: NWConnection, buffer: Data) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
                guard let self else { conn.cancel(); return }
                var acc = buffer
                if let data { acc.append(data) }
                if let headerRange = acc.range(of: Data("\r\n\r\n".utf8)) {
                    let headerText = String(decoding: acc[..<headerRange.lowerBound], as: UTF8.self)
                    let contentLength = headerText
                        .split(separator: "\r\n")
                        .first { $0.lowercased().hasPrefix("content-length:") }
                        .flatMap { Int($0.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "") } ?? 0
                    let bodyStart = headerRange.upperBound
                    if acc.count - bodyStart >= contentLength {
                        let body = acc[bodyStart..<(bodyStart + contentLength)]
                        let response = self.respond(headerText: headerText, body: Data(body))
                        conn.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                        return
                    }
                }
                if isComplete { conn.cancel(); return }
                self.receive(conn, buffer: acc)
            }
        }

        private func respond(headerText: String, body: Data) -> Data {
            let firstLine = headerText.split(separator: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.count > 0 ? String(parts[0]) : "GET"
            let rawTarget = parts.count > 1 ? String(parts[1]) : "/"
            let path = rawTarget.split(separator: "?").first.map(String.init) ?? "/"

            let payload: [String: Any]
            switch (method, path) {
            case ("GET", "/v1/capabilities"):
                payload = [
                    "features": [
                        "run_submission": true,
                        "runs_idempotency": ["supported": true, "durable": true, "retention_seconds": 86400]
                    ]
                ]
            case ("GET", "/transport/v1/config"):
                payload = ["enabled": false]
            case ("GET", "/context/v1/status"):
                payload = [
                    "workspace_id": workspaceID.uuidString,
                    "source_sync": true,
                    "memory_writer": "SuperAgent",
                    "memory_pending": 0,
                    "memory_needs_review": 0
                ]
            case ("GET", "/momo/v1/conversation"):
                lock.lock()
                let readThrough = _readThrough
                lock.unlock()
                payload = [
                    "conversation_id": "conversation-" + assistantID.uuidString.lowercased(),
                    "session_id": "momo-main-" + assistantID.uuidString.lowercased(),
                    "assistant_id": assistantID.uuidString,
                    "instance_id": instanceID.uuidString,
                    "read_through": readThrough,
                    "capabilities": [
                        "shared_conversation": true,
                        "server_owned_completion": true,
                        "durable_steering": true,
                        "independent_chat_while_waiting": true,
                        "system_push": false,
                        "conversation_events": false
                    ]
                ]
            case ("GET", "/momo/v1/conversation/messages"):
                let after = URLComponents(string: "http://127.0.0.1" + rawTarget)?
                    .queryItems?.first(where: { $0.name == "after" })?.value.flatMap(Int.init) ?? 0
                lock.lock()
                let rows = _messages.filter { ($0["seq"] as? Int ?? 0) > after }
                lock.unlock()
                let nextCursor = rows.last?["seq"] as? Int ?? after
                payload = ["data": rows, "next_cursor": nextCursor, "has_more": false]
            case ("GET", "/momo/v1/conversation/runs"):
                payload = ["data": [], "has_more": false]
            case ("POST", "/momo/v1/conversation/read"):
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let seq = obj["through_seq"] as? Int {
                    lock.lock()
                    _readSeqs.append(seq)
                    _readThrough = max(_readThrough, seq)
                    lock.unlock()
                }
                payload = ["ok": true]
            default:
                payload = ["ok": true]
            }

            let json = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            var out = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nConnection: close\r\n\r\n".utf8)
            out.append(json)
            return out
        }
    }

    private final class WeakServerBox: @unchecked Sendable {
        weak var value: StubHTTPServer?
    }

    private func makeFixture() async throws -> (URL, PhoneRemoteAgent, StubHTTPServer) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("momo-badge-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let server = try await StubHTTPServer()
        server.setMessages([
            ["id": "msg-1", "seq": 1, "role": "user", "content": "hi", "created_at": 1700000001.0],
            ["id": "msg-2", "seq": 2, "role": "assistant", "content": "first unread", "created_at": 1700000002.0],
            ["id": "msg-3", "seq": 3, "role": "assistant", "content": "second unread", "created_at": 1700000003.0],
        ], readThrough: 1)

        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root.appendingPathComponent("archive"), receiverDeviceID: deviceID)
        let agent = try PhoneRemoteAgent(directory: root.appendingPathComponent("remote"), archive: archive, deviceID: deviceID)
        let connJSON = """
        {"workspace_id":"\(server.workspaceID.uuidString)","assistant_id":"\(server.assistantID.uuidString)","instance_id":"\(server.instanceID.uuidString)","base_url":"http://127.0.0.1:\(server.port)","data_url":"http://127.0.0.1:\(server.port)/context"}
        """
        let connected = await agent.connect(configuration: connJSON, credential: "badge-secret")
        XCTAssertTrue(connected, "connect failed: \(agent.failure ?? "nil")")
        return (root, agent, server)
    }

    private func cleanup(root: URL, server: StubHTTPServer) {
        server.stop()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "MoMoAgent.MacConnection",
            kSecAttrAccount as String: server.instanceID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
        try? FileManager.default.removeItem(at: root)
    }

    private func eventually(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testAppBadgeTracksUnreadMessagesAndClearsWhenMessagesBecomeVisible() async throws {
        let previousEnabled = UserDefaults.standard.object(forKey: "notifications.enabled")
        UserDefaults.standard.set(true, forKey: "notifications.enabled")
        defer {
            if let previousEnabled { UserDefaults.standard.set(previousEnabled, forKey: "notifications.enabled") }
            else { UserDefaults.standard.removeObject(forKey: "notifications.enabled") }
        }

        let (root, agent, server) = try await makeFixture()
        defer { cleanup(root: root, server: server) }

        var appliedBadges: [Int] = []
        agent.notifications.currentApplicationState = { .active }
        agent.notifications.fetchDeliveredNotifications = { [] }
        agent.notifications.setSystemBadgeCount = { count in
            appliedBadges.append(count)
        }

        // Before initial sync completes, an idle 0-unread check must not wipe an APNs-applied badge.
        agent.notifications.chatVisible = false
        agent.notifications.syncAppBadge()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(appliedBadges.isEmpty)

        // Syncing 2 unread assistant messages while not on Chat updates Home Screen badge to 2 immediately.
        let store = try XCTUnwrap(agent.store)
        await store.refresh()
        await eventually { appliedBadges.last == 2 }
        XCTAssertEqual(store.unreadMessageCount, 2)
        XCTAssertEqual(appliedBadges.last, 2)

        // Viewing the first unread message drops unread count to 1; leaving Chat flushes badge to 1 immediately.
        agent.notifications.chatVisible = true
        agent.notifications.rendered(messageIDs: ["msg-2"], failedRunIDs: [])
        await eventually { store.unreadMessageCount == 1 }
        agent.notifications.chatVisible = false
        await eventually { appliedBadges.last == 1 }
        XCTAssertEqual(appliedBadges.last, 1)

        // Viewing the remaining unread message clears Home Screen badge to 0 immediately and sends /read.
        agent.notifications.chatVisible = true
        agent.notifications.rendered(messageIDs: ["msg-3"], failedRunIDs: [])
        await eventually { store.unreadMessageCount == 0 && appliedBadges.last == 0 && server.readSeqs.last == 3 }
        XCTAssertEqual(store.unreadMessageCount, 0)
        XCTAssertEqual(appliedBadges.last, 0)
        XCTAssertEqual(server.readSeqs.last, 3)

        // Steady-state scroll / layout renders at 0 unread must NOT spam badge or delivered-notification XPCs.
        var deliveredFetches = 0
        agent.notifications.fetchDeliveredNotifications = {
            deliveredFetches += 1
            return []
        }
        let badgeCallsAtZero = appliedBadges.count
        for _ in 0..<5 {
            agent.notifications.rendered(messageIDs: ["msg-3"], failedRunIDs: [])
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(appliedBadges.count, badgeCallsAtZero)
        XCTAssertEqual(deliveredFetches, 0)
    }

    func testBadgeDrainSerializesConcurrentUpdatesAndRetriesAfterFailure() async throws {
        let previousEnabled = UserDefaults.standard.object(forKey: "notifications.enabled")
        UserDefaults.standard.set(true, forKey: "notifications.enabled")
        defer {
            if let previousEnabled { UserDefaults.standard.set(previousEnabled, forKey: "notifications.enabled") }
            else { UserDefaults.standard.removeObject(forKey: "notifications.enabled") }
        }

        let (root, agent, server) = try await makeFixture()
        defer { cleanup(root: root, server: server) }

        var attempts: [Int] = []
        var failFirst = true
        let firstAttemptGate = AsyncStream<Void>.makeStream()
        var inFlight = 0
        var maxConcurrent = 0
        agent.notifications.currentApplicationState = { .active }
        agent.notifications.fetchDeliveredNotifications = { [] }
        agent.notifications.setSystemBadgeCount = { count in
            inFlight += 1
            maxConcurrent = max(maxConcurrent, inFlight)
            defer { inFlight -= 1 }
            attempts.append(count)
            if attempts.count == 1 {
                for await _ in firstAttemptGate.stream { break }
                if failFirst {
                    failFirst = false
                    throw URLError(.cannotConnectToHost)
                }
            }
        }

        let store = try XCTUnwrap(agent.store)
        agent.notifications.chatVisible = false
        await store.refresh()
        await eventually { attempts.count == 1 }
        // While first XPC(2) is still blocked, clearAppBadge() queues 0 behind it without overlapping.
        agent.notifications.clearAppBadge()
        firstAttemptGate.continuation.yield(())
        firstAttemptGate.continuation.finish()
        await eventually { attempts == [2, 0] }
        XCTAssertEqual(maxConcurrent, 1, "Badge XPC updates must execute strictly single-flight")
        XCTAssertEqual(attempts, [2, 0])

        // Re-syncing after the initial failure of `2` must retry `2` (error did not poison cache).
        agent.notifications.syncAppBadge()
        await eventually { attempts == [2, 0, 2] }
        XCTAssertEqual(attempts, [2, 0, 2])
    }

    func testBackgroundPushUpdatesBadgeAndPreservesAuthoritativeApnsBadgeOnFetchFailure() async throws {
        let previousEnabled = UserDefaults.standard.object(forKey: "notifications.enabled")
        UserDefaults.standard.set(true, forKey: "notifications.enabled")
        defer {
            if let previousEnabled { UserDefaults.standard.set(previousEnabled, forKey: "notifications.enabled") }
            else { UserDefaults.standard.removeObject(forKey: "notifications.enabled") }
        }

        let (root, agent, server) = try await makeFixture()
        defer { cleanup(root: root, server: server) }
        let connection = try XCTUnwrap(agent.connection)
        let store = try XCTUnwrap(agent.store)

        var appliedBadges: [Int] = []
        agent.notifications.currentApplicationState = { .background }
        agent.notifications.fetchDeliveredNotifications = { [] }
        agent.notifications.setSystemBadgeCount = { count in
            appliedBadges.append(count)
        }

        let target = try XCTUnwrap(AgentNotificationTarget.parse([
            "v": 1,
            "kind": "final",
            "instance_id": connection.instanceID.uuidString,
            "assistant_id": connection.assistantID.uuidString,
            "conversation_id": "conversation-" + connection.assistantID.uuidString.lowercased(),
            "run_id": "run-1",
            "message_id": "msg-3",
            "delivery_id": UUID().uuidString
        ]))

        // Legacy push gateway (apnsBadge == nil) + failed background fetch still sets badge >= 1.
        await agent.notifications.handleBackgroundPush(target: target, fetchResult: .failed, apnsBadge: nil)
        XCTAssertEqual(appliedBadges.last, 1)

        // Failed background fetch with authoritative APNs badge=4 must NOT overwrite it with stale local count.
        let countBefore = appliedBadges.count
        await agent.notifications.handleBackgroundPush(target: target, fetchResult: .failed, apnsBadge: 4)
        XCTAssertEqual(appliedBadges.count, countBefore)

        // Successful background fetch sets exact unread count from synced store (2).
        await store.refresh()
        await agent.notifications.handleBackgroundPush(target: target, fetchResult: .newData, apnsBadge: nil)
        XCTAssertEqual(appliedBadges.last, 2)

        // Clearing badge resets to 0 immediately.
        agent.notifications.clearAppBadge()
        await eventually { appliedBadges.last == 0 }
        XCTAssertEqual(appliedBadges.last, 0)
    }

    func testCustomNotificationSoundBundledAndDecodable() throws {
        let soundURL = try XCTUnwrap(
            Bundle.main.url(forResource: "momo_notify", withExtension: "caf"),
            "momo_notify.caf must be bundled in MoMoAgent.app root for APNs custom sound playback"
        )
        XCTAssertEqual(
            soundURL.deletingLastPathComponent().standardizedFileURL,
            Bundle.main.bundleURL.standardizedFileURL,
            "iOS APNs requires custom notification sounds at the top level of the main app bundle"
        )
        let audioFile = try AVAudioFile(forReading: soundURL)
        XCTAssertEqual(audioFile.fileFormat.sampleRate, 48_000, accuracy: 1.0)
        XCTAssertEqual(audioFile.fileFormat.channelCount, 2)
        let duration = Double(audioFile.length) / audioFile.fileFormat.sampleRate
        XCTAssertGreaterThan(duration, 0.05)
        XCTAssertLessThan(duration, 30.0, "Apple notification sounds must stay strictly under 30 seconds")
        let customSound = UNNotificationSound(named: UNNotificationSoundName(rawValue: "momo_notify.caf"))
        XCTAssertNotEqual(customSound, UNNotificationSound.default)
    }
}

@MainActor
final class PhoneConnectorsConsolidationTests: XCTestCase {
    func testDeviceConnectorOrderCoversAllSixPhoneCapabilities() {
        XCTAssertEqual(
            PhoneDeviceConnectorItem.allCases,
            [.calendar, .reminders, .health, .visits, .motion, .telemetry]
        )
        XCTAssertEqual(PhoneDeviceConnectorItem.calendar.sourceKind, .calendar)
        XCTAssertEqual(PhoneDeviceConnectorItem.reminders.sourceKind, .reminders)
        XCTAssertEqual(PhoneDeviceConnectorItem.visits.sourceKind, .visits)
        XCTAssertEqual(PhoneDeviceConnectorItem.motion.sourceKind, .motion)
        XCTAssertNil(PhoneDeviceConnectorItem.health.sourceKind)
        XCTAssertNil(PhoneDeviceConnectorItem.telemetry.sourceKind)
        XCTAssertEqual(PhoneDeviceConnectorItem.health.accessibilitySettingsID, "health.settings")
        XCTAssertEqual(PhoneDeviceConnectorItem.telemetry.accessibilitySettingsID, "deviceTelemetry.settings")
        XCTAssertEqual(PhoneDeviceConnectorItem.calendar.accessibilitySettingsID, "source.calendar.settings")
    }

    func testDeviceTrailingStateMatrixMatchesAuthorizationAndLifecycle() {
        // Busy always wins so in-flight syncs render an honest spinner.
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: false, authorization: "needs_permission", canPrompt: true,
                available: true, deletionPending: false, busy: true
            ),
            .syncing
        )

        // Enabled states: authorized, foreground-only, permission-revoked, unavailable.
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: true, authorization: "enabled", canPrompt: false,
                available: true, deletionPending: false, busy: false
            ),
            .connected
        )
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: true, authorization: "foreground_only", canPrompt: false,
                available: true, deletionPending: false, busy: false
            ),
            .foregroundOnly
        )
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: true, authorization: "needs_permission", canPrompt: false,
                available: true, deletionPending: false, busy: false
            ),
            .needsPermission
        )
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: true, authorization: "temporarily_unavailable", canPrompt: false,
                available: true, deletionPending: false, busy: false
            ),
            .needsPermission
        )
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: true, authorization: "unavailable", canPrompt: false,
                available: false, deletionPending: false, busy: false
            ),
            .unavailable
        )

        // Disabled states: promptable connect, denied -> authorize, pending deletion, unavailable.
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: false, authorization: "needs_permission", canPrompt: true,
                available: true, deletionPending: false, busy: false
            ),
            .connect
        )
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: false, authorization: "enabled", canPrompt: false,
                available: true, deletionPending: false, busy: false
            ),
            .connect
        )
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: false, authorization: "needs_permission", canPrompt: false,
                available: true, deletionPending: false, busy: false
            ),
            .authorize
        )
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: false, authorization: "enabled", canPrompt: false,
                available: true, deletionPending: true, busy: false
            ),
            .pendingRemoval
        )
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: false, authorization: "unavailable", canPrompt: false,
                available: false, deletionPending: true, busy: false
            ),
            .pendingRemoval
        )
        XCTAssertEqual(
            PhoneConnectorsSummary.deviceTrailingState(
                enabled: false, authorization: "unavailable", canPrompt: false,
                available: false, deletionPending: false, busy: false
            ),
            .unavailable
        )
    }

    private func decodeConnectorsSnapshot(
        feishuConnected: Bool,
        emailConnected: Bool,
        emailProvider: String = "",
        emailPending: Bool = false
    ) throws -> ConnectorsStatusSnapshot {
        let json = """
        {
          "connectors": {
            "feishu": {
              "enabled": \(feishuConnected),
              "connected": \(feishuConnected),
              "domain": "feishu",
              "app_id": "\(feishuConnected ? "cli_123" : "")",
              "has_secret": \(feishuConnected),
              "account_label": "\(feishuConnected ? "Team" : "")",
              "last_synced": \(feishuConnected ? "1700000000" : "null"),
              "last_error": null,
              "item_count": \(feishuConnected ? 12 : 0)
            },
            "email": {
              "enabled": \(emailConnected),
              "connected": \(emailConnected),
              "provider": "\(emailProvider)",
              "pending": \(emailPending),
              "has_api_key": \(emailConnected || emailPending),
              "needs_reconnect": false,
              "account_label": "\(emailConnected ? "user@example.com" : "")",
              "last_synced": \(emailConnected ? "1700000000" : "null"),
              "last_error": null,
              "item_count": \(emailConnected ? 34 : 0)
            }
          }
        }
        """
        return try JSONDecoder().decode(ConnectorsStatusSnapshot.self, from: Data(json.utf8))
    }

    func testConnectedCountCombinesDeviceAndRemoteConnectors() throws {
        let disconnectedSnapshot = try decodeConnectorsSnapshot(feishuConnected: false, emailConnected: false)
        XCTAssertEqual(
            PhoneConnectorsSummary.connectedCount(
                deviceTelemetryEnabled: false, healthEnabled: false,
                enabledSourceCount: 0, remoteSnapshot: disconnectedSnapshot
            ),
            0
        )

        let connectedSnapshot = try decodeConnectorsSnapshot(
            feishuConnected: true, emailConnected: true, emailProvider: "gmail"
        )
        // 4 enabled sources + health + telemetry + gmail + feishu = 8 simultaneously connected
        XCTAssertEqual(
            PhoneConnectorsSummary.connectedCount(
                deviceTelemetryEnabled: true, healthEnabled: true,
                enabledSourceCount: 4, remoteSnapshot: connectedSnapshot
            ),
            8
        )
        // Negative/partial guard: works cleanly before remote snapshot arrives
        XCTAssertEqual(
            PhoneConnectorsSummary.connectedCount(
                deviceTelemetryEnabled: true, healthEnabled: false,
                enabledSourceCount: 2, remoteSnapshot: nil
            ),
            3
        )
    }

    func testRemoteAgentConnectorsSnapshotTracksLiveCount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("momo-connectors-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let deviceID = UUID()
        let archive = try ArchiveStore(rootURL: root.appendingPathComponent("archive"), receiverDeviceID: deviceID)
        let agent = try PhoneRemoteAgent(directory: root.appendingPathComponent("remote"), archive: archive, deviceID: deviceID)
        XCTAssertEqual(agent.connectedConnectorCount, 0)

        let snapshot = try decodeConnectorsSnapshot(
            feishuConnected: true, emailConnected: false, emailProvider: "gmail", emailPending: true
        )
        agent.updateConnectorsSnapshot(snapshot)
        XCTAssertEqual(agent.connectedConnectorCount, 1, "Pending email OAuth must not be counted as connected")
        agent.updateConnectorsSnapshot(nil)
        XCTAssertEqual(agent.connectedConnectorCount, 0)
    }
}
