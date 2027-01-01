import CryptoKit
import Foundation
import XCTest
@testable import MoMoAgentClient

@MainActor
final class RemoteTaskStoreTests: XCTestCase {
    private func setup(now: @escaping () -> Date = Date.init) throws -> (URL, AgentConnection, AgentClient, RemoteTaskStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = root.appendingPathComponent("tasks.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let connection = AgentConnection(workspaceID: UUID(), assistantID: UUID(), instanceID: UUID(),
                                         baseURL: URL(string: "https://fixture.invalid")!)
        DeliveryProtocol.configure(connection)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeliveryProtocol.self]
        let client = try AgentClient(baseURL: connection.baseURL, credential: "synthetic", assistantID: connection.assistantID,
                                     configuration: configuration)
        return (file, connection, client, try RemoteTaskStore(file: file, connection: connection, client: client, now: now))
    }

    func testLostReceiptReplaysIdenticalOperationAfterProcessReconstruction() async throws {
        let state = DeliveryScenario(receiptsToLose: 2)
        DeliveryProtocol.install(state)
        let (file, connection, client, first) = try setup()
        first.setDraft("Write a synthetic receipt")
        let operation = try first.enqueue()
        await first.refresh()
        XCTAssertNil(first.tasks.first?.run)
        XCTAssertNotNil(first.tasks.first?.firstAttemptAt)
        XCTAssertFalse(first.tasks[0].deliveryFailed, "A lost receipt must not flash a failed delivery")
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertFalse(reopened.tasks[0].deliveryFailed, "Pending recovery survives process reconstruction")
        await reopened.refresh()
        XCTAssertEqual(reopened.tasks.first?.id, operation)
        XCTAssertFalse(reopened.tasks[0].deliveryFailed)
        XCTAssertEqual(state.submissions.count, 3, "One immediate retry, then recovery replays only the original operation")
        await reopened.checkAgain(id: operation)
        XCTAssertEqual(reopened.tasks.first?.run?.runID, "run-one")
        let requests = state.requests.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Idempotency-Key"), requests[1].value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertEqual(state.submissions[0], state.submissions[1])
        XCTAssertEqual(state.submissions[0], state.submissions[2])
    }

    func testAcceptedTaskIsRecoveredByGetAndBackgroundNeverStopsIt() async throws {
        let state = DeliveryScenario(); DeliveryProtocol.install(state)
        let (file, connection, client, first) = try setup()
        first.setDraft("Keep running on Mac"); try first.enqueue(); await first.refresh()
        first.background()
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        await reopened.refresh()
        XCTAssertEqual(reopened.tasks.first?.run?.output, "actual-result")
        XCTAssertTrue(reopened.tasks.first?.isFinished == true)
        XCTAssertEqual(state.requests.filter { $0.httpMethod == "POST" }.count, 1)
        XCTAssertFalse(state.requests.contains { $0.url!.path.hasSuffix("/stop") })
    }

    func testLostStatusIsVisibleAndRecoveryOnlyReadsTheAcceptedRun() async throws {
        let state = DeliveryScenario(loseFirstStatus: true); DeliveryProtocol.install(state)
        let (_, _, _, store) = try setup()
        store.setDraft("Recover the existing result"); let id = try store.enqueue()
        await store.refresh()
        XCTAssertEqual(store.interruptedTask?.id, id)
        XCTAssertFalse(store.hasActiveTask, "A disconnected status read must not keep the avatar working")
        XCTAssertFalse(store.tasks[0].deliveryFailed, "The Mac already accepted this message")
        await store.checkAgain(id: id)
        XCTAssertNil(store.interruptedTask)
        XCTAssertEqual(store.tasks[0].run?.output, "actual-result")
        XCTAssertTrue(store.tasks[0].isFinished)
        XCTAssertEqual(state.submissions.count, 1)
        XCTAssertFalse(state.requests.contains { $0.url!.path.hasSuffix("/stop") })
    }

    func testExpiredAmbiguousSubmissionCannotExecuteAgain() async throws {
        let state = DeliveryScenario(receiptsToLose: 2); DeliveryProtocol.install(state)
        let date = Date(timeIntervalSince1970: 1_000_000)
        let (file, connection, client, first) = try setup(now: { date })
        first.setDraft("An external side effect"); try first.enqueue(); await first.refresh()
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client,
                                          now: { date.addingTimeInterval(86_401) })
        await reopened.refresh()
        await reopened.checkAgain(id: reopened.tasks[0].id)
        XCTAssertTrue(reopened.tasks[0].needsReview)
        XCTAssertEqual(state.submissions.count, 2, "Both attempts precede expiry; no new admission after expiry")
    }

    func testUnknownRunNeverBecomesSuccessOrResubmission() async throws {
        let state = DeliveryScenario(status: "unknown"); DeliveryProtocol.install(state)
        let (_, _, _, store) = try setup()
        store.setDraft("Check original work"); try store.enqueue(); await store.refresh(); await store.refresh()
        XCTAssertTrue(store.tasks[0].needsReview)
        XCTAssertFalse(store.tasks[0].isFinished)
        await store.checkAgain(id: store.tasks[0].id)
        XCTAssertEqual(state.submissions.count, 1)
    }

    func testMissingAcceptedRunIsNotResubmitted() async throws {
        let state = DeliveryScenario(missingRun: true); DeliveryProtocol.install(state)
        let (_, _, _, store) = try setup()
        store.setDraft("Do not duplicate"); try store.enqueue(); await store.refresh(); await store.refresh()
        XCTAssertTrue(store.tasks[0].needsReview)
        XCTAssertFalse(store.tasks[0].isFinished)
        await store.checkAgain(id: store.tasks[0].id)
        XCTAssertEqual(state.submissions.count, 1)
    }

    func testSourcesMustBeAcknowledgedBeforeTaskAdmission() async throws {
        let state = DeliveryScenario(); DeliveryProtocol.install(state)
        let (_, _, _, store) = try setup()
        store.prepareSubmission = { task in
            XCTAssertEqual(task.input, "Use the recording")
            throw URLError(.notConnectedToInternet)
        }
        store.setDraft("Use the recording"); try store.enqueue(); await store.refresh()
        XCTAssertNil(store.tasks[0].firstAttemptAt)
        XCTAssertTrue(state.submissions.isEmpty)
        store.prepareSubmission = { _ in }; await store.checkAgain(id: store.tasks[0].id)
        XCTAssertEqual(state.submissions.count, 1)
    }

    func testRecordingReferenceSurvivesDraftAndOutboxAndCanBeRemoved() async throws {
        let state = DeliveryScenario(supportsRecordingReferences: true)
        DeliveryProtocol.install(state)
        let (file, connection, client, store) = try setup()
        let spanIDs = (0..<500).map { _ in UUID() }
        let reference = AgentAttachment.RecordingReference(libraryID: UUID(), sessions: [
            .init(sessionID: UUID(), version: 1, generation: 0, spanIDs: spanIDs)
        ])
        let attachment = AgentAttachment(name: "录音 · 17:21–18:59", kind: .document,
                                         mediaType: "application/vnd.momo.recording-reference", byteCount: 0, recording: reference)
        store.setDraft("请总结这段录音")
        try store.setRecordingAttachment(attachment)
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopened.draft, "请总结这段录音")
        XCTAssertEqual(reopened.draftAttachments, [attachment])
        let operation = try reopened.enqueue()
        let outbox = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(outbox.tasks.first?.attachments, [attachment])
        XCTAssertTrue(outbox.draftAttachments.isEmpty)
        await outbox.refresh()
        let first = try XCTUnwrap(state.submissions.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: first) as? [String: Any])
        XCTAssertEqual(body["content"] as? String, "请总结这段录音")
        XCTAssertEqual(body["operation_id"] as? String, operation.uuidString.lowercased())
        let files = try XCTUnwrap(body["attachments"] as? [[String: Any]])
        let encoded = try JSONSerialization.data(withJSONObject: try XCTUnwrap(files.first?["recording"]))
        XCTAssertEqual(try JSONDecoder().decode(AgentAttachment.RecordingReference.self, from: encoded), reference)

        try outbox.setRecordingAttachment(attachment)
        outbox.removeAttachment(attachment.id)
        outbox.setDraft("只发送这个问题")
        try outbox.enqueue()
        await outbox.refresh()
        XCTAssertEqual(state.submissions.count, 2)
        let second = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(state.submissions.last)) as? [String: Any])
        XCTAssertEqual(second["content"] as? String, "只发送这个问题")
        XCTAssertNil(second["attachments"])
    }

    private func recordingAttachment() -> AgentAttachment {
        AgentAttachment(name: "录音引用", kind: .document, mediaType: "application/vnd.momo.recording-reference",
                        byteCount: 0, recording: .init(libraryID: UUID(), sessions: [
                            .init(sessionID: UUID(), version: 1, generation: 0, spanIDs: [UUID()])
                        ]))
    }

    func testIndependentMessagesLeaveAttachmentOnlyDraftIntact() async throws {
        let state = DeliveryScenario(supportsRecordingReferences: true)
        DeliveryProtocol.install(state)
        let (file, connection, client, store) = try setup()
        let attachment = recordingAttachment()
        try store.setRecordingAttachment(attachment)
        for prompt in ["打开简报", "更新记忆"] { try store.enqueueIndependentMessage(prompt) }
        XCTAssertThrowsError(try store.enqueueIndependentMessage(String(repeating: "字", count: 6_000)))
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopened.draft, "")
        XCTAssertEqual(reopened.draftAttachments, [attachment])
        await reopened.refresh()
        let shortcuts = try state.submissions.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        XCTAssertEqual(shortcuts.compactMap { $0["content"] as? String }, ["打开简报", "更新记忆"])
        XCTAssertTrue(shortcuts.allSatisfy { $0["attachments"] == nil && $0["intent"] as? String == "new" })
        let chat = try reopened.enqueue()
        XCTAssertEqual(reopened.tasks.last?.id, chat)
        XCTAssertEqual(reopened.tasks.last?.attachments, [attachment])
        XCTAssertTrue(reopened.draftAttachments.isEmpty)
    }

    func testStaleRecordingFromLocalPreparationOrGatewayStopsRetryAndRestoresOtherAttachments() async throws {
        for gatewayRejects in [false, true] {
            let state = DeliveryScenario(supportsRecordingReferences: true, rejectsRecordingReference: gatewayRejects)
            DeliveryProtocol.install(state)
            let (file, connection, client, store) = try setup()
            let recording = recordingAttachment()
            let note = AgentAttachment(name: "note.txt", kind: .document, mediaType: "text/plain", byteCount: 4, text: "note")
            store.setDraft("这段录音说了什么？")
            try store.addAttachments([note])
            try store.setRecordingAttachment(recording)
            let id = try store.enqueue()
            var preparations = 0
            store.prepareSubmission = { _ in
                preparations += 1
                if !gatewayRejects { throw RemoteTaskStore.StoreError.recordingReferenceChanged }
            }
            for _ in 0..<3 { await store.refresh() }
            XCTAssertEqual(preparations, 1)
            let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
            XCTAssertEqual(reopened.tasks.first?.deliveryFailure, .recordingReferenceChanged)
            XCTAssertEqual(reopened.tasks.first?.deliveryFailed, true)
            await reopened.refresh()
            await reopened.checkAgain(id: id)
            XCTAssertEqual(state.submissions.count, gatewayRejects ? 1 : 0)

            reopened.setDraft("另一条草稿")
            XCTAssertThrowsError(try reopened.reselectRecording(id: id))
            XCTAssertEqual(reopened.draft, "另一条草稿")
            reopened.setDraft("")
            XCTAssertTrue(try reopened.reselectRecording(id: id))
            XCTAssertEqual(reopened.draft, "这段录音说了什么？")
            XCTAssertEqual(reopened.draftAttachments, [note])
            XCTAssertFalse(try reopened.reselectRecording(id: id))
            try reopened.setRecordingAttachment(recordingAttachment())
            XCTAssertNotEqual(try reopened.enqueue(), id)
        }
    }

    func testRecordingReferenceWaitsForMacUpgradeWithoutSubmittingOrUploading() async throws {
        let oldMac = DeliveryScenario()
        DeliveryProtocol.install(oldMac)
        let (file, connection, client, store) = try setup()
        let attachment = recordingAttachment()
        var prepared = false
        store.prepareSubmission = { _ in prepared = true }
        try store.setRecordingAttachment(attachment)
        let id = try store.enqueue()
        await store.refresh()
        XCTAssertFalse(prepared)
        XCTAssertTrue(oldMac.submissions.isEmpty)
        XCTAssertEqual(store.tasks.first?.lastError, RemoteTaskStore.StoreError.unsupportedRecordingReferences.localizedDescription)
        XCTAssertNil(store.tasks.first?.firstAttemptAt)

        let upgradedMac = DeliveryScenario(supportsRecordingReferences: true)
        DeliveryProtocol.install(upgradedMac)
        DeliveryProtocol.configure(connection)
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopened.tasks.first?.deliveryFailure, .macUpgradeRequired)
        reopened.prepareSubmission = { _ in prepared = true }
        await reopened.checkAgain(id: id)
        await reopened.refresh()
        XCTAssertTrue(prepared)
        XCTAssertEqual(upgradedMac.submissions.count, 1)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(upgradedMac.submissions.first)) as? [String: Any])
        XCTAssertEqual(body["operation_id"] as? String, id.uuidString.lowercased())
    }

    func testCorruptOrDifferentIdentityJournalIsPreserved() throws {
        let (file, connection, client, store) = try setup()
        store.setDraft("Keep this draft")
        let original = try Data(contentsOf: file)
        let other = AgentConnection(workspaceID: connection.workspaceID, assistantID: connection.assistantID,
                                    instanceID: UUID(), baseURL: connection.baseURL)
        XCTAssertThrowsError(try RemoteTaskStore(file: file, connection: other, client: client))
        XCTAssertEqual(try Data(contentsOf: file), original)
        let corrupt = Data("broken journal".utf8); try corrupt.write(to: file)
        XCTAssertThrowsError(try RemoteTaskStore(file: file, connection: connection, client: client))
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testFailedLocalCommitDoesNotSubmitOrClearTheDraft() async throws {
        let state = DeliveryScenario(); DeliveryProtocol.install(state)
        let (file, _, _, store) = try setup()
        store.setDraft("Do not lose this input")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.enqueue())
        await store.refresh()
        XCTAssertEqual(store.draft, "Do not lose this input")
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertFalse(state.requests.contains { $0.httpMethod == "POST" })
    }

    func testRichHTMLAndMarkdownDeliverablesDecodeAndResolveAcrossMessagesAndWorkDetail() throws {
        let htmlID = UUID()
        let mdID = UUID()
        let htmlDoc = AgentAttachment(
            id: htmlID,
            name: "startup-roadmap.html",
            kind: .document,
            mediaType: "text/html",
            byteCount: 120_000,
            text: String(repeating: "a", count: 120_000)
        )
        let mdDoc = AgentAttachment(
            id: mdID,
            name: "competitive-matrix.md",
            kind: .document,
            mediaType: "text/markdown",
            byteCount: 80_000,
            text: String(repeating: "#", count: 80_000)
        )
        XCTAssertTrue(htmlDoc.isHTMLDocument)
        XCTAssertFalse(htmlDoc.isImmersiveStory)
        XCTAssertFalse(htmlDoc.isMarkdownDocument)
        XCTAssertTrue(mdDoc.isMarkdownDocument)
        XCTAssertFalse(mdDoc.isHTMLDocument)
        XCTAssertFalse(mdDoc.isImmersiveStory)
        XCTAssertNoThrow(try AgentAttachment.validate([htmlDoc, mdDoc]))

        let storyDoc = AgentAttachment(
            name: "MoMo-周记-2026-12-03_2026-12-09.html",
            kind: .document,
            mediaType: "text/html",
            byteCount: 120,
            text: "<!doctype html><html><head><meta name=\"momo-presentation\" content=\"story\" /></head><body>hi</body></html>"
        )
        let storyDocReversed = AgentAttachment(
            name: "story.html",
            kind: .document,
            mediaType: "text/html",
            byteCount: 120,
            text: "<!doctype html><html><head><meta content='story' name='momo-presentation'></head><body>hi</body></html>"
        )
        let mdWithStoryMeta = AgentAttachment(
            name: "notes.md",
            kind: .document,
            mediaType: "text/markdown",
            byteCount: 120,
            text: "<meta name=\"momo-presentation\" content=\"story\">",
            presentation: "story"
        )
        let offloadedStory = AgentAttachment(
            name: "MoMo-周记-2026-12-14_2026-12-20.html",
            kind: .document,
            mediaType: "text/html",
            byteCount: 98_000,
            assetSHA256: String(repeating: "b", count: 64),
            presentation: "story"
        )
        XCTAssertTrue(storyDoc.isImmersiveStory)
        XCTAssertTrue(storyDocReversed.isImmersiveStory)
        XCTAssertTrue(offloadedStory.needsRemotePayload)
        XCTAssertTrue(offloadedStory.isImmersiveStory)
        XCTAssertFalse(mdWithStoryMeta.isImmersiveStory)

        let oversized = AgentAttachment(
            name: "oversized.md",
            kind: .document,
            mediaType: "text/markdown",
            byteCount: 260_000,
            text: String(repeating: "x", count: 260_000)
        )
        XCTAssertThrowsError(try AgentAttachment.validate([oversized]))

        // Server-generated deliverables up to 512 KB decode without client upload validation limits.
        let serverDeliverableID = UUID()
        let serverPageJSON = """
        {
          "data": [{
            "id": "msg-proactive-1",
            "seq": 1,
            "role": "assistant",
            "content": "已为你整理好创业方案对比与原型。",
            "created_at": 1730620000.0,
            "run_id": "superagent:tkt-1",
            "attachments": [{
              "id": "\(serverDeliverableID.uuidString.lowercased())",
              "name": "interactive-prototype.html",
              "kind": "document",
              "media_type": "text/html",
              "byte_count": 320000,
              "text": "\(String(repeating: "p", count: 320_000))"
            }]
          }],
          "next_cursor": 1,
          "has_more": false
        }
        """.data(using: .utf8)!
        let page = try JSONDecoder().decode(ConversationPage.self, from: serverPageJSON)
        XCTAssertEqual(page.data.first?.attachments?.first?.id, serverDeliverableID)
        XCTAssertEqual(page.data.first?.attachments?.first?.isHTMLDocument, true)

        let detailWithAttachmentsJSON = """
        {
          "id": "sa_ticket:tkt-1",
          "ticket_id": "tkt-1",
          "title": "调研 AI 硬件创业切入点并输出可交互方案",
          "status": "completed",
          "status_label": "已完成",
          "origin_kind": "proactive_recording",
          "origin_label": "主动发现 · 录音触发",
          "cancellable": false,
          "matched_rules": ["research_and_synthesis"],
          "turn_count": 2,
          "step_count": 5,
          "todos": [],
          "activities": [],
          "attachments": [{
            "id": "\(mdID.uuidString.lowercased())",
            "name": "research-brief.md",
            "kind": "document",
            "media_type": "text/markdown",
            "byte_count": 2048,
            "text": "# 创业调研报告\\n\\n- 方案 A\\n- 方案 B"
          }]
        }
        """.data(using: .utf8)!
        let detail = try JSONDecoder().decode(ConversationWorkDetail.self, from: detailWithAttachmentsJSON)
        XCTAssertEqual(detail.attachments.count, 1)
        XCTAssertEqual(detail.attachments.first?.id, mdID)
        XCTAssertEqual(detail.attachments.first?.isMarkdownDocument, true)

        // Legacy work detail payloads without "attachments" still decode cleanly to [].
        let legacyDetailJSON = """
        {
          "id": "sa_ticket:tkt-legacy",
          "title": "旧版任务",
          "status": "completed",
          "status_label": "已完成",
          "origin_kind": "proactive_recording",
          "origin_label": "主动发现",
          "cancellable": false
        }
        """.data(using: .utf8)!
        let legacyDetail = try JSONDecoder().decode(ConversationWorkDetail.self, from: legacyDetailJSON)
        XCTAssertTrue(legacyDetail.attachments.isEmpty)
    }

    func testDraftSidecarNeverRewritesJournalAndClearedByEnqueue() async throws {
        let state = DeliveryScenario()
        DeliveryProtocol.install(state)
        let (file, connection, client, store) = try setup()
        XCTAssertTrue(store.isEmpty)

        // Persist a seeded journal once, then verify typing + flushDraft never touch tasks.json again.
        store.setDraft("第一条消息")
        _ = try store.enqueue()
        XCTAssertFalse(store.isEmpty)
        let journalWritesAfterFirstSend = store.journalWriteCount

        for partial in ["你", "你好", "你好世界", "你好世界，今天怎么样"] {
            store.setDraft(partial, fromUserTyping: true)
        }
        store.flushDraft()
        XCTAssertEqual(store.journalWriteCount, journalWritesAfterFirstSend)
        XCTAssertGreaterThanOrEqual(store.draftSidecarWriteCount, 1)

        let reopenedWithDraft = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopenedWithDraft.draft, "你好世界，今天怎么样")
        XCTAssertFalse(reopenedWithDraft.isEmpty)

        // Enqueuing clears the draft with a strictly newer draftRevision so stale sidecar never resurrects it.
        _ = try store.enqueue()
        XCTAssertEqual(store.draft, "")
        let reopenedAfterSend = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopenedAfterSend.draft, "")
        XCTAssertEqual(reopenedAfterSend.tasks.count, 2)
    }

    func testWaitingForReplyAndHasActiveTaskScaleLinearlyOnLargeTranscripts() async throws {
        let state = DeliveryScenario()
        DeliveryProtocol.install(state)
        let (file, connection, client, store) = try setup()

        // Seed a realistic 600-message, 100-task, 100-run journal on disk to ensure O(N) cached evaluation.
        let nowTs = Date().timeIntervalSince1970
        var messages: [[String: Any]] = []
        var runs: [[String: Any]] = []
        for idx in 1...300 {
            let runID = "run-\(idx)"
            messages.append([
                "id": "u-\(idx)", "seq": idx * 2 - 1, "role": "user",
                "content": "问题 \(idx)", "created_at": nowTs - Double(700 - idx), "run_id": runID
            ])
            messages.append([
                "id": "a-\(idx)", "seq": idx * 2, "role": "assistant",
                "content": "回复 \(idx)", "created_at": nowTs - Double(699 - idx), "run_id": runID
            ])
            runs.append([
                "run_id": runID, "session_id": "momo-main-\(connection.assistantID.uuidString.lowercased())",
                "status": "completed", "created_at": nowTs - Double(700 - idx)
            ])
        }
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        doc["messages"] = messages
        doc["sharedRuns"] = runs
        doc["messageCursor"] = 600
        try JSONSerialization.data(withJSONObject: doc).write(to: file)

        let largeStore = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertFalse(largeStore.isEmpty)
        XCTAssertFalse(largeStore.waitingForReply)
        XCTAssertFalse(largeStore.hasActiveTask)

        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for _ in 0..<50 {
                XCTAssertFalse(largeStore.waitingForReply)
                XCTAssertFalse(largeStore.hasActiveTask)
            }
        }
        XCTAssertLessThan(elapsed, .milliseconds(50), "Cached task activity lookup must stay sub-millisecond even on 600-message journals")
        _ = store
    }

    func testOutboxSidecarKeepsEnqueueAndSubmitOffFullJournalAndSurvivesColdReopen() async throws {
        let state = DeliveryScenario()
        DeliveryProtocol.install(state)
        let (file, connection, client, store) = try setup()

        // Seed a realistic 600-message journal (~250 KB) to verify send/submit never rewrite tasks.json synchronously.
        let nowTs = Date().timeIntervalSince1970
        let padding = String(repeating: "历史对话内容。", count: 25)
        var messages: [[String: Any]] = []
        for idx in 1...300 {
            let runID = "hist-\(idx)"
            messages.append([
                "id": "hu-\(idx)", "seq": idx * 2 - 1, "role": "user",
                "content": "问题 \(idx) \(padding)", "created_at": nowTs - Double(700 - idx), "run_id": runID
            ])
            messages.append([
                "id": "ha-\(idx)", "seq": idx * 2, "role": "assistant",
                "content": "回复 \(idx) \(padding)", "created_at": nowTs - Double(699 - idx), "run_id": runID
            ])
        }
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        doc["messages"] = messages
        doc["messageCursor"] = 600
        try JSONSerialization.data(withJSONObject: doc).write(to: file)
        let outboxFile = file.appendingPathExtension("outbox")

        let largeStore = try RemoteTaskStore(file: file, connection: connection, client: client)
        // Complete one-time initial conversation discovery before measuring steady-state send/submit disk I/O.
        await largeStore.refresh()
        largeStore.background()
        let journalWritesBeforeSend = largeStore.journalWriteCount
        largeStore.setDraft("第一句话。第二句话一起发。")

        let clock = ContinuousClock()
        var opID: UUID!
        let enqueueElapsed = try clock.measure {
            opID = try largeStore.enqueue()
        }
        XCTAssertLessThan(enqueueElapsed, .milliseconds(50), "enqueue() must write tiny outbox sidecar instead of encoding multi-MB tasks.json")
        XCTAssertEqual(largeStore.journalWriteCount, journalWritesBeforeSend, "enqueue() must not synchronously rewrite full tasks.json")
        XCTAssertEqual(largeStore.outboxSidecarWriteCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outboxFile.path))
        let outboxBytes = try Data(contentsOf: outboxFile).count
        let journalBytes = try Data(contentsOf: file).count
        XCTAssertLessThan(outboxBytes * 20, journalBytes, "Outbox sidecar must remain tiny compared to the full transcript journal")

        // Immediate cold reopen before consolidation recovers the enqueued task and cleared draft.
        let reopenedBeforeWire = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopenedBeforeWire.draft, "")
        XCTAssertEqual(reopenedBeforeWire.tasks.last?.id, opID)
        XCTAssertEqual(reopenedBeforeWire.tasks.last?.input, "第一句话。第二句话一起发。")
        XCTAssertEqual(reopenedBeforeWire.messages.count, 600)

        // Submitting persists firstAttemptAt + admission receipt via the tiny outbox sidecar too.
        await largeStore.refresh(userInitiated: true)
        XCTAssertEqual(largeStore.journalWriteCount, journalWritesBeforeSend)
        XCTAssertGreaterThanOrEqual(largeStore.outboxSidecarWriteCount, 3)

        let reopenedAfterSubmit = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopenedAfterSubmit.tasks.last?.id, opID)
        XCTAssertNotNil(reopenedAfterSubmit.tasks.last?.firstAttemptAt)
        XCTAssertEqual(reopenedAfterSubmit.tasks.last?.run?.runID, "run-one")

        // Consolidating on background() folds outbox into tasks.json and deletes tasks.json.outbox.
        largeStore.background()
        XCTAssertGreaterThan(largeStore.journalWriteCount, journalWritesBeforeSend)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outboxFile.path))
        let reopenedAfterConsolidation = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopenedAfterConsolidation.tasks.last?.id, opID)
        XCTAssertEqual(reopenedAfterConsolidation.tasks.last?.run?.runID, "run-one")
        _ = store
    }

    func testAddAttachmentsAsyncPersistsOffMainActorAndSurvivesReload() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("tasks.json")
        let connection = AgentConnection(
            workspaceID: UUID(), assistantID: UUID(), instanceID: UUID(),
            baseURL: URL(string: "https://agent.test")!
        )
        let client = try AgentClient(baseURL: connection.baseURL, credential: "secret", assistantID: connection.assistantID)
        let store = try RemoteTaskStore(file: file, connection: connection, client: client)

        let payload = Data(repeating: 0xAB, count: 64 * 1024)
        let preview = Data(repeating: 0xCD, count: 4 * 1024)
        let photo1 = AgentAttachment(name: "photo1.jpg", kind: .image, mediaType: "image/jpeg", byteCount: payload.count, data: payload, preview: preview)
        let photo2 = AgentAttachment(name: "photo2.jpg", kind: .image, mediaType: "image/jpeg", byteCount: payload.count, data: payload, preview: preview)

        try await store.addAttachmentsAsync([photo1, photo2])
        XCTAssertEqual(store.draftAttachments.map(\.id), [photo1.id, photo2.id])
        XCTAssertEqual(store.outboxSidecarWriteCount, 1)

        // Cold reopen before consolidation must recover both attachments from tasks.json.outbox.
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        XCTAssertEqual(reopened.draftAttachments.map(\.id), [photo1.id, photo2.id])
        XCTAssertEqual(reopened.draftAttachments.first?.data, payload)
        XCTAssertEqual(reopened.draftAttachments.last?.preview, preview)
    }

    func testNonTransientPrepareSubmissionFailureStopsAutoRetryUntilExplicitCheckAgain() async throws {
        let state = DeliveryScenario()
        DeliveryProtocol.install(state)
        let (file, connection, client, store) = try setup()
        store.setDraft("帮我推进这项待办：[原音](momoagent://source/3833295f-368f-4ded-8da8-d2e6f65a04f2/e1dda964-7f96-4f1c-856b-cb97bc4b23c0)")
        let id = try store.enqueue()
        var preparations = 0
        store.prepareSubmission = { _ in
            preparations += 1
            throw NSError(domain: "SyncError", code: 1, userInfo: [NSLocalizedDescriptionKey: "引用的录音稿已变化，请从转录页重新选择，任务尚未发送。"])
        }
        for _ in 0..<3 { await store.refresh() }
        XCTAssertEqual(preparations, 1, "A non-transient delivery failure must not spin-retry on every foreground poll")
        XCTAssertTrue(store.tasks.first?.deliveryFailed == true)
        XCTAssertTrue(state.submissions.isEmpty)

        // Reopening after a fix/restart must not silently auto-send an already failed task without user retry.
        store.background()
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        reopened.prepareSubmission = { _ in }
        await reopened.refresh()
        XCTAssertTrue(state.submissions.isEmpty, "Failed task must wait for explicit user retry rather than silently sending on refresh")

        await reopened.checkAgain(id: id)
        XCTAssertEqual(state.submissions.count, 1, "Explicit checkAgain must submit the previously failed task")
    }

    func testMultiImageBinaryUploadPersistsEachAssetSHA256Immediately() async throws {
        // 1st upload succeeds, 2nd upload fails on both initial attempt (#2) and immediate retry (#3),
        // then succeeds on explicit retry (#4). Image #1 must only ever be uploaded once.
        let state = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            failAttachmentUploadAttempts: [2, 3]
        )
        DeliveryProtocol.install(state)
        let (file, connection, client, store) = try setup()
        let firstBytes = Data(repeating: 0x11, count: 64)
        let secondBytes = Data(repeating: 0x22, count: 96)
        let firstDigest = SHA256.hash(data: firstBytes).map { String(format: "%02x", $0) }.joined()
        let secondDigest = SHA256.hash(data: secondBytes).map { String(format: "%02x", $0) }.joined()
        let firstPhoto = AgentAttachment(name: "one.png", kind: .image, mediaType: "image/png", byteCount: firstBytes.count, data: firstBytes)
        let secondPhoto = AgentAttachment(name: "two.png", kind: .image, mediaType: "image/png", byteCount: secondBytes.count, data: secondBytes)
        try store.addAttachments([firstPhoto, secondPhoto])
        store.setDraft("two screenshots")
        let id = try store.enqueue()
        await store.refresh()

        // After attempt #1 + immediate retry (where image #1 succeeded and image #2 failed twice),
        // image #1 already has assetSHA256 written back and was NOT re-uploaded on immediate retry.
        let afterFailure = try XCTUnwrap(store.tasks.first(where: { $0.id == id })?.attachments)
        XCTAssertEqual(afterFailure.count, 2)
        XCTAssertEqual(afterFailure[0].assetSHA256, firstDigest)
        XCTAssertNil(afterFailure[0].data)
        XCTAssertNil(afterFailure[1].assetSHA256)
        XCTAssertEqual(afterFailure[1].data, secondBytes)
        XCTAssertEqual(
            state.attachmentUploadKeys,
            [firstPhoto.id.uuidString.lowercased(), secondPhoto.id.uuidString.lowercased(), secondPhoto.id.uuidString.lowercased()],
            "Immediate retry must skip image #1 after its assetSHA256 was persisted"
        )

        // Survives process reconstruction and explicit retry only uploads image #2.
        store.background()
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        let restored = try XCTUnwrap(reopened.tasks.first(where: { $0.id == id })?.attachments)
        XCTAssertEqual(restored[0].assetSHA256, firstDigest)
        XCTAssertNil(restored[0].data)
        XCTAssertNil(restored[1].assetSHA256)

        await reopened.checkAgain(id: id)
        XCTAssertEqual(reopened.tasks.first(where: { $0.id == id })?.run?.runID, "run-one")
        let afterRetry = try XCTUnwrap(reopened.tasks.first(where: { $0.id == id })?.attachments)
        XCTAssertEqual(afterRetry[0].assetSHA256, firstDigest)
        XCTAssertEqual(afterRetry[1].assetSHA256, secondDigest)
        XCTAssertEqual(
            state.attachmentUploadKeys,
            [
                firstPhoto.id.uuidString.lowercased(),
                secondPhoto.id.uuidString.lowercased(),
                secondPhoto.id.uuidString.lowercased(),
                secondPhoto.id.uuidString.lowercased()
            ],
            "Image #1 must never be re-uploaded across retries or process restart"
        )
    }

    func testResumableAttachmentUploadCompletesAcrossInterruptedBackgroundWakesAndTracksActiveFlag() async throws {
        // Reproduces the real 11:22 outage (956 KiB lossless PNG cut by 25s background wake):
        // wake 1 commits 2 chunks then disconnects (both attempt #3 and immediate retry #4 fail);
        // wake 2 resumes without restarting from byte 0.
        let state = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            supportsResumableAttachmentUpload: true,
            failAttachmentUploadAttempts: [3, 4]
        )
        DeliveryProtocol.install(state)
        let (_, _, _, store) = try setup()
        var activityEvents: [Bool] = []
        store.onOutboxUploadActivityChanged = { activityEvents.append($0) }
        XCTAssertFalse(store.hasActiveOutboxUpload)

        // Create a 500 KiB lossless PNG (3 chunks at 192 KiB each).
        let payload = Data("\u{89}PNG\r\n\u{1A}\n".utf8) + Data((0..<(500 * 1024 - 8)).map { UInt8(($0 * 7) & 0xFF) })
        let expectedDigest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let photo = AgentAttachment(name: "retina-lossless.png", kind: .image, mediaType: "image/png", byteCount: payload.count, data: payload)
        try store.addAttachments([photo])
        store.setDraft("看看这张高清截图")
        let taskID = try store.enqueue()

        // Wake 1: uploads chunks 0 & 1 (384 KiB), then fails on chunk 2 (attempts #3 and #4).
        do {
            _ = try await store.deliverPendingInBackground()
            XCTFail("Expected wake 1 to fail on simulated disconnect during chunk 2")
        } catch {}
        XCTAssertTrue(store.hasPendingOutboxDelivery)
        XCTAssertFalse(store.hasActiveOutboxUpload, "Failed/backed-off outbox task must NOT hold hasActiveOutboxUpload")

        // Wake 2: resumes from persisted 384 KiB offset and finishes delivering message!
        let delivered = try await store.deliverPendingInBackground()
        XCTAssertTrue(delivered)
        XCTAssertFalse(store.hasPendingOutboxDelivery)
        XCTAssertFalse(store.hasActiveOutboxUpload)
        XCTAssertEqual(store.tasks.first(where: { $0.id == taskID })?.run?.runID, "run-one")
        XCTAssertEqual(store.tasks.first(where: { $0.id == taskID })?.attachments?.first?.assetSHA256, expectedDigest)
        XCTAssertTrue(activityEvents.contains(true), "hasActiveOutboxUpload must signal true while transmitting")
        XCTAssertEqual(activityEvents.last, false, "hasActiveOutboxUpload must return to false once idle")
        XCTAssertEqual(state.resumableStoredBytes(for: expectedDigest), payload)
        // Chunk 0 (0) & chunk 1 (192 KiB) succeeded on wake 1; chunk 2 failed twice on wake 1 (384 KiB);
        // wake 2 probed exact server offset (384 KiB) and uploaded ONLY chunk 2 (never restarting from byte 0!).
        XCTAssertEqual(state.resumableChunkOffsets(for: expectedDigest), [0, 192 * 1024, 384 * 1024, 384 * 1024, 384 * 1024])
    }

    func testLegacyPersistedJournalUpgradesToResumableUploadsAndMaintainsContinuousActiveFlagAndRecoversDigestMismatch() async throws {
        // 1. Seed a legacy persisted journal where conversation already has binaryAttachmentUpload == true
        //    and all older capabilities populated, EXCEPT resumableAttachmentUpload == nil (P0-2).
        let legacyState = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            supportsResumableAttachmentUpload: false
        )
        DeliveryProtocol.install(legacyState)
        let (file, connection, client, first) = try setup()
        first.setDraft("Legacy bootstrap")
        _ = try first.enqueue()
        await first.refresh()
        first.background()
        XCTAssertEqual(first.conversation?.capabilities.binaryAttachmentUpload, true)
        XCTAssertNil(first.conversation?.capabilities.resumableAttachmentUpload)

        // 2. Mac upgrades to advertise resumable_attachment_upload == true. Reopen existing paired journal,
        //    send a 2-image message (the real 2-PNG scenario), and inject 1 digest_mismatch on image #1 (P0-4).
        let upgradedState = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            supportsResumableAttachmentUpload: true,
            injectDigestMismatchCount: 1
        )
        DeliveryProtocol.install(upgradedState)
        DeliveryProtocol.configure(connection)
        let reopened = try RemoteTaskStore(file: file, connection: connection, client: client)
        var activityEvents: [Bool] = []
        reopened.onOutboxUploadActivityChanged = { activityEvents.append($0) }

        let img1 = Data("\u{89}PNG\r\n\u{1A}\n".utf8) + Data((0..<(260 * 1024 - 8)).map { UInt8(($0 * 3) & 0xFF) })
        let img2 = Data("\u{89}PNG\r\n\u{1A}\n".utf8) + Data((0..<(220 * 1024 - 8)).map { UInt8(($0 * 5) & 0xFF) })
        let sha1 = SHA256.hash(data: img1).map { String(format: "%02x", $0) }.joined()
        let sha2 = SHA256.hash(data: img2).map { String(format: "%02x", $0) }.joined()
        try reopened.addAttachments([
            AgentAttachment(name: "a.png", kind: .image, mediaType: "image/png", byteCount: img1.count, data: img1),
            AgentAttachment(name: "b.png", kind: .image, mediaType: "image/png", byteCount: img2.count, data: img2),
        ])
        reopened.setDraft("两张截图")
        let taskID = try reopened.enqueue()
        await reopened.refresh()

        // Must have refreshed capabilities once on-demand, upgraded to resumable chunked upload,
        // recovered cleanly from the injected digest_mismatch without setting needsReview, and
        // held hasActiveOutboxUpload continuously true with ZERO inter-attachment dip!
        XCTAssertEqual(reopened.conversation?.capabilities.resumableAttachmentUpload, true)
        let deliveredTask = try XCTUnwrap(reopened.tasks.first(where: { $0.id == taskID }))
        XCTAssertEqual(deliveredTask.run?.runID, "run-one")
        XCTAssertFalse(deliveredTask.needsReview)
        XCTAssertEqual(upgradedState.resumableStoredBytes(for: sha1), img1)
        XCTAssertEqual(upgradedState.resumableStoredBytes(for: sha2), img2)
        XCTAssertEqual(activityEvents, [true, false], "Multi-attachment submit must NOT flicker hasActiveOutboxUpload false between images or before POST")

        // 3. Exhausted 409 upload_offset_mismatch must keep the outbox task retryable (needsReview == false).
        let conflictState = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            supportsResumableAttachmentUpload: true,
            alwaysReturnUploadOffsetMismatch: true
        )
        DeliveryProtocol.install(conflictState)
        DeliveryProtocol.configure(connection)
        let img3 = Data("\u{89}PNG\r\n\u{1A}\n".utf8) + Data((0..<(210 * 1024 - 8)).map { UInt8(($0 * 9) & 0xFF) })
        try reopened.addAttachments([
            AgentAttachment(name: "c.png", kind: .image, mediaType: "image/png", byteCount: img3.count, data: img3),
        ])
        reopened.setDraft("冲突测试")
        let conflictID = try reopened.enqueue()
        await reopened.refresh()
        let conflictTask = try XCTUnwrap(reopened.tasks.first(where: { $0.id == conflictID }))
        XCTAssertFalse(conflictTask.needsReview, "Recoverable 409 upload_offset_mismatch must never strand outbox behind needsReview")
        XCTAssertTrue(reopened.hasPendingOutboxDelivery)
    }

    func testResolveAttachmentFileURLCoalescesConcurrentDownloadsHandlesCorruptionAndCancellation() async throws {
        let payload = Data("synthetic-mp4-\(UUID().uuidString)-\(String(repeating: "A", count: 4096))".utf8)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let cacheDir = try XCTUnwrap(
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent("MoMoAgent", isDirectory: true)
                .appendingPathComponent("conversation-attachments-v1", isDirectory: true)
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(digest))
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent("files").appendingPathComponent(digest))
        }
        try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(digest))
        try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent("files").appendingPathComponent(digest))

        actor VideoStreamTransport: AgentTransport {
            let payload: Data
            var openCount = 0
            var cancelCount = 0
            var holdUntilCancelled = false
            var delayNanos: UInt64 = 80_000_000
            let requiresExclusiveRouting = true
            init(payload: Data) { self.payload = payload }
            func setHoldMode(_ hold: Bool) { holdUntilCancelled = hold }
            func setDelay(_ ns: UInt64) { delayNanos = ns }
            func recordCancel() { cancelCount += 1 }
            func open(_ request: URLRequest) async throws -> AgentByteStream? {
                openCount += 1
                let body = payload
                let hold = holdUntilCancelled
                let delay = delayNanos
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    let producer = Task {
                        if hold {
                            continuation.yield(body.prefix(16))
                            while !Task.isCancelled {
                                try? await Task.sleep(nanoseconds: 20_000_000)
                            }
                            continuation.finish(throwing: CancellationError())
                        } else {
                            try? await Task.sleep(nanoseconds: delay)
                            continuation.yield(body.prefix(body.count / 2))
                            continuation.yield(body.suffix(from: body.count / 2))
                            continuation.finish()
                        }
                    }
                    continuation.onTermination = { _ in
                        producer.cancel()
                        Task { await self.recordCancel() }
                    }
                }
                return AgentByteStream(
                    status: 200,
                    contentType: "video/mp4",
                    contentLength: Int64(body.count),
                    acceptRanges: "bytes",
                    chunks: stream,
                    cancel: { Task { await self.recordCancel() } }
                )
            }
        }

        let transport = VideoStreamTransport(payload: payload)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let connection = AgentConnection(
            workspaceID: UUID(),
            assistantID: UUID(),
            instanceID: UUID(),
            baseURL: URL(string: "https://video-fixture.invalid")!
        )
        let client = try AgentClient(
            baseURL: connection.baseURL,
            credential: "synthetic",
            assistantID: connection.assistantID,
            transport: transport
        )
        let store = try RemoteTaskStore(file: root.appendingPathComponent("tasks.json"), connection: connection, client: client)
        let attachment = AgentAttachment(
            name: "demo.mp4",
            kind: .document,
            mediaType: "video/mp4",
            byteCount: payload.count,
            assetSHA256: digest
        )

        // 1. Concurrent downloads for the same sha256 coalesce to a single upstream stream.
        async let firstURL = store.resolveAttachmentFileURL(attachment, filename: "demo.mp4")
        async let secondURL = store.resolveAttachmentFileURL(attachment, filename: "demo-copy.mp4")
        let (url1, url2) = try await (firstURL, secondURL)
        let opensAfterCoalesced = await transport.openCount
        XCTAssertEqual(opensAfterCoalesced, 1, "Concurrent resolveAttachmentFileURL calls must coalesce into one upstream request")
        XCTAssertEqual(try Data(contentsOf: url1), payload)
        XCTAssertEqual(try Data(contentsOf: url2), payload)

        // 2. Corrupting the cached raw file purges both raw + hardlinked files and re-fetches cleanly.
        try Data("corrupted".utf8).write(to: cacheDir.appendingPathComponent(digest), options: .atomic)
        let cachedAfterCorruption = await store.cachedAttachmentFileURL(sha256: digest, filename: "demo.mp4")
        XCTAssertNil(cachedAfterCorruption)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url1.path), "Stale hardlink/copy must be purged when raw cache fails SHA-256")
        await transport.setDelay(5_000_000)
        let repairedURL = try await store.resolveAttachmentFileURL(attachment, filename: "demo.mp4")
        XCTAssertEqual(try Data(contentsOf: repairedURL), payload)
        let opensAfterRepair = await transport.openCount
        XCTAssertEqual(opensAfterRepair, 2)

        // 3. Cancellation cancels the underlying stream and leaves no leftover .download-* temp files.
        let cancelPayload = Data("cancel-mp4-\(UUID().uuidString)".utf8)
        let cancelDigest = SHA256.hash(data: cancelPayload).map { String(format: "%02x", $0) }.joined()
        addTeardownBlock {
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(cancelDigest))
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent("files").appendingPathComponent(cancelDigest))
        }
        await transport.setHoldMode(true)
        let cancelAttachment = AgentAttachment(
            name: "cancel.mp4",
            kind: .document,
            mediaType: "video/mp4",
            byteCount: cancelPayload.count,
            assetSHA256: cancelDigest
        )
        let downloadTask = Task { try await store.resolveAttachmentFileURL(cancelAttachment, filename: "cancel.mp4") }
        try await Task.sleep(nanoseconds: 60_000_000)
        downloadTask.cancel()
        do {
            _ = try await downloadTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        let cancels = await transport.cancelCount
        XCTAssertGreaterThan(cancels, 0, "Cancelling resolveAttachmentFileURL must cancel the underlying byte stream")
        let leftoverTemps = (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path))?.filter { $0.hasPrefix(".download-") } ?? []
        XCTAssertTrue(leftoverTemps.isEmpty, "Cancelled download must clean up .download-* temp files")
    }

    func testResumableVideoUploadReportsChunkProgressAndClearsStateOnCompletion() async throws {
        let state = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            supportsResumableAttachmentUpload: true
        )
        DeliveryProtocol.install(state)
        let (_, _, client, store) = try setup()

        let payload = Data((0..<(500 * 1024)).map { UInt8(($0 * 13 + 7) & 0xFF) })
        let expectedDigest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        // 1. Direct AgentClient callback reports exact per-chunk received_bytes / total_bytes.
        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(Int, Int)] = []
            func append(_ received: Int, _ total: Int) { lock.withLock { items.append((received, total)) } }
            var snapshot: [(Int, Int)] { lock.withLock { items } }
        }
        let recorder = ProgressRecorder()
        let directReceipt = try await client.uploadConversationAttachment(
            payload,
            mediaType: "video/mp4",
            filename: "direct.mp4",
            operationID: UUID(),
            resumable: true,
            onProgress: { received, total in
                recorder.append(received, total)
            }
        )
        XCTAssertEqual(directReceipt.assetSHA256, expectedDigest)
        let recordedDirect = recorder.snapshot
        XCTAssertEqual(recordedDirect.map(\.0), [192 * 1024, 384 * 1024, payload.count])
        XCTAssertTrue(recordedDirect.allSatisfy { $0.1 == payload.count })

        // 2. Store enqueue initializes uploading state immediately and clears it completely once delivered.
        let videoPayload = Data((0..<(420 * 1024)).map { UInt8(($0 * 11 + 3) & 0xFF) })
        let videoDigest = SHA256.hash(data: videoPayload).map { String(format: "%02x", $0) }.joined()
        let video = AgentAttachment(
            name: "seoul-walk.mp4",
            kind: .document,
            mediaType: "video/mp4",
            byteCount: videoPayload.count,
            data: videoPayload,
            durationSeconds: 18
        )
        try store.addAttachments([video])
        let taskID = try store.enqueue()
        let initial = try XCTUnwrap(store.attachmentUploadStates[video.id])
        XCTAssertEqual(initial.phase, .uploading)
        XCTAssertEqual(initial.receivedBytes, 0)
        XCTAssertEqual(initial.totalBytes, videoPayload.count)

        await store.refresh()
        let delivered = try XCTUnwrap(store.tasks.first(where: { $0.id == taskID }))
        XCTAssertEqual(delivered.run?.runID, "run-one")
        XCTAssertEqual(delivered.attachments?.first?.assetSHA256, videoDigest)
        XCTAssertNil(store.attachmentUploadStates[video.id], "Completed video upload must clear attachmentUploadStates")
        XCTAssertTrue(store.attachmentUploadStates.isEmpty)
        XCTAssertEqual(state.resumableStoredBytes(for: videoDigest), videoPayload)
    }

    func testVideoUploadFailurePreservesProgressAndCheckAgainResumesWithoutResettingToZero() async throws {
        // Chunk 0 (192 KiB) & chunk 1 (384 KiB) succeed; attempt 3 & immediate repair attempt 4 fail.
        let state = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            supportsResumableAttachmentUpload: true,
            failAttachmentUploadAttempts: [3, 4]
        )
        DeliveryProtocol.install(state)
        let (_, _, _, store) = try setup()

        let payload = Data((0..<(500 * 1024)).map { UInt8(($0 * 17 + 5) & 0xFF) })
        let expectedDigest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let video = AgentAttachment(
            name: "climb-clip.mp4",
            kind: .document,
            mediaType: "video/mp4",
            byteCount: payload.count,
            data: payload,
            durationSeconds: 26
        )
        try store.addAttachments([video])
        let taskID = try store.enqueue()

        await store.refresh()
        let failedProgress = try XCTUnwrap(store.attachmentUploadStates[video.id])
        XCTAssertEqual(failedProgress.phase, .failed)
        XCTAssertEqual(failedProgress.receivedBytes, 384 * 1024, "Interrupted upload must preserve confirmed chunk progress")
        XCTAssertEqual(failedProgress.totalBytes, payload.count)
        XCTAssertNil(store.tasks.first(where: { $0.id == taskID })?.run)

        // Manual retry resumes from 384 KiB without resetting progress to 0 or re-uploading earlier chunks.
        await store.checkAgain(id: taskID)
        let task = try XCTUnwrap(store.tasks.first(where: { $0.id == taskID }))
        XCTAssertEqual(task.run?.runID, "run-one")
        XCTAssertEqual(task.attachments?.first?.assetSHA256, expectedDigest)
        XCTAssertNil(store.attachmentUploadStates[video.id])
        XCTAssertEqual(state.resumableStoredBytes(for: expectedDigest), payload)
        XCTAssertEqual(state.resumableChunkOffsets(for: expectedDigest), [0, 192 * 1024, 384 * 1024, 384 * 1024, 384 * 1024])
    }

    func testCancelVideoUploadStopsAutoRetryPreservesProgressAndResumesOnCheckAgain() async throws {
        let hitThirdChunk = DispatchSemaphore(value: 0)
        let releaseThirdChunk = DispatchSemaphore(value: 0)
        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var triggered = false
            func take() -> Bool { lock.withLock { if triggered { return false }; triggered = true; return true } }
        }
        let pauseOnce = OnceFlag()
        let state = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            supportsResumableAttachmentUpload: true,
            onBeforeChunkAttempt: { attempt in
                if attempt == 3, pauseOnce.take() {
                    hitThirdChunk.signal()
                    _ = releaseThirdChunk.wait(timeout: .now() + 2)
                    throw URLError(.cancelled)
                }
            }
        )
        DeliveryProtocol.install(state)
        let (_, _, _, store) = try setup()

        let payload = Data((0..<(700 * 1024)).map { UInt8(($0 * 19 + 11) & 0xFF) })
        let expectedDigest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let video = AgentAttachment(
            name: "cancel-resume.mp4",
            kind: .document,
            mediaType: "video/mp4",
            byteCount: payload.count,
            data: payload,
            durationSeconds: 42
        )
        try store.addAttachments([video])
        let taskID = try store.enqueue()

        let refreshTask = Task { await store.refresh() }
        let reached: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: hitThirdChunk.wait(timeout: .now() + 5) == .success)
            }
        }
        XCTAssertTrue(reached, "Expected upload to reach chunk 3 after chunks 1 & 2 succeeded")
        // Allow MainActor progress callbacks for chunks 1 & 2 to settle before user taps cancel.
        for _ in 0..<20 where (store.attachmentUploadStates[video.id]?.receivedBytes ?? 0) < 384 * 1024 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let cancelled = store.cancelAttachmentUpload(attachmentID: video.id)
        releaseThirdChunk.signal()
        await refreshTask.value

        XCTAssertTrue(cancelled)
        let cancelledTask = try XCTUnwrap(store.tasks.first(where: { $0.id == taskID }))
        XCTAssertEqual(cancelledTask.deliveryFailure, .uploadCancelled)
        XCTAssertTrue(cancelledTask.needsReview)
        XCTAssertTrue(cancelledTask.deliveryFailed)
        XCTAssertFalse(store.hasPendingOutboxDelivery, "User-cancelled video upload must NOT auto-retry in background")

        let pausedState = try XCTUnwrap(store.attachmentUploadStates[video.id])
        XCTAssertEqual(pausedState.phase, .failed)
        XCTAssertEqual(pausedState.receivedBytes, 384 * 1024, "Cancelled upload must keep 384 KiB progress")

        // Background refresh must not auto-restart a user-cancelled upload.
        let offsetsBeforeRefresh = state.resumableChunkOffsets(for: expectedDigest)
        await store.refresh()
        XCTAssertEqual(state.resumableChunkOffsets(for: expectedDigest), offsetsBeforeRefresh)
        XCTAssertEqual(store.tasks.first(where: { $0.id == taskID })?.deliveryFailure, .uploadCancelled)

        // Explicit retry resumes seamlessly from 384 KiB (even with rapid double-tap checkAgain calls).
        async let retry1: Void = store.checkAgain(id: taskID)
        async let retry2: Void = store.checkAgain(id: taskID)
        _ = await (retry1, retry2)

        let finished = try XCTUnwrap(store.tasks.first(where: { $0.id == taskID }))
        XCTAssertEqual(finished.run?.runID, "run-one")
        XCTAssertNil(finished.deliveryFailure)
        XCTAssertFalse(finished.needsReview)
        XCTAssertEqual(finished.attachments?.first?.assetSHA256, expectedDigest)
        XCTAssertNil(store.attachmentUploadStates[video.id])
        XCTAssertEqual(state.resumableStoredBytes(for: expectedDigest), payload)
        // Must resume from 384 KiB -> 576 KiB without ever restarting from byte 0.
        XCTAssertEqual(state.resumableChunkOffsets(for: expectedDigest), [0, 192 * 1024, 384 * 1024, 576 * 1024])
    }

    func testMultiVideoCancelPreservesFirstUploadedVideoAndResumesSecondFromProgress() async throws {
        let hitSecondVideoChunk2 = DispatchSemaphore(value: 0)
        let releaseSecondVideoChunk2 = DispatchSemaphore(value: 0)
        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var triggered = false
            func take() -> Bool { lock.withLock { if triggered { return false }; triggered = true; return true } }
        }
        let pauseOnce = OnceFlag()
        // video1 is 120 KiB (1 chunk = attempt 1); video2 is 450 KiB (chunk 0 = attempt 2, chunk 1 = attempt 3).
        let state = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            supportsResumableAttachmentUpload: true,
            onBeforeChunkAttempt: { attempt in
                if attempt == 3, pauseOnce.take() {
                    hitSecondVideoChunk2.signal()
                    _ = releaseSecondVideoChunk2.wait(timeout: .now() + 2)
                    throw URLError(.cancelled)
                }
            }
        )
        DeliveryProtocol.install(state)
        let (_, _, _, store) = try setup()

        let payload1 = Data((0..<(120 * 1024)).map { UInt8(($0 * 5 + 1) & 0xFF) })
        let payload2 = Data((0..<(450 * 1024)).map { UInt8(($0 * 7 + 3) & 0xFF) })
        let digest1 = SHA256.hash(data: payload1).map { String(format: "%02x", $0) }.joined()
        let digest2 = SHA256.hash(data: payload2).map { String(format: "%02x", $0) }.joined()
        let video1 = AgentAttachment(name: "clip-1.mp4", kind: .document, mediaType: "video/mp4", byteCount: payload1.count, data: payload1, durationSeconds: 8)
        let video2 = AgentAttachment(name: "clip-2.mp4", kind: .document, mediaType: "video/mp4", byteCount: payload2.count, data: payload2, durationSeconds: 21)
        let image = AgentAttachment(name: "note.jpg", kind: .image, mediaType: "image/jpeg", byteCount: 8_192, data: Data(repeating: 0xAA, count: 8_192))

        try store.addAttachments([video1, video2, image])
        let taskID = try store.enqueue()
        // Non-video image must not populate attachmentUploadStates.
        XCTAssertNil(store.attachmentUploadStates[image.id])
        XCTAssertNotNil(store.attachmentUploadStates[video1.id])
        XCTAssertNotNil(store.attachmentUploadStates[video2.id])

        let refreshTask = Task { await store.refresh() }
        let reached: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: hitSecondVideoChunk2.wait(timeout: .now() + 5) == .success)
            }
        }
        XCTAssertTrue(reached)
        // Cancel immediately without waiting for MainActor progress drain: synchronous UploadProgressBox must retain exact 192 KiB.
        XCTAssertTrue(store.cancelAttachmentUpload(attachmentID: video2.id))
        releaseSecondVideoChunk2.signal()
        await refreshTask.value

        let paused = try XCTUnwrap(store.tasks.first(where: { $0.id == taskID }))
        XCTAssertEqual(paused.attachments?.first(where: { $0.id == video1.id })?.assetSHA256, digest1)
        XCTAssertNil(store.attachmentUploadStates[video1.id], "Already uploaded video1 must stay cleared")
        XCTAssertNil(store.attachmentUploadStates[image.id], "Non-video attachment must not leak into attachmentUploadStates")
        let pausedVideo2 = try XCTUnwrap(store.attachmentUploadStates[video2.id])
        XCTAssertEqual(pausedVideo2.phase, .failed)
        XCTAssertEqual(pausedVideo2.receivedBytes, 192 * 1024)

        // Retry must NOT re-upload video1 and must resume video2 from 192 KiB.
        await store.checkAgain(id: taskID)
        let done = try XCTUnwrap(store.tasks.first(where: { $0.id == taskID }))
        XCTAssertEqual(done.run?.runID, "run-one")
        XCTAssertEqual(done.attachments?.first(where: { $0.id == video1.id })?.assetSHA256, digest1)
        XCTAssertEqual(done.attachments?.first(where: { $0.id == video2.id })?.assetSHA256, digest2)
        XCTAssertTrue(store.attachmentUploadStates.isEmpty)
        XCTAssertEqual(state.resumableChunkOffsets(for: digest1), [0])
        XCTAssertEqual(state.resumableChunkOffsets(for: digest2), [0, 192 * 1024, 384 * 1024])
    }

    func testVideoUploadNeedsReviewFailureCanBeRetriedViaCheckAgain() async throws {
        // Attempt 2 returns HTTP 400 (non-transient -> sets needsReview = true while video is still pending upload).
        let state = DeliveryScenario(
            supportsBinaryAttachmentUpload: true,
            supportsResumableAttachmentUpload: true,
            httpErrorStatusByAttempt: [2: 400]
        )
        DeliveryProtocol.install(state)
        let (_, _, _, store) = try setup()

        let payload = Data((0..<(320 * 1024)).map { UInt8(($0 * 23 + 9) & 0xFF) })
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let video = AgentAttachment(name: "retry-400.mp4", kind: .document, mediaType: "video/mp4", byteCount: payload.count, data: payload, durationSeconds: 14)

        try store.addAttachments([video])
        let taskID = try store.enqueue()
        await store.refresh()

        let failed = try XCTUnwrap(store.tasks.first(where: { $0.id == taskID }))
        XCTAssertTrue(failed.needsReview)
        XCTAssertTrue(failed.deliveryFailed)
        XCTAssertNil(failed.run)
        XCTAssertEqual(store.attachmentUploadStates[video.id]?.phase, .failed)
        XCTAssertEqual(store.attachmentUploadStates[video.id]?.receivedBytes, 192 * 1024)

        // Because the message was never submitted to the server yet, tapping retry must resume upload cleanly.
        await store.checkAgain(id: taskID)
        let done = try XCTUnwrap(store.tasks.first(where: { $0.id == taskID }))
        XCTAssertEqual(done.run?.runID, "run-one")
        XCTAssertFalse(done.needsReview)
        XCTAssertEqual(done.attachments?.first?.assetSHA256, digest)
        XCTAssertTrue(store.attachmentUploadStates.isEmpty)
        XCTAssertEqual(state.resumableStoredBytes(for: digest), payload)
    }
}

private final class DeliveryScenario: @unchecked Sendable {
    var connection: AgentConnection?
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private var bodies: [Data] = []
    private var uploadedKeys: [String] = []
    private var session = ""
    private var polls = 0
    let receiptsToLose: Int
    let status: String
    let missingRun: Bool
    let loseFirstStatus: Bool
    let supportsRecordingReferences: Bool
    let rejectsRecordingReference: Bool
    let supportsBinaryAttachmentUpload: Bool
    let supportsResumableAttachmentUpload: Bool
    let failAttachmentUploadAttempts: Set<Int>
    let httpErrorStatusByAttempt: [Int: Int]
    let onBeforeChunkAttempt: (@Sendable (Int) throws -> Void)?
    private var remainingDigestMismatches: Int
    let alwaysReturnUploadOffsetMismatch: Bool
    private var resumableBuffers: [String: Data] = [:]
    private var resumableOffsets: [String: [Int]] = [:]
    init(receiptsToLose: Int = 0, status: String = "running", missingRun: Bool = false, loseFirstStatus: Bool = false,
         supportsRecordingReferences: Bool = false, rejectsRecordingReference: Bool = false,
         supportsBinaryAttachmentUpload: Bool = false, supportsResumableAttachmentUpload: Bool = false,
         failAttachmentUploadAttempts: Set<Int> = [],
         httpErrorStatusByAttempt: [Int: Int] = [:],
         injectDigestMismatchCount: Int = 0,
         alwaysReturnUploadOffsetMismatch: Bool = false,
         onBeforeChunkAttempt: (@Sendable (Int) throws -> Void)? = nil) {
        self.receiptsToLose = receiptsToLose; self.status = status; self.missingRun = missingRun
        self.loseFirstStatus = loseFirstStatus
        self.supportsRecordingReferences = supportsRecordingReferences
        self.rejectsRecordingReference = rejectsRecordingReference
        self.supportsBinaryAttachmentUpload = supportsBinaryAttachmentUpload
        self.supportsResumableAttachmentUpload = supportsResumableAttachmentUpload
        self.failAttachmentUploadAttempts = failAttachmentUploadAttempts
        self.httpErrorStatusByAttempt = httpErrorStatusByAttempt
        self.remainingDigestMismatches = injectDigestMismatchCount
        self.alwaysReturnUploadOffsetMismatch = alwaysReturnUploadOffsetMismatch
        self.onBeforeChunkAttempt = onBeforeChunkAttempt
    }
    var requests: [URLRequest] { lock.withLock { recorded } }
    var submissions: [Data] { lock.withLock { bodies } }
    var attachmentUploadKeys: [String] { lock.withLock { uploadedKeys } }
    func resumableStoredBytes(for sha: String) -> Data? { lock.withLock { resumableBuffers[sha] } }
    func resumableChunkOffsets(for sha: String) -> [Int] { lock.withLock { resumableOffsets[sha] ?? [] } }

    func reply(_ request: URLRequest) throws -> Data {
        var beforeChunkAttempt: Int?
        if request.httpMethod == "POST", request.url!.path == "/momo/v1/conversation/attachments",
           request.value(forHTTPHeaderField: "X-MoMo-Upload-SHA256") != nil {
            let body = request.httpBody ?? Data()
            if body.isEmpty, request.httpBodyStream != nil {
                // Peek via Content-Length header to avoid consuming the stream before lock.
                if let len = request.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init), len > 0 {
                    beforeChunkAttempt = lock.withLock { uploadedKeys.count + 1 }
                }
            } else if !body.isEmpty {
                beforeChunkAttempt = lock.withLock { uploadedKeys.count + 1 }
            }
        }
        if let attempt = beforeChunkAttempt {
            try onBeforeChunkAttempt?(attempt)
        }
        return try lock.withLock {
            recorded.append(request)
            if request.url!.path == "/momo/v1/conversation" {
                let c = connection!
                session = "momo-main-" + c.assistantID.uuidString.lowercased()
                var capabilities: [String: Any] = [
                    "shared_conversation": true,
                    "server_owned_completion": true,
                    "durable_steering": true,
                    "independent_chat_while_waiting": false,
                    "system_push": false,
                    "recording_references": supportsRecordingReferences,
                    "binary_attachment_upload": supportsBinaryAttachmentUpload,
                ]
                if supportsResumableAttachmentUpload {
                    capabilities["resumable_attachment_upload"] = true
                }
                return try JSONSerialization.data(withJSONObject: ["conversation_id": "fixture", "session_id": session,
                    "assistant_id": c.assistantID.uuidString, "instance_id": c.instanceID.uuidString,
                    "capabilities": capabilities])
            }
            if request.httpMethod == "POST", request.url!.path == "/momo/v1/conversation/attachments" {
                var body = request.httpBody ?? Data()
                if body.isEmpty, let stream = request.httpBodyStream {
                    stream.open(); defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        if count <= 0 { break }; body.append(buffer, count: count)
                    }
                }
                if supportsResumableAttachmentUpload,
                   let expectedSHA = request.value(forHTTPHeaderField: "X-MoMo-Upload-SHA256"),
                   let rawOffset = request.value(forHTTPHeaderField: "X-MoMo-Upload-Offset"),
                   let offset = Int(rawOffset),
                   let rawTotal = request.value(forHTTPHeaderField: "X-MoMo-Upload-Total"),
                   let total = Int(rawTotal) {
                    var current = resumableBuffers[expectedSHA] ?? Data()
                    if body.isEmpty {
                        if current.count == total {
                            let digest = SHA256.hash(data: current).map { String(format: "%02x", $0) }.joined()
                            let mediaType = request.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
                            return try JSONSerialization.data(withJSONObject: [
                                "asset_sha256": digest,
                                "byte_count": current.count,
                                "media_type": mediaType
                            ])
                        }
                        return try JSONSerialization.data(withJSONObject: [
                            "received_bytes": current.count,
                            "total_bytes": total,
                            "complete": false,
                            "__status": 202
                        ])
                    }
                    let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
                    uploadedKeys.append(key)
                    resumableOffsets[expectedSHA, default: []].append(offset)
                    if failAttachmentUploadAttempts.contains(uploadedKeys.count) {
                        throw URLError(.networkConnectionLost)
                    }
                    if let status = httpErrorStatusByAttempt[uploadedKeys.count] {
                        return try JSONSerialization.data(withJSONObject: [
                            "error": ["code": "temporary_reject", "message": "rejected"],
                            "__status": status
                        ])
                    }
                    if alwaysReturnUploadOffsetMismatch || offset != current.count {
                        return try JSONSerialization.data(withJSONObject: [
                            "error": ["code": "upload_offset_mismatch", "message": "mismatch"],
                            "received_bytes": current.count,
                            "__status": 409
                        ])
                    }
                    current.append(body)
                    resumableBuffers[expectedSHA] = current
                    if current.count < total {
                        return try JSONSerialization.data(withJSONObject: [
                            "received_bytes": current.count,
                            "total_bytes": total,
                            "complete": false,
                            "__status": 202
                        ])
                    }
                    if remainingDigestMismatches > 0 {
                        remainingDigestMismatches -= 1
                        resumableBuffers.removeValue(forKey: expectedSHA)
                        return try JSONSerialization.data(withJSONObject: [
                            "error": ["code": "digest_mismatch", "message": "corrupt partial"],
                            "__status": 400
                        ])
                    }
                    let digest = SHA256.hash(data: current).map { String(format: "%02x", $0) }.joined()
                    let mediaType = request.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
                    return try JSONSerialization.data(withJSONObject: [
                        "asset_sha256": digest,
                        "byte_count": current.count,
                        "media_type": mediaType
                    ])
                }
                let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
                uploadedKeys.append(key)
                if failAttachmentUploadAttempts.contains(uploadedKeys.count) {
                    throw URLError(.networkConnectionLost)
                }
                let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
                let mediaType = request.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
                return try JSONSerialization.data(withJSONObject: [
                    "asset_sha256": digest,
                    "byte_count": body.count,
                    "media_type": mediaType
                ])
            }
            if request.httpMethod == "GET", request.url!.path == "/momo/v1/conversation/messages" { return Data(#"{"data":[],"next_cursor":0,"has_more":false}"#.utf8) }
            if request.url!.path == "/momo/v1/conversation/runs" { return Data(#"{"data":[]}"#.utf8) }
            if request.url!.path.hasSuffix("/capabilities") {
                return Data(#"{"features":{"run_submission":true,"runs_idempotency":{"supported":true,"durable":true,"retention_seconds":86400}}}"#.utf8)
            }
            if request.httpMethod == "POST" {
                let stream = request.httpBodyStream!
                stream.open(); defer { stream.close() }
                var body = Data(), buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }; body.append(buffer, count: count)
                }
                bodies.append(body)
                if rejectsRecordingReference {
                    return Data(#"{"error":{"code":"recording_reference_changed","message":"recording_reference_changed"}}"#.utf8)
                }
                if bodies.count <= receiptsToLose { throw URLError(.timedOut) }
                return try JSONSerialization.data(withJSONObject: ["run_id": "run-one", "status": "started"])
            }
            polls += 1
            if loseFirstStatus && polls == 1 { throw URLError(.badURL) }
            return try JSONSerialization.data(withJSONObject: ["run_id": "run-one", "session_id": session,
                                                               "status": status == "unknown" ? "unknown" : polls == 1 ? "running" : "completed", "output": "actual-result"])
        }
    }
}

private final class DeliveryProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var scenario: DeliveryScenario?
    static func install(_ value: DeliveryScenario) { lock.withLock { scenario = value } }
    static func configure(_ connection: AgentConnection) { lock.withLock { scenario?.connection = connection } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let state = Self.lock.withLock { Self.scenario! }
            let data = try state.reply(request)
            var status = 200
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let explicitStatus = obj["__status"] as? Int {
                status = explicitStatus
            }
            if state.missingRun && request.httpMethod == "GET" && request.url!.path.contains("/runs/") { status = 404 }
            if state.rejectsRecordingReference && request.httpMethod == "POST" { status = 409 }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
