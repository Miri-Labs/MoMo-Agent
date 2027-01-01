import XCTest
import SwiftUI
import UIKit
import WebKit
import MoMoAgentClient
import MoMoContracts
@testable import MoMoAgent

@MainActor
final class ChatRendererTests: XCTestCase {
    // MARK: - Helpers

    private func findSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let hit = root as? T { return hit }
        for child in root.subviews {
            if let found = findSubview(ofType: type, in: child) { return found }
        }
        return nil
    }

    private func allSubviews<T: UIView>(ofType type: T.Type, in root: UIView) -> [T] {
        var out: [T] = []
        if let hit = root as? T { out.append(hit) }
        for child in root.subviews { out.append(contentsOf: allSubviews(ofType: type, in: child)) }
        return out
    }

    private func makeWindow() throws -> (UIWindow, UIWindow?) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        return (window, previous)
    }

    private func userMsg(_ id: String, _ text: String, sentAt: Date? = nil) -> AgentChatMessage {
        AgentChatMessage(id: id, turnID: id, role: "user", blocks: [.init(id: "\(id):text", content: .text(text))], state: .complete, sentAt: sentAt)
    }

    private func assistantMsg(_ id: String, turnID: String? = nil, _ text: String, state: AgentMessageState = .complete, sentAt: Date? = nil) -> AgentChatMessage {
        AgentChatMessage(id: id, turnID: turnID ?? id, role: "assistant", blocks: [.init(id: "\(id):text", content: .text(text))], state: state, sentAt: sentAt)
    }

    // MARK: - Native UIKit Chat Architecture & Non-Zoomable Invariants

    func testNativeChatRendersWithoutWKWebViewAndLocksZoomAndFocus() async throws {
        let (window, previous) = try makeWindow()
        let snapshot = ChatRenderSnapshot(
            sessionID: UUID(),
            messages: [userMsg("u1", "你好 MoMo"), assistantMsg("a1", "你好！有什么可以帮你？")],
            busy: false, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: true
        )
        let composerScroll = ComposerScroll()
        let host = UIHostingController(rootView: ChatRendererView(snapshot: snapshot, composerScroll: composerScroll))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))

        let cv = try XCTUnwrap(findSubview(ofType: NativeChatCollectionView.self, in: host.view), "iOS chat must use NativeChatCollectionView")
        XCTAssertNil(findSubview(ofType: WKWebView.self, in: host.view), "iOS chat transcript must not instantiate WKWebView")
        XCTAssertEqual(cv.accessibilityIdentifier, "assistant.transcript")
        XCTAssertFalse(cv.canBecomeFirstResponder)
        XCTAssertEqual(cv.keyboardDismissMode, .none)
        XCTAssertFalse(cv.bouncesZoom)
        XCTAssertEqual(cv.minimumZoomScale, 1.0, accuracy: 0.001)
        XCTAssertEqual(cv.maximumZoomScale, 1.0, accuracy: 0.001)
        XCTAssertNotEqual(cv.pinchGestureRecognizer?.isEnabled, true)
        XCTAssertTrue(composerScroll.scrollView === cv)
        XCTAssertEqual(cv.numberOfItems(inSection: 0), 2)
    }

    // MARK: - NativeChatModel & Markdown Parity

    func testMuseSpineGroupingAndTimestampMarkers() {
        let baseDate = Date(timeIntervalSince1970: 1_796_965_800)
        let snapshot = ChatRenderSnapshot(
            sessionID: UUID(),
            messages: [
                userMsg("u1", "第一句", sentAt: baseDate),
                userMsg("u2", "第二句", sentAt: baseDate.addingTimeInterval(5)),
                assistantMsg("a1", turnID: "t1", "回复一", sentAt: baseDate.addingTimeInterval(10)),
                assistantMsg("a2", turnID: "t2", "回复二", sentAt: baseDate.addingTimeInterval(15)),
                assistantMsg("a3", turnID: "t3", "回复三", sentAt: baseDate.addingTimeInterval(20))
            ],
            busy: false, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: true
        )
        let items = NativeChatModel.buildItems(from: snapshot)
        let userRows = items.compactMap { if case .userTurn(let r) = $0 { return r }; return nil }
        let asstRows = items.compactMap { if case .assistantBubble(let r) = $0 { return r }; return nil }
        XCTAssertEqual(userRows.map(\.spinePosition), [.first, .last])
        XCTAssertEqual(userRows.map(\.continuesToNext), [true, false])
        XCTAssertEqual(asstRows.map(\.spinePosition), [.first, .middle, .last])
        XCTAssertEqual(asstRows.map(\.continuesToNext), [true, true, false])
        XCTAssertTrue(items.contains { if case .timestamp = $0 { return true }; return false })
    }

    func testWorkRefTightensTrailingGapAfterBubbleAttachmentAndChoiceCard() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("tasks.json")
        let connection = AgentConnection(
            workspaceID: UUID(),
            assistantID: UUID(),
            instanceID: UUID(),
            baseURL: URL(string: "https://workref-ui.invalid")!
        )
        let client = try AgentClient(baseURL: connection.baseURL, credential: "fixture", assistantID: connection.assistantID)
        let sessionID = "momo-main-" + connection.assistantID.uuidString.lowercased()
        let baseTs = 1_796_965_800.0

        let seedStore = try RemoteTaskStore(file: file, connection: connection, client: client)
        seedStore.background()
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        doc["conversation"] = [
            "conversation_id": "conv-workref-ui", "session_id": sessionID,
            "assistant_id": connection.assistantID.uuidString, "instance_id": connection.instanceID.uuidString,
            "capabilities": ["shared_conversation": true]
        ]
        let choiceMarkdown = """
        确认一下方案。

        ```momo-choices
        {"kind":"decision","title":"要继续吗？","reply":"继续"}
        ```
        """
        let workRefPayload: [String: Any] = ["id": "work-42", "title": "排查并解决截图问题", "step_count": 12]
        doc["messages"] = [
            ["id": "a-bubble", "seq": 1, "role": "assistant", "content": "纯文本回复", "created_at": baseTs, "run_id": "run-1", "work_ref": workRefPayload],
            ["id": "a-choice", "seq": 2, "role": "assistant", "content": choiceMarkdown, "created_at": baseTs + 10, "run_id": "run-2", "work_ref": workRefPayload]
        ]
        doc["messageCursor"] = 2
        try JSONSerialization.data(withJSONObject: doc).write(to: file)

        let store = try RemoteTaskStore(file: file, connection: connection, client: client)
        let items = NativeChatModel.buildItems(from: ChatRenderSnapshot(store: store))
        let bubbleRow = items.compactMap { if case .assistantBubble(let r) = $0, r.messageID == "a-bubble" { return r }; return nil }.first
        let choiceRow = items.compactMap { if case .choiceCard(let r) = $0, r.messageID == "a-choice" { return r }; return nil }.first
        let workRefCount = items.filter { if case .workRef = $0 { return true }; return false }.count
        XCTAssertEqual(workRefCount, 2)
        XCTAssertEqual(bubbleRow?.continuesToNext, true, "Bubble immediately preceding workRef should tighten bottom spacing")
        XCTAssertEqual(choiceRow?.continuesToNext, true, "ChoiceCard immediately preceding workRef should tighten bottom spacing")
    }

    func testQuoteReplyModelContextMenuBubblePillAndComposerBanner() async throws {
        // 1. Model & Snapshot propagation from RemoteTaskStore (including spine break on quoted user turn)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("tasks.json")
        let connection = AgentConnection(
            workspaceID: UUID(),
            assistantID: UUID(),
            instanceID: UUID(),
            baseURL: URL(string: "https://reply-ui.invalid")!
        )
        let client = try AgentClient(baseURL: connection.baseURL, credential: "fixture", assistantID: connection.assistantID)
        let sessionID = "momo-main-" + connection.assistantID.uuidString.lowercased()
        let baseTs = 1_796_965_800.0

        let seedStore = try RemoteTaskStore(file: file, connection: connection, client: client)
        seedStore.background()
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        doc["conversation"] = [
            "conversation_id": "conv-reply-ui", "session_id": sessionID,
            "assistant_id": connection.assistantID.uuidString, "instance_id": connection.instanceID.uuidString,
            "capabilities": [
                "shared_conversation": true, "server_owned_completion": true,
                "durable_steering": true, "independent_chat_while_waiting": true,
                "system_push": false, "conversation_events": true, "message_replies": true
            ]
        ]
        doc["messages"] = [
            ["id": "user-1", "seq": 1, "role": "user", "content": "明天评审定几点？", "created_at": baseTs, "run_id": "run-1"],
            ["id": "assistant-2", "seq": 2, "role": "assistant", "content": "下午 4 点日历正好空着。", "created_at": baseTs + 5, "run_id": "run-1"],
            ["id": "user-3", "seq": 3, "role": "user", "content": "先确认一下参会人", "created_at": baseTs + 10, "run_id": "run-2"],
            [
                "id": "user-4", "seq": 4, "role": "user", "content": "好，就定下午 4 点", "created_at": baseTs + 15, "run_id": "run-3",
                "reply_to": ["message_id": "assistant-2", "role": "assistant", "excerpt": "下午 4 点日历正好空着。"]
            ]
        ]
        doc["messageCursor"] = 4
        try JSONSerialization.data(withJSONObject: doc).write(to: file)

        let store = try RemoteTaskStore(file: file, connection: connection, client: client)
        let snapshot = ChatRenderSnapshot(store: store)
        let items = NativeChatModel.buildItems(from: snapshot)
        let userRows = items.compactMap { if case .userTurn(let r) = $0 { return r }; return nil }
        XCTAssertEqual(userRows.count, 3)
        // user-3 and user-4 are consecutive user messages, but user-4 has replyTo so spine must NOT merge them.
        XCTAssertEqual(userRows[1].spinePosition, .single)
        XCTAssertFalse(userRows[1].continuesToNext)
        XCTAssertEqual(userRows[2].spinePosition, .single)
        XCTAssertEqual(userRows[2].replyTo?.messageID, "assistant-2")
        XCTAssertEqual(userRows[2].replyTo?.excerpt, "下午 4 点日历正好空着。")

        // 2. Live UIKit rendering: ReplyQuoteBubbleButton visible on quoted message, MuseBubbleView context menu stages reply & defers focus
        let (window, previous) = try makeWindow()
        var stagedReplies: [(ChatReplyReference, Bool)] = []
        var focusRequests = 0
        let host = UIHostingController(rootView: ChatRendererView(
            snapshot: snapshot,
            onReplyToMessage: { ref, focus in stagedReplies.append((ref, focus)) },
            onRequestComposerFocus: { focusRequests += 1 }
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))

        let cv = try XCTUnwrap(findSubview(ofType: NativeChatCollectionView.self, in: host.view))
        let bubbles = allSubviews(ofType: MuseBubbleView.self, in: cv)
        let assistantBubble = try XCTUnwrap(bubbles.first(where: { $0.canonicalMessageID == "assistant-2" }))
        XCTAssertTrue(assistantBubble.canReply)

        // Inspect real UIMenu produced for assistant bubble: must include "回复" action
        let menu = try XCTUnwrap(assistantBubble.buildContextMenu(at: CGPoint(x: 12, y: 12)))
        let replyAction = try XCTUnwrap(
            menu.children.compactMap { $0 as? UIAction }.first(where: { $0.title == String(localized: "回复", bundle: AppLanguage.resourceBundle) }),
            "Assistant bubble context menu must include 回复 action"
        )
        replyAction.performWithSender(nil, target: nil)
        XCTAssertEqual(stagedReplies.count, 1)
        XCTAssertEqual(stagedReplies[0].0.messageID, "assistant-2")
        XCTAssertEqual(stagedReplies[0].0.role, .assistant)
        XCTAssertEqual(stagedReplies[0].1, false, "Menu selection must defer composer focus until menu finishes dismissing")
        XCTAssertEqual(focusRequests, 0)

        let dummyInteraction = UIContextMenuInteraction(delegate: assistantBubble)
        let dummyConfig = UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: nil)
        assistantBubble.contextMenuInteraction(dummyInteraction, willEndFor: dummyConfig, animator: nil)
        XCTAssertEqual(focusRequests, 1, "Dismissing context menu after Reply must request composer focus")

        // Streaming assistant bubble must NOT expose Reply action
        let streamingSnapshot = ChatRenderSnapshot(
            sessionID: UUID(),
            messages: [assistantMsg("a-stream", "正在输出中…", state: .streaming)],
            busy: true, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: false
        )
        host.rootView = ChatRendererView(snapshot: streamingSnapshot)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let streamingBubble = try XCTUnwrap(
            cv.visibleCells.compactMap { findSubview(ofType: MuseBubbleView.self, in: $0) }
                .first(where: { $0.canonicalMessageID == "a-stream" })
        )
        XCTAssertFalse(streamingBubble.canReply)
        let streamingMenu = try XCTUnwrap(streamingBubble.buildContextMenu(at: CGPoint(x: 12, y: 12)))
        XCTAssertNil(streamingMenu.children.compactMap { $0 as? UIAction }.first(where: { $0.title == String(localized: "回复", bundle: AppLanguage.resourceBundle) }))

        // Restore quoted snapshot and verify tucked quote pill is visible on quoted user cell
        host.rootView = ChatRendererView(snapshot: snapshot)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let quotePills = cv.visibleCells
            .flatMap { allSubviews(ofType: UIControl.self, in: $0) }
            .filter { $0.accessibilityIdentifier == "assistant.replyQuote" && !$0.isHidden }
        XCTAssertEqual(quotePills.count, 1, "Exactly one quoted user turn should display visible assistant.replyQuote pill")
        XCTAssertTrue(quotePills[0].isAccessibilityElement, "ReplyQuoteBubbleButton must be an accessible button element for VoiceOver")
        XCTAssertTrue(quotePills[0].accessibilityLabel?.contains("下午 4 点日历正好空着。") == true)
        // Tapping the quote pill triggers jump-to-quoted-message highlight smoothly
        quotePills[0].sendActions(for: .touchUpInside)

        // Verify prepareForReuse resets highlight transform/state cleanly
        if let cell = cv.visibleCells.compactMap({ $0 as? NativeBubbleCell }).first {
            cell.flashQuoteHighlight(reduceMotion: true)
            cell.prepareForReuse()
            if let b = findSubview(ofType: MuseBubbleView.self, in: cell) {
                XCTAssertEqual(b.transform, .identity)
                XCTAssertFalse(b.canReply)
            }
        }

        // Verify pure momo-choices message is NOT replyable
        let choicesOnlyMsg = assistantMsg(
            "a-choices",
            "```momo-choices\n{\"kind\":\"decision\",\"title\":\"仅选择卡\",\"reply\":\"推进\"}\n```"
        )
        let choicesSnap = ChatRenderSnapshot(
            sessionID: UUID(),
            messages: [choicesOnlyMsg],
            busy: false, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: false
        )
        XCTAssertFalse(choicesSnap.messages[0].canReply)

        // 3. Pure-UIKit NativeChatComposerBarView displays & dismisses reply preview without touching draft text
        let composerController = NativeComposerController()
        let composerBar = NativeChatComposerBarView(
            store: store,
            controller: composerController,
            onFallbackCommitText: { _ in },
            onSend: {}
        )
        let composerContainer = UIView(frame: CGRect(x: 0, y: 0, width: 353, height: 260))
        composerBar.translatesAutoresizingMaskIntoConstraints = false
        composerContainer.addSubview(composerBar)
        NSLayoutConstraint.activate([
            composerBar.leadingAnchor.constraint(equalTo: composerContainer.leadingAnchor),
            composerBar.trailingAnchor.constraint(equalTo: composerContainer.trailingAnchor),
            composerBar.bottomAnchor.constraint(equalTo: composerContainer.bottomAnchor),
        ])
        composerContainer.layoutIfNeeded()

        composerBar.textView.insertText("保留的草稿")
        let previewView = try XCTUnwrap(
            allSubviews(ofType: UIView.self, in: composerBar).first(where: { $0.accessibilityIdentifier == "assistant.reply.preview" })
        )
        XCTAssertTrue(previewView.isHidden)

        store.beginReply(to: ChatReplyReference(messageID: "assistant-2", role: "assistant", excerpt: "下午 4 点日历正好空着。"))
        try await Task.sleep(for: .milliseconds(50))
        composerContainer.layoutIfNeeded()
        XCTAssertFalse(previewView.isHidden, "Reply preview banner must appear when store.draftReplyTo is set")
        XCTAssertEqual(composerBar.textView.text, "保留的草稿", "Staging a reply must never disturb typed draft text")

        let cancelButton = try XCTUnwrap(
            allSubviews(ofType: UIButton.self, in: composerBar).first(where: { $0.accessibilityIdentifier == "assistant.reply.cancel" })
        )
        cancelButton.sendActions(for: .touchUpInside)
        try await Task.sleep(for: .milliseconds(50))
        composerContainer.layoutIfNeeded()
        XCTAssertNil(store.draftReplyTo)
        XCTAssertTrue(previewView.isHidden)
        XCTAssertEqual(composerBar.textView.text, "保留的草稿")
    }

    func testMuseFileTransferCardsIntegrateInto21And6SpineAndRenderWithoutWKWebView() async throws {
        // Build tiny valid PNG for photo & video poster
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 100))
        let photoPNG = renderer.pngData { ctx in
            UIColor(red: 0.14, green: 0.22, blue: 0.48, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 100))
        }
        let posterRenderer = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 100))
        let posterJPEG = posterRenderer.jpegData(withCompressionQuality: 0.8) { ctx in
            UIColor(red: 0.10, green: 0.14, blue: 0.30, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        }
        let htmlDoc = AgentAttachment(
            name: "你好，我是 MoMo.html",
            kind: .document,
            mediaType: "text/html",
            byteCount: 9_216,
            text: "<!doctype html><html><head><title>你好，我是 MoMo</title></head><body><h1>嗨，我是 MoMo</h1><p>随手做的轻交互卡片，支持多语言打招呼和 Canvas 小烟花。</p><button>换一种语言</button><button>放个小烟花</button></body></html>"
        )
        let photoAtt = AgentAttachment(
            name: "starry-night-cat.png",
            kind: .image,
            mediaType: "image/png",
            byteCount: photoPNG.count,
            data: photoPNG,
            preview: photoPNG
        )
        let videoAtt = AgentAttachment(
            name: "starry-night-cat.mp4",
            kind: .document,
            mediaType: "video/mp4",
            byteCount: 2_400_000,
            data: Data([0x00, 0x00, 0x00, 0x18]),
            preview: posterJPEG,
            durationSeconds: 8.0
        )
        let mdDoc = AgentAttachment(
            name: "文件传输 UI 升级备忘.md",
            kind: .document,
            mediaType: "text/markdown",
            byteCount: 14_336,
            text: "# 文件传输 UI 升级备忘\n聚焦 4 项核心改动：HTML 活窗首屏缩略、图片/MP4 零边框直出与 PR #439 21/6 脊柱融合。"
        )

        let msg1 = AgentChatMessage(
            id: "a-html", turnID: "t-html", role: "assistant",
            blocks: [
                .init(id: "a-html:text", content: .text("好嘞，给你做了一个小交互页～")),
                .init(id: "a-html:att", content: .attachment(htmlDoc))
            ],
            state: .complete
        )
        let msg2 = AgentChatMessage(
            id: "a-media", turnID: "t-media", role: "assistant",
            blocks: [
                .init(id: "a-media:text", content: .text("图片和视频都做好啦 🌙")),
                .init(id: "a-media:photo", content: .attachment(photoAtt)),
                .init(id: "a-media:video", content: .attachment(videoAtt)),
                .init(id: "a-media:md", content: .attachment(mdDoc))
            ],
            state: .complete
        )
        let snapshot = ChatRenderSnapshot(
            sessionID: UUID(),
            messages: [msg1, msg2],
            busy: false, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: true
        )
        let items = NativeChatModel.buildItems(from: snapshot)
        // Expected continuous assistant spine across both turns:
        // [bubble1(first), html(middle), bubble2(middle), photo(middle), video(middle), md(last)]
        let spinePositions: [NativeBubblePosition] = items.compactMap { item in
            switch item {
            case .assistantBubble(let r): return r.spinePosition
            case .assistantAttachment(let r): return r.spinePosition
            default: return nil
            }
        }
        XCTAssertEqual(spinePositions, [.first, .middle, .middle, .middle, .middle, .last])

        let attRows = items.compactMap { if case .assistantAttachment(let r) = $0 { return r }; return nil }
        XCTAssertEqual(attRows.map(\.item.cardKind), ["html", "image", "video", "markdown"])
        XCTAssertEqual(attRows[0].item.title, "你好，我是 MoMo")

        // Same-turnID segmented bubbles: earlier bubble's attachment must stay right after its bubble,
        // never hoisted below a later segmented bubble / trailing momo-choices card.
        let segAck = AgentChatMessage(
            id: "seg-ack", turnID: "same-run", role: "assistant",
            blocks: [.init(id: "seg-ack:t", content: .text("好嘞，这就给你做～"))],
            state: .complete
        )
        let segHtml = AgentChatMessage(
            id: "seg-0", turnID: "same-run", role: "assistant",
            blocks: [
                .init(id: "seg-0:t", content: .text("页面做好啦。")),
                .init(id: "seg-0:att", content: .attachment(htmlDoc))
            ],
            state: .complete
        )
        let segChoices = AgentChatMessage(
            id: "seg-1", turnID: "same-run", role: "assistant",
            blocks: [.init(id: "seg-1:t", content: .text("要顺手加地图跳转吗？\n\n```momo-choices\n{\"kind\":\"decision\",\"title\":\"加地图？\",\"reply\":\"加地图\"}\n```"))],
            state: .complete
        )
        let segItems = NativeChatModel.buildItems(from: ChatRenderSnapshot(
            sessionID: UUID(),
            messages: [segAck, segHtml, segChoices],
            busy: false, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: false
        ))
        let segKinds: [String] = segItems.map {
            switch $0 {
            case .assistantBubble: return "bubble"
            case .assistantAttachment: return "attachment"
            case .choiceCard: return "choice"
            default: return "other"
            }
        }
        XCTAssertEqual(segKinds, ["bubble", "bubble", "attachment", "bubble", "choice"])
        XCTAssertEqual(attRows[0].item.htmlPreview?.heading, "嗨，我是 MoMo")
        XCTAssertEqual(attRows[0].item.htmlPreview?.actions, ["换一种语言", "放个小烟花"])
        XCTAssertEqual(attRows[1].item.aspectRatio ?? 0, 0.8, accuracy: 0.02)
        XCTAssertEqual(attRows[2].item.duration, "0:08")
        XCTAssertEqual(attRows[2].item.aspectRatio ?? 0, 1.6, accuracy: 0.02)
        XCTAssertTrue(attRows[3].item.excerpt?.contains("聚焦 4 项核心改动") == true)

        // Live UIKit render check in both light and dark modes (zero WKWebView inside transcript)
        for dark in [false, true] {
            let (window, previous) = try makeWindow()
            let host = UIHostingController(
                rootView: ChatRendererView(snapshot: snapshot)
                    .environment(\.colorScheme, dark ? .dark : .light)
            )
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(80))

            let cv = try XCTUnwrap(findSubview(ofType: NativeChatCollectionView.self, in: host.view))
            XCTAssertNil(findSubview(ofType: WKWebView.self, in: host.view), "HTML live window card on iOS must stay native UIKit without WKWebView")
            XCTAssertEqual(cv.numberOfItems(inSection: 0), 6)
        }
    }

    func testMarkdownBlocksCodeTablesMathCitationsAndChoiceCards() {
        let sourceURL = "momoagent://source/11111111-1111-1111-1111-111111111111/22222222-2222-2222-2222-222222222222?version=1&generation=0"
        let md = """
        # 标题
        参考录音 \(sourceURL) 以及 `MEMORY.md`，行内公式 $E = mc^2$。

        ```swift
        let x = 42
        ```

        | 名称 | 数值 |
        | --- | --- |
        | A | 1 |

        $$\\alpha + \\beta = \\gamma$$

        ```momo-choices
        {"kind":"decision","id":"d1","title":"创建提醒","detail":"明天上午9点","reply":"确认创建提醒"}
        ```
        """
        let blocks = NativeChatMarkdown.blocks(for: md, streaming: false, dark: false, scale: 1.0)
        XCTAssertEqual(blocks.count, 5)
        if case .richText(let attr) = blocks[0] {
            XCTAssertTrue(attr.string.contains("查看录音"))
            XCTAssertTrue(attr.string.contains("MEMORY.md"))
            XCTAssertTrue(attr.string.contains("mc²"))
        } else { XCTFail("Expected leading richText block") }
        if case .codeBlock(let lang, let code) = blocks[1] {
            XCTAssertEqual(lang, "swift")
            XCTAssertEqual(code, "let x = 42")
        } else { XCTFail("Expected codeBlock") }
        if case .table(let headers, let rows) = blocks[2] {
            XCTAssertEqual(headers.count, 2)
            XCTAssertEqual(rows.count, 1)
        } else { XCTFail("Expected table") }
        if case .mathBlock(let math) = blocks[3] {
            XCTAssertTrue(math.contains("α") && math.contains("β") && math.contains("γ"))
        } else { XCTFail("Expected mathBlock") }
        if case .choiceCard(let spec, _) = blocks[4] {
            XCTAssertEqual(spec.mode, .binary)
            XCTAssertEqual(spec.cardID, "d1")
            XCTAssertEqual(spec.reply, "确认创建提醒")
        } else { XCTFail("Expected choiceCard") }

        // Streaming open fence must stay literal text instead of emitting broken card
        let openFence = "正在输出\n```momo-choices\n{\"kind\":\"decision\""
        let streamingBlocks = NativeChatMarkdown.blocks(for: openFence, streaming: true, dark: false, scale: 1.0)
        XCTAssertFalse(streamingBlocks.contains { if case .choiceCard = $0 { return true }; return false })
    }

    func testProcessGroupAndSystemActionCardParsing() {
        let actionID = UUID()
        let receipt = """
        {"actionID":"\(actionID.uuidString)","state":"succeeded","resource":{"kind":"alarm","fields":{"title":"起床","fireAt":"2026-12-23T07:30:00+08:00"}}}
        """
        let msg = AgentChatMessage(
            id: "a1", turnID: "t1", role: "assistant",
            blocks: [
                .init(id: "r1", content: .reasoning("思考如何设定闹钟", redacted: false)),
                .init(id: "t1", content: .tool(.init(id: "call-1", name: "mcp_momo_pim_schedule_alarm", input: "{\"title\":\"起床\"}", output: receipt, state: .succeeded))),
                .init(id: "txt1", content: .text("已为你定好明早 07:30 闹钟。"))
            ],
            state: .complete
        )
        let snapshot = ChatRenderSnapshot(
            sessionID: UUID(), messages: [msg],
            busy: false, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: true
        )
        let items = NativeChatModel.buildItems(from: snapshot)
        guard case .assistantProcess(let proc) = items.first else {
            return XCTFail("Expected assistantProcess row")
        }
        XCTAssertEqual(proc.steps.count, 2)
        XCTAssertEqual(proc.actionCards.count, 1)
        XCTAssertEqual(proc.actionCards[0].actionID, actionID)
        XCTAssertEqual(proc.actionCards[0].kind, "alarm")
        XCTAssertEqual(proc.actionCards[0].title, "起床")
        XCTAssertEqual(proc.actionCards[0].timeText, "07:30")
    }

    // MARK: - Scrolling, Jump Button, Pagination & Outbox Order

    func testChatEntryScrollJumpButtonAndRequestLatest() async throws {
        let (window, previous) = try makeWindow()
        let session = UUID()
        let composerScroll = ComposerScroll()
        let messages = (0..<35).map { idx in
            assistantMsg("m\(idx)", turnID: "t\(idx)", "第 \(idx) 条较长的对话内容，用于撑开原生集合视图滚动高度。")
        }
        var lastJump: ChatJumpButtonState = .hidden
        let snapshot = ChatRenderSnapshot(
            sessionID: session, messages: messages,
            busy: false, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: false
        )
        let host = UIHostingController(rootView: ChatRendererView(
            snapshot: snapshot, composerScroll: composerScroll, useNativeJumpButton: true,
            onJumpStateChange: { lastJump = $0 }
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        let cv = try XCTUnwrap(findSubview(ofType: NativeChatCollectionView.self, in: host.view))
        let maxY = max(-cv.adjustedContentInset.top, cv.contentSize.height + cv.adjustedContentInset.bottom - cv.bounds.height)
        XCTAssertGreaterThan(maxY, 200)
        XCTAssertEqual(cv.contentOffset.y, maxY, accuracy: 8, "Cold start must land at bottom")
        XCTAssertFalse(lastJump.visible)

        // Scroll up -> jump button appears
        cv.setContentOffset(CGPoint(x: 0, y: -cv.adjustedContentInset.top + 20), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        XCTAssertTrue(lastJump.visible, "Scrolling up far from bottom must show jump button")

        // Tap jump-to-bottom -> returns to bottom and hides jump button
        composerScroll.requestAnimatedJumpToBottom()
        try await Task.sleep(for: .milliseconds(350))
        let settledMaxY = max(-cv.adjustedContentInset.top, cv.contentSize.height + cv.adjustedContentInset.bottom - cv.bounds.height)
        XCTAssertEqual(cv.contentOffset.y, settledMaxY, accuracy: 12)
        XCTAssertFalse(lastJump.visible)
    }

    func testSingleShortMessageWithPhoneHeaderViewportRendersBelowHeader() async throws {
        guard #available(iOS 26, *) else { return }
        let (window, previous) = try makeWindow()
        let snapshot = ChatRenderSnapshot(
            sessionID: UUID(),
            messages: [assistantMsg("m1", "简短单条消息")],
            busy: false, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: false
        )
        var measuredInset: CGFloat = 0
        let host = UIHostingController(rootView: PhoneHeaderViewport { inset in
            ChatRendererView(snapshot: snapshot, headerInset: inset)
                .onChange(of: inset, initial: true) { _, val in measuredInset = val }
        }.phoneScrollHeader { Color.clear.frame(height: 140) })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        let cv = try XCTUnwrap(findSubview(ofType: NativeChatCollectionView.self, in: host.view))
        XCTAssertGreaterThanOrEqual(measuredInset, 98)
        let firstCell = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: 0, section: 0)))
        let frameInWindow = firstCell.convert(firstCell.bounds, to: window)
        XCTAssertGreaterThanOrEqual(frameInWindow.minY, measuredInset, "First short message must start cleanly below header")
    }

    func testPaginatedChatPrependPreservesAnchorWithoutScrollJump() async throws {
        let (window, previous) = try makeWindow()
        let session = UUID()
        let tailMessages = (91...140).map { idx in userMsg("pm-\(idx)", "分页消息 \(idx)") }
        var loadOlderCalls = 0
        func makeView(messages: [AgentChatMessage], hasOlder: Bool) -> ChatRendererView {
            var snap = ChatRenderSnapshot(
                sessionID: session, messages: messages,
                busy: false, stopped: false, readingPosition: nil, contextState: .idle, canRegenerate: false
            )
            snap.hasOlderMessages = hasOlder
            return ChatRendererView(snapshot: snap, onLoadOlder: { loadOlderCalls += 1 })
        }

        let host = UIHostingController(rootView: makeView(messages: tailMessages, hasOlder: true))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        let cv = try XCTUnwrap(findSubview(ofType: NativeChatCollectionView.self, in: host.view))
        // Scroll near top to trigger debounced loadOlder
        cv.setContentOffset(CGPoint(x: 0, y: -cv.adjustedContentInset.top + 20), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        for _ in 0..<25 where loadOlderCalls == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(loadOlderCalls, 1, "Scrolling near top when hasOlderMessages=true must request older page")

        // Record visual top of pm-91 before prepending pm-41..pm-90
        cv.layoutIfNeeded()
        let anchorIndexBefore = 1 // item 0 is __history_loader__, item 1 is user:pm-91
        let anchorTopBefore = try XCTUnwrap(cv.layoutAttributesForItem(at: IndexPath(item: anchorIndexBefore, section: 0))).frame.minY - cv.contentOffset.y

        let olderMessages = (41...90).map { idx in userMsg("pm-\(idx)", "更早消息 \(idx)") }
        host.rootView = makeView(messages: olderMessages + tailMessages, hasOlder: true)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))

        let anchorIndexAfter = 1 + olderMessages.count
        let anchorTopAfter = try XCTUnwrap(cv.layoutAttributesForItem(at: IndexPath(item: anchorIndexAfter, section: 0))).frame.minY - cv.contentOffset.y
        XCTAssertEqual(anchorTopAfter, anchorTopBefore, accuracy: 8.0, "Prepending older messages must keep anchor visually stationary")
    }

    func testFailedOutboxMessageStaysAtOriginalPositionInsteadOfBottomWhenNewerMessagesArrive() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("tasks.json")
        let connection = AgentConnection(workspaceID: UUID(), assistantID: UUID(), instanceID: UUID(),
                                         baseURL: URL(string: "https://unsent.invalid")!)
        let client = try AgentClient(baseURL: connection.baseURL, credential: "fixture", assistantID: connection.assistantID)
        let sessionID = "momo-main-" + connection.assistantID.uuidString.lowercased()
        let t0 = Date(timeIntervalSince1970: 1_796_965_800)
        var clock = t0.addingTimeInterval(360)

        let seedStore = try RemoteTaskStore(file: file, connection: connection, client: client, now: { clock })
        seedStore.background()
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        doc["conversation"] = [
            "conversation_id": "conv-order", "session_id": sessionID,
            "assistant_id": connection.assistantID.uuidString, "instance_id": connection.instanceID.uuidString,
            "capabilities": [
                "shared_conversation": true, "server_owned_completion": true,
                "durable_steering": true, "independent_chat_while_waiting": true,
                "system_push": false, "conversation_events": true
            ]
        ]
        let baseMessages: [[String: Any]] = [
            ["id": "msg-1", "seq": 1, "role": "user", "content": "帮我加一条待办", "created_at": t0.timeIntervalSince1970, "run_id": "run-1"],
            ["id": "msg-2", "seq": 2, "role": "assistant", "content": "已在今日工作待办新增事项", "created_at": t0.addingTimeInterval(5).timeIntervalSince1970, "run_id": "run-1"]
        ]
        doc["messages"] = baseMessages
        doc["messageCursor"] = 2
        try JSONSerialization.data(withJSONObject: doc).write(to: file)

        let store = try RemoteTaskStore(file: file, connection: connection, client: client, now: { clock })
        store.setDraft("帮我推进这项待办：这个是问 qiangqi 你写错了")
        let failedID = try store.enqueue()
        clock = t0.addingTimeInterval(390)
        store.setDraft("这个是 qiangqi 不是晨熙")
        let newerID = try store.enqueue()
        store.background()

        var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var tasks = try XCTUnwrap(journal["tasks"] as? [[String: Any]])
        tasks[0]["lastError"] = "引用的录音稿已变化"
        tasks[0]["retryableDeliveryError"] = false
        tasks[0]["needsReview"] = true
        tasks[1]["run"] = ["run_id": "run-newer", "session_id": sessionID, "status": "running", "execution_generation": 1]
        journal["tasks"] = tasks
        let msg3: [String: Any] = [
            "id": "msg-3", "seq": 3, "role": "user", "content": "这个是 qiangqi 不是晨熙",
            "created_at": t0.addingTimeInterval(390).timeIntervalSince1970,
            "run_id": "run-newer", "operation_id": newerID.uuidString
        ]
        journal["messages"] = baseMessages + [msg3]
        journal["messageCursor"] = 3
        try JSONSerialization.data(withJSONObject: journal).write(to: file)

        let waitingStore = try RemoteTaskStore(file: file, connection: connection, client: client, now: { clock })
        let waitingSnapshot = ChatRenderSnapshot(store: waitingStore)
        XCTAssertEqual(waitingSnapshot.messages.map(\.id), ["msg-1", "msg-2", failedID.uuidString + ":user", newerID.uuidString + ":user"])
        XCTAssertEqual(waitingSnapshot.deliveryReceiptMessageID, newerID.uuidString + ":user")
        XCTAssertEqual(waitingSnapshot.waitingForReply, true)

        let waitingItems = NativeChatModel.buildItems(from: waitingSnapshot)
        let userRows = waitingItems.compactMap { if case .userTurn(let r) = $0 { return r }; return nil }
        XCTAssertEqual(userRows.map(\.messageID), ["msg-1", failedID.uuidString + ":user", newerID.uuidString + ":user"])
        XCTAssertEqual(userRows[1].delivery, "failed")
        XCTAssertFalse(userRows[1].showReceipt)
        XCTAssertTrue(userRows[2].showReceipt)
        XCTAssertTrue(waitingItems.contains { if case .typing(let t) = $0 { return t.waiting }; return false })
    }

    // MARK: - PhoneHeaderViewport Invariants

    func testPhoneHeaderViewportDoesNotExposeInitialZeroInset() async throws {
        guard #available(iOS 26, *) else { return }
        @MainActor final class Recorder { var values: [CGFloat] = [] }
        let recorder = Recorder()
        let (window, previous) = try makeWindow()
        let host = UIHostingController(rootView: PhoneHeaderViewport { inset in
            Color.clear.onChange(of: inset, initial: true) { _, value in recorder.values.append(value) }
        }.phoneScrollHeader { Color.clear.frame(height: 180) })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        let deadline = ContinuousClock.now + .seconds(2)
        while (recorder.values.last ?? 0) < 180 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(recorder.values.isEmpty)
        XCTAssertTrue(recorder.values.allSatisfy { $0 >= 98 })
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(recorder.values.last), 180)
    }

    func testPhoneHeaderViewportReportsZeroForZeroOverlap() async throws {
        guard #available(iOS 26, *) else { return }
        @MainActor final class Recorder { var values: [CGFloat] = [] }
        let recorder = Recorder()
        let (window, previous) = try makeWindow()
        let host = UIHostingController(rootView: PhoneHeaderViewport { inset in
            Color.clear.onChange(of: inset, initial: true) { _, value in recorder.values.append(value) }
        }.ignoresSafeArea(.container, edges: .top))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        let deadline = ContinuousClock.now + .seconds(2)
        while (recorder.values.last ?? 160) > 0.5 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try XCTUnwrap(recorder.values.last), 0, accuracy: 0.5)
    }

    // MARK: - Home Avatar WebView Tests (PersonalAgentBrand)

    func testHomeAvatarHasAVisibleViewportAndDrawsItsOriginalShape() async throws {
        let (window, previous) = try makeWindow()
        window.frame = CGRect(x: 0, y: 0, width: 240, height: 240)
        let host = UIHostingController(rootView: PersonalAgentSlot(size: 84, active: false)
            .frame(width: 240, height: 240).environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.rootView = PersonalAgentSlot(size: 84, active: true)
            .frame(width: 240, height: 240).environment(\.scenePhase, .active)
        host.view.layoutIfNeeded()
        var surface: WKWebView?
        for _ in 0..<100 {
            surface = findSubview(ofType: WKWebView.self, in: host.view)
            if let web = surface,
               (try? await web.evaluateJavaScript("Boolean(window.agentAvatar)")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let web = try XCTUnwrap(surface)
        let placement = web.convert(web.bounds, to: window)
        XCTAssertEqual(placement.midX, 120, accuracy: 2)
        XCTAssertEqual(placement.midY, host.view.safeAreaLayoutGuide.layoutFrame.midY, accuracy: 3)
        let drawsShape = try await web.evaluateJavaScript("Boolean(window.agentAvatar) && document.querySelectorAll('svg path').length > 2")
        XCTAssertTrue(drawsShape as? Bool == true)
    }

    func testAllMoMoExpressionsCrossTheNativeBridgeWithoutRecreatingTheActor() async throws {
        let (window, previous) = try makeWindow()
        window.frame = CGRect(x: 0, y: 0, width: 240, height: 240)
        func content(_ expression: PersonalAgentExpression, dark: Bool = false) -> some View {
            PersonalAgentActor(size: 84, active: false, greeting: 0, expression: expression)
                .frame(width: 240, height: 240).environment(\.colorScheme, dark ? .dark : .light)
        }
        let host = UIHostingController(rootView: content(.present))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        let web = try XCTUnwrap(findSubview(ofType: WKWebView.self, in: host.view))
        var shapes = Set<String>()
        for expression in PersonalAgentExpression.allCases {
            host.rootView = content(expression)
            host.view.layoutIfNeeded()
            var applied = false
            for _ in 0..<100 {
                applied = (try? await web.evaluateJavaScript("document.querySelector('#agent').dataset.avatarExpression")) as? String == expression.rawValue
                if applied { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(applied)
            XCTAssertTrue(findSubview(ofType: WKWebView.self, in: host.view) === web)
            let shape = try await web.evaluateJavaScript("Array.from(document.querySelectorAll('.avatar-eyes path'), eye => eye.getAttribute('d')).join('|')")
            shapes.insert(try XCTUnwrap(shape as? String))
        }
        XCTAssertEqual(shapes.count, 9)
    }

    func testPresentedWorkDetailReusesCachedSummaryAndLoadStateTransitions() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("tasks.json")
        let connection = AgentConnection(
            workspaceID: UUID(),
            assistantID: UUID(),
            instanceID: UUID(),
            baseURL: URL(string: "https://workref-cache.invalid")!
        )
        let client = try AgentClient(baseURL: connection.baseURL, credential: "fixture", assistantID: connection.assistantID)
        let sessionID = "momo-main-" + connection.assistantID.uuidString.lowercased()

        let seedStore = try RemoteTaskStore(file: file, connection: connection, client: client)
        seedStore.background()
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        doc["conversation"] = [
            "conversation_id": "conv-workref-cache", "session_id": sessionID,
            "assistant_id": connection.assistantID.uuidString, "instance_id": connection.instanceID.uuidString,
            "capabilities": ["shared_conversation": true]
        ]
        doc["messages"] = [[
            "id": "asst-workref-1", "seq": 1, "role": "assistant",
            "content": "四处根因已经查清楚啦。", "created_at": 1_796_965_800.0,
            "work_ref": [
                "id": "superagent:agy-chat-2050e75cb5",
                "ticket_id": "agy-chat-2050e75cb5",
                "title": "核查 HTML 附件漏显并补发任务详情页最新交互预览",
                "status": "completed",
                "step_count": 28
            ]
        ]]
        doc["workOverview"] = [
            "attention": [],
            "active": [],
            "recent": [[
                "id": "superagent:agy-chat-2050e75cb5",
                "state": "completed",
                "report_state": "reported",
                "title": "核查 HTML 附件漏显并补发任务详情页最新交互预览",
                "summary": "已补发单文件交互预览并核对全部附件。"
            ]],
            "skipped": []
        ]
        try JSONSerialization.data(withJSONObject: doc).write(to: file)

        let store = try RemoteTaskStore(file: file, connection: connection, client: client)
        defer { store.background() }

        let presented = PresentedWorkDetail.resolve("superagent:agy-chat-2050e75cb5", in: store)
        XCTAssertEqual(presented.id, "superagent:agy-chat-2050e75cb5")
        XCTAssertEqual(presented.work.summary, "已补发单文件交互预览并核对全部附件。")
        XCTAssertFalse(presented.work.isPending)

        // Calm user-facing error mapping for auth-expired, transport-cancelled, timeout, 404, 408, 503, and decode errors.
        XCTAssertEqual(
            AgentTaskDetailView.loadFailureMessage(for: URLError(.userAuthenticationRequired), connectionState: .authenticationRequired),
            String(localized: "配对已失效，请重新连接")
        )
        XCTAssertEqual(
            AgentTaskDetailView.loadFailureMessage(for: CancellationError(), connectionState: .retrying),
            String(localized: "暂时无法连接 Mac，请稍后重试")
        )
        XCTAssertEqual(
            AgentTaskDetailView.loadFailureMessage(for: URLError(.cancelled), connectionState: .ready),
            String(localized: "暂时无法连接 Mac，请稍后重试")
        )
        XCTAssertEqual(
            AgentTaskDetailView.loadFailureMessage(for: URLError(.timedOut), connectionState: .ready),
            String(localized: "暂时无法连接 Mac，请稍后重试")
        )
        XCTAssertEqual(
            AgentTaskDetailView.loadFailureMessage(for: AgentClientError.http(status: 404, code: nil, message: nil, retryAfter: nil), connectionState: .ready),
            String(localized: "这条任务已不存在")
        )
        XCTAssertEqual(
            AgentTaskDetailView.loadFailureMessage(for: AgentClientError.http(status: 408, code: nil, message: nil, retryAfter: nil), connectionState: .ready),
            String(localized: "请求超时，请稍后重试")
        )
        XCTAssertEqual(
            AgentTaskDetailView.loadFailureMessage(for: AgentClientError.http(status: 503, code: nil, message: nil, retryAfter: nil), connectionState: .ready),
            String(localized: "Mac 服务暂时繁忙，请稍后重试")
        )
        XCTAssertEqual(
            AgentTaskDetailView.loadFailureMessage(for: AgentClientError.invalidResponse, connectionState: .ready),
            String(localized: "暂时无法加载对话，请稍后重试")
        )
    }
}
