import Foundation
import XCTest
@testable import MoMoAgentClient

@MainActor
final class ChatReplyTests: XCTestCase {
    private func makeStore(_ wire: ReplyTestWire) async throws -> (RemoteTaskStore, URL, AgentClient, AgentConnection) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let connection = AgentConnection(
            workspaceID: UUID(),
            assistantID: UUID(),
            instanceID: UUID(),
            baseURL: URL(string: "https://reply.invalid")!
        )
        await wire.configure(connection)
        let client = try AgentClient(
            baseURL: connection.baseURL,
            credential: "fixture-token",
            assistantID: connection.assistantID,
            transport: wire
        )
        let file = folder.appendingPathComponent("journal.json")
        return (try RemoteTaskStore(file: file, connection: connection, client: client), file, client, connection)
    }

    func testCanonicalMessageIDMatchingAndExcerptSanitization() {
        let rawUUID = "550E8400-E29B-41D4-A716-446655440000"
        XCTAssertEqual(
            ChatReplyReference.canonicalMessageID("\(rawUUID):user"),
            "user-550e8400-e29b-41d4-a716-446655440000"
        )
        XCTAssertEqual(ChatReplyReference.canonicalMessageID("assistant-42"), "assistant-42")
        XCTAssertTrue(
            ChatReplyReference.matchesMessageID(
                "\(rawUUID):user",
                target: "user-550e8400-e29b-41d4-a716-446655440000"
            )
        )
        XCTAssertFalse(ChatReplyReference.matchesMessageID("assistant-42", target: "assistant-99"))

        let noisyMarkdown = """
        明天下午 3 点评审，详情看 [方案文档](https://example.com/spec) 和 momoagent://source/11111111-1111-1111-1111-111111111111/22222222-2222-2222-2222-222222222222?version=1。

        ```momo-choices
        {"kind":"decision","title":"同步到日历","reply":"同步"}
        ```
        """
        let ref = ChatReplyReference(messageID: "assistant-7", role: .assistant, excerpt: noisyMarkdown)
        XCTAssertTrue(ref.isValid)
        XCTAssertEqual(ref.role, .assistant)
        XCTAssertTrue(ref.excerpt.contains("明天下午 3 点评审"))
        XCTAssertTrue(ref.excerpt.contains("方案文档"))
        XCTAssertFalse(ref.excerpt.contains("https://example.com"))
        XCTAssertFalse(ref.excerpt.contains("momoagent://source"))
        XCTAssertFalse(ref.excerpt.contains("momo-choices"))
        XCTAssertFalse(ref.excerpt.contains("同步到日历"))

        // Container-prefixed & backslash-escaped momo-choices fences must also be stripped
        let escapedChoicesOnly = """
        > ```momo\\-choices
        > {"kind":"decision","title":"只含选择卡","reply":"推进"}
        > ```
        """
        XCTAssertTrue(ChatReplyReference.containsMomoChoicesBlock(noisyMarkdown))
        XCTAssertTrue(ChatReplyReference.containsMomoChoicesBlock(escapedChoicesOnly))
        XCTAssertFalse(ChatReplyReference.containsMomoChoicesBlock("普通文本里提到 momo-choices 但不是代码块"))
        XCTAssertFalse(ChatReplyReference.hasReplyableExcerpt(escapedChoicesOnly))
        XCTAssertEqual(ChatReplyReference.compactExcerpt(escapedChoicesOnly), "")

        let longExcerpt = ChatReplyReference.compactExcerpt(String(repeating: "测", count: 240), maxCharacters: 40)
        XCTAssertEqual(longExcerpt.count, 40)
        XCTAssertTrue(longExcerpt.hasSuffix("…"))

        let invalidNewline = ChatReplyReference(messageID: "assistant-1\nbad", role: "assistant", excerpt: "hi")
        XCTAssertFalse(invalidNewline.isValid)
        let invalidEmpty = ChatReplyReference(messageID: "assistant-1", role: "assistant", excerpt: "   ")
        XCTAssertFalse(invalidEmpty.isValid)
    }

    func testDraftReplyPreservesDraftPersistsAcrossRestartAndCancels() async throws {
        let wire = ReplyTestWire()
        let (store, file, client, connection) = try await makeStore(wire)
        store.setDraft("这是我写到一半的草稿")
        let focusBefore = store.composerFocusRevision

        let ref1 = ChatReplyReference(messageID: "assistant-10", role: "assistant", excerpt: "要不要先发周报？")
        store.beginReply(to: ref1, focusComposer: false)
        XCTAssertEqual(store.draftReplyTo, ref1)
        XCTAssertEqual(store.draft, "这是我写到一半的草稿")
        XCTAssertEqual(store.composerFocusRevision, focusBefore, "focusComposer=false must defer keyboard focus until menu dismissal")

        store.requestComposerFocus()
        XCTAssertEqual(store.composerFocusRevision, focusBefore &+ 1)

        let ref2 = ChatReplyReference(messageID: "user-11", role: "user", excerpt: "我先把大纲发给你")
        store.beginReply(to: ref2, focusComposer: true)
        XCTAssertEqual(store.draftReplyTo, ref2)
        XCTAssertEqual(store.composerFocusRevision, focusBefore &+ 2)

        store.background()
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopened.draftReplyTo, ref2)
        XCTAssertEqual(reopened.draft, "这是我写到一半的草稿")

        reopened.cancelReply()
        XCTAssertNil(reopened.draftReplyTo)
        XCTAssertEqual(reopened.draft, "这是我写到一半的草稿")
        reopened.background()

        let reopenedAfterCancel = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertNil(reopenedAfterCancel.draftReplyTo)
        XCTAssertEqual(reopenedAfterCancel.draft, "这是我写到一半的草稿")
    }

    func testStructuredReplySentWhenServerSupportsMessageReplies() async throws {
        let wire = ReplyTestWire()
        await wire.setSupportsMessageReplies(true)
        let (store, _, _, _) = try await makeStore(wire)
        let ref = ChatReplyReference(messageID: "assistant-88", role: "assistant", excerpt: "选方案 A 还是方案 B？")
        store.beginReply(to: ref)
        store.setDraft("按方案 B 执行")

        let opID = try store.enqueue()
        XCTAssertNil(store.draftReplyTo, "Enqueue must clear composer draftReplyTo")
        XCTAssertEqual(store.draft, "")
        XCTAssertEqual(store.tasks.first(where: { $0.id == opID })?.replyTo, ref)

        store.foreground()
        for _ in 0..<100 {
            if await wire.countRequests(matching: "/momo/v1/conversation/messages", method: "POST") == 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        store.background()

        let rawPost = await wire.lastRequest(matching: "/momo/v1/conversation/messages", method: "POST")
        let post = try XCTUnwrap(rawPost)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: post.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(body["content"] as? String, "按方案 B 执行")
        let wireReply = try XCTUnwrap(body["reply_to"] as? [String: Any])
        XCTAssertEqual(wireReply["message_id"] as? String, "assistant-88")
        XCTAssertEqual(wireReply["role"] as? String, "assistant")
        XCTAssertEqual(wireReply["excerpt"] as? String, "选方案 A 还是方案 B？")
    }

    func testLegacyServerWithoutMessageRepliesFallsBackToQuotedWireInput() async throws {
        let wire = ReplyTestWire()
        await wire.setSupportsMessageReplies(false)
        let (store, _, _, _) = try await makeStore(wire)
        let ref = ChatReplyReference(messageID: "assistant-91", role: "assistant", excerpt: "周四下午 4 点开会")
        store.beginReply(to: ref)
        store.setDraft("改成周五上午")

        _ = try store.enqueue()
        store.foreground()
        for _ in 0..<100 {
            if await wire.countRequests(matching: "/momo/v1/conversation/messages", method: "POST") == 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        store.background()

        let rawPost = await wire.lastRequest(matching: "/momo/v1/conversation/messages", method: "POST")
        let post = try XCTUnwrap(rawPost)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: post.httpBody ?? Data()) as? [String: Any])
        XCTAssertNil(body["reply_to"], "Legacy servers without capabilities.message_replies must not receive reply_to key")
        XCTAssertEqual(body["content"] as? String, "> 周四下午 4 点开会\n\n改成周五上午")
    }

    func testConversationMessageDecodingAndRestoreAsNewMessagePreservesReplyTo() async throws {
        let json = """
        {
          "conversation_id": "conv-reply",
          "cursor": 2,
          "messages": {
            "data": [
              {"id": "assistant-1", "seq": 1, "role": "assistant", "content": "先确认预算", "created_at": 1734169000},
              {
                "id": "user-2",
                "seq": 2,
                "role": "user",
                "content": "预算已批准",
                "created_at": 1734169010,
                "reply_to": {"message_id": "assistant-1", "role": "assistant", "excerpt": "先确认预算"}
              }
            ],
            "next_cursor": 2,
            "has_more": false
          },
          "runs": [],
          "background_work": [],
          "message_states": {}
        }
        """
        let snapshot = try JSONDecoder().decode(ConversationSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(snapshot.messages.data[0].replyTo)
        XCTAssertEqual(
            snapshot.messages.data[1].replyTo,
            ChatReplyReference(messageID: "assistant-1", role: "assistant", excerpt: "先确认预算")
        )

        // Verify failed task restoreAsNewMessage restores both input and replyTo
        let wire = ReplyTestWire()
        let (store, file, client, connection) = try await makeStore(wire)
        let ref = ChatReplyReference(messageID: "assistant-1", role: "assistant", excerpt: "先确认预算")
        store.beginReply(to: ref)
        store.setDraft("重新发送这条回复")
        let failedID = try store.enqueue()
        store.background()

        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var tasks = try XCTUnwrap(doc["tasks"] as? [[String: Any]])
        tasks[0]["lastError"] = "发送失败"
        tasks[0]["retryableDeliveryError"] = false
        tasks[0]["needsReview"] = true
        doc["tasks"] = tasks
        try JSONSerialization.data(withJSONObject: doc).write(to: file)

        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        let failedTask = try XCTUnwrap(reopened.tasks.first(where: { $0.id == failedID }))
        // Existing draftReplyTo must block restoreAsNewMessage so active reply is never silently overwritten
        let otherRef = ChatReplyReference(messageID: "assistant-99", role: .assistant, excerpt: "另一条消息")
        reopened.beginReply(to: otherRef, focusComposer: false)
        XCTAssertFalse(reopened.restoreAsNewMessage(failedTask))
        XCTAssertEqual(reopened.draftReplyTo, otherRef)

        reopened.cancelReply()
        XCTAssertTrue(reopened.restoreAsNewMessage(failedTask))
        XCTAssertEqual(reopened.draft, "重新发送这条回复")
        XCTAssertEqual(reopened.draftReplyTo, ref)
    }
}

private actor ReplyTestWire: AgentTransport {
    private var connection: AgentConnection?
    private var supportsMessageReplies = true
    private var recordedRequests: [URLRequest] = []

    func configure(_ value: AgentConnection) { connection = value }
    func setSupportsMessageReplies(_ flag: Bool) { supportsMessageReplies = flag }

    func lastRequest(matching path: String, method: String) -> URLRequest? {
        recordedRequests.last { $0.url?.path == path && ($0.httpMethod ?? "GET") == method }
    }

    func countRequests(matching path: String, method: String) -> Int {
        recordedRequests.filter { $0.url?.path == path && ($0.httpMethod ?? "GET") == method }.count
    }

    func open(_ request: URLRequest) async throws -> AgentByteStream? {
        recordedRequests.append(request)
        guard let conn = connection, let url = request.url else {
            return makeJSONStream(status: 500, body: ["error": ["code": "not_configured", "message": "not configured"]])
        }
        let method = request.httpMethod ?? "GET"
        let path = url.path

        if method == "GET", path == "/momo/v1/conversation" {
            var caps: [String: Any] = [
                "shared_conversation": true,
                "server_owned_completion": true,
                "durable_steering": true,
                "independent_chat_while_waiting": true,
                "system_push": true,
                "conversation_events": true,
                "domain_events": true,
                "message_idempotency": ["supported": true, "durable": true, "retention_seconds": 3600]
            ]
            if supportsMessageReplies {
                caps["message_replies"] = true
            }
            return makeJSONStream(status: 200, body: [
                "conversation_id": "conv-reply",
                "session_id": "momo-main-" + conn.assistantID.uuidString.lowercased(),
                "assistant_id": conn.assistantID.uuidString.lowercased(),
                "instance_id": conn.instanceID.uuidString.lowercased(),
                "read_through": 0,
                "capabilities": caps
            ])
        }

        if method == "GET", path == "/momo/v1/conversation/snapshot" {
            return makeJSONStream(status: 200, body: [
                "conversation_id": "conv-reply",
                "cursor": 1,
                "messages": ["data": [], "next_cursor": 0, "has_more": false],
                "runs": [],
                "background_work": [],
                "message_states": [:]
            ])
        }

        if method == "POST", path == "/momo/v1/conversation/messages" {
            return makeJSONStream(status: 200, body: [
                "run_id": "run_momo_reply_test",
                "status": "queued"
            ])
        }

        if method == "GET", path == "/momo/v1/conversation/subscribe" {
            let ready = try JSONSerialization.data(withJSONObject: [
                "conversation_id": "conv-reply",
                "kind": "ready",
                "head_cursor": 1
            ])
            let frame = Data("data: ".utf8) + ready + Data("\n\n".utf8)
            let chunks = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(frame)
                let sleeper = Task {
                    try? await Task.sleep(for: .seconds(5))
                    continuation.finish()
                }
                continuation.onTermination = { _ in sleeper.cancel() }
            }
            return AgentByteStream(status: 200, contentType: "text/event-stream", chunks: chunks)
        }

        return makeJSONStream(status: 404, body: ["error": ["code": "not_found", "message": path]])
    }

    private func makeJSONStream(status: Int, body: [String: Any]) -> AgentByteStream {
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return AgentByteStream(status: status, contentType: "application/json", chunks: chunks)
    }
}
