import SwiftUI
import UIKit
import WebKit
import Security
import Network
import XCTest
import MoMoAgentClient
import MoMoArchive
import MoMoContracts
import MoMoLink
@testable import MoMoAgent

@MainActor
final class ChatVoiceInputTests: XCTestCase {
    func testRecognitionTimeoutRestoresComposerAndIgnoresLateResult() async throws {
        let gate = VoiceRecognitionGate()
        let voice = ChatVoiceInput(permission: { true }, makeRecording: { VoiceCaptureFake() },
                                   recognitionTimeout: .milliseconds(50))
        var draft = "原有草稿"
        voice.start(recognize: { _ in await gate.wait() }, stopPlayback: {}) { draft += $0 }
        try await eventually { voice.phase == .recording }
        voice.finish()
        try await eventually { await gate.waiting }
        try await eventually { !voice.isActive }
        XCTAssertEqual(voice.failure, ChatVoiceFailure.timedOut.localizedDescription)
        XCTAssertEqual(draft, "原有草稿")
        await gate.release()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(draft, "原有草稿")
        voice.start(recognize: { _ in "补充" }, stopPlayback: {}) { draft += $0 }
        try await eventually { voice.phase == .recording }
        voice.finish()
        try await eventually { !voice.isActive }
        XCTAssertEqual(draft, "原有草稿补充")
        XCTAssertNil(voice.failure)
    }

    func testFinishKeepsCaptureUntilReadAndCompletesOnlyOnce() async throws {
        let capture = VoiceCaptureFake()
        let voice = ChatVoiceInput(permission: { true }, makeRecording: { capture })
        var results: [String] = []
        voice.start(recognize: { _ in "测试文字" }, stopPlayback: {}) { results.append($0) }
        try await eventually { voice.phase == .recording }
        voice.finish()
        voice.finish()
        try await eventually { !voice.isActive }
        XCTAssertEqual(results, ["测试文字"])
        let finished = await capture.finished, cancelled = await capture.cancelled
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(cancelled, 0, "The cancelled metering task must not stop a capture handed to transcription.")
    }

    func testCancelledRecognitionCannotWriteIntoAnotherConversation() async throws {
        let capture = VoiceCaptureFake(), gate = VoiceRecognitionGate()
        let voice = ChatVoiceInput(permission: { true }, makeRecording: { capture })
        var results: [String] = []
        voice.start(recognize: { _ in await gate.wait() }, stopPlayback: {}) { results.append($0) }
        try await eventually { voice.phase == .recording }
        voice.finish()
        try await eventually { await gate.waiting }
        voice.cancel()
        await gate.release()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(results.isEmpty)
        XCTAssertFalse(voice.isActive)
    }

    func testPermissionDenialDoesNotOpenMicrophoneOrReplaceDraft() async throws {
        let capture = VoiceCaptureFake()
        let voice = ChatVoiceInput(permission: { false }, makeRecording: { capture })
        var draft = "原有草稿"
        voice.start(recognize: { _ in "不应识别" }, stopPlayback: {}) { draft += $0 }
        try await eventually { !voice.isActive }
        XCTAssertTrue(voice.permissionDenied)
        XCTAssertNotNil(voice.failure)
        let started = await capture.started
        XCTAssertEqual(started, 0)
        XCTAssertEqual(draft, "原有草稿")
    }

    func testLatePermissionGrantAfterCancellationDoesNotStartCapture() async throws {
        let capture = VoiceCaptureFake(), gate = VoiceRecognitionGate()
        let voice = ChatVoiceInput(permission: { _ = await gate.wait(); return true }, makeRecording: { capture })
        voice.start(recognize: { _ in "不应识别" }, stopPlayback: {}) { _ in XCTFail("Cancelled input completed.") }
        try await eventually { await gate.waiting }
        voice.cancel()
        await gate.release()
        try await Task.sleep(for: .milliseconds(30))
        let started = await capture.started
        XCTAssertEqual(started, 0)
        XCTAssertFalse(voice.isActive)
    }

    func testNoSpeechPreservesDraftAndAllowsRetry() async throws {
        let voice = ChatVoiceInput(permission: { true }, makeRecording: { VoiceCaptureFake() })
        var draft = "原有草稿"
        voice.start(recognize: { _ in "" }, stopPlayback: {}) { draft += $0 }
        try await eventually { voice.phase == .recording }
        voice.finish()
        try await eventually { !voice.isActive }
        XCTAssertEqual(draft, "原有草稿")
        XCTAssertNotNil(voice.failure)
        voice.start(recognize: { _ in "补充" }, stopPlayback: {}) { draft += $0 }
        try await eventually { voice.phase == .recording }
        XCTAssertNil(voice.failure)
        voice.finish()
        try await eventually { !voice.isActive }
        XCTAssertEqual(draft, "原有草稿补充")
    }

    func testNativeComposerLaysOutMarkedTextAndShrinksAfterCommit() {
        let view = ComposerUITextView(frame: CGRect(x: 0, y: 0, width: 180, height: 44), textContainer: nil)
        var commits: [String] = []
        var contentChanges: [Bool] = []
        let coordinator = NativeComposerTextView.Coordinator(
            onCommitText: { commits.append($0) },
            onHasTextChange: { contentChanges.append($0) },
            onFocusChange: { _ in }
        )
        view.delegate = coordinator
        let marked = String(repeating: "nihao", count: 30)
        view.setMarkedText(marked, selectedRange: NSRange(location: marked.utf16.count, length: 0))
        view.layoutIfNeeded()
        XCTAssertTrue(commits.isEmpty)
        XCTAssertEqual(contentChanges, [true])
        XCTAssertGreaterThan(view.lastReportedHeight, view.minBoxHeight)
        XCTAssertGreaterThan(view.contentSize.height, view.lastReportedHeight)

        view.frame.size.height = view.lastReportedHeight
        view.insertText("你好")
        view.layoutIfNeeded()
        XCTAssertEqual(commits.last, "你好")
        XCTAssertLessThanOrEqual(view.contentSize.height, view.lastReportedHeight)
        XCTAssertEqual(view.lastReportedHeight, view.minBoxHeight, accuracy: 1)
        withExtendedLifetime(coordinator) {}
    }

    func testStoreBackedComposerRestoresDraftWithoutLiveBinding() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let connection = AgentConnection(workspaceID: UUID(), assistantID: UUID(), instanceID: UUID(),
                                         baseURL: URL(string: "https://unsent.invalid")!)
        let client = try AgentClient(baseURL: connection.baseURL, credential: "fixture", assistantID: connection.assistantID)
        let store = try RemoteTaskStore(file: folder.appendingPathComponent("tasks.json"), connection: connection, client: client)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        func mount() throws -> ComposerUITextView {
            let host = UIHostingController(rootView: ClientComposer(text: .constant(""), store: store, send: {}))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            return try XCTUnwrap(findSubview(ofType: ComposerUITextView.self, in: host.view))
        }

        let revision = store.draftExternalRevision
        try mount().insertText("你好")
        XCTAssertEqual(store.draft, "你好")
        let restored = try mount()
        XCTAssertEqual(restored.text, "你好")
        restored.selectedRange = NSRange(location: restored.textStorage.length, length: 0)
        restored.insertText("世界")
        XCTAssertEqual(store.draft, "你好世界")
        XCTAssertEqual(store.draftExternalRevision, revision)
        store.flushDraft()
    }

    func testNativeComposerWrapsLongDispatchedTodoWithinScreenWidth() async throws {
        let longTodoPrompt = "帮我推进「把晓敏反馈的案例纳入 Benchmark」（从飞书原对话找回案例详情、补齐边界用例并与最新评测基线对齐）"
        let textView = ComposerUITextView()
        textView.text = longTodoPrompt
        XCTAssertEqual(
            textView.intrinsicContentSize.width,
            UIView.noIntrinsicMetric,
            "ComposerUITextView must never advertise unwrapped single-line text width"
        )
        XCTAssertEqual(textView.contentCompressionResistancePriority(for: .horizontal), .defaultLow)

        let screenWidth: CGFloat = 393
        let host = UIHostingController(
            rootView: StatefulComposerProbe(initialText: longTodoPrompt)
                .padding(.horizontal, 16)
                .frame(width: screenWidth)
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: screenWidth, height: 852))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.view.layoutIfNeeded()

        let fitting = host.sizeThatFits(in: CGSize(width: screenWidth, height: UIView.layoutFittingCompressedSize.height))
        XCTAssertLessThanOrEqual(fitting.width, screenWidth + 0.5, "Long dispatched Today draft must never blow out composer width past screen bounds")

        let embedded = findSubview(ofType: ComposerUITextView.self, in: host.view)
        let composerView = try XCTUnwrap(embedded)
        XCTAssertGreaterThan(composerView.bounds.width, 100)
        XCTAssertLessThan(composerView.bounds.width, screenWidth - 80, "TextView must leave room for surrounding composer controls inside screen width")
        // Verify direct height calculation AND SwiftUI state propagation after main RunLoop tick.
        let expectedWrappedHeight = composerView.fittedBoxHeight(forWidth: composerView.bounds.width)
        XCTAssertGreaterThan(expectedWrappedHeight, 50, "fittedBoxHeight for long Chinese draft at width \(composerView.bounds.width) must exceed single-line height")
        try await Task.sleep(for: .milliseconds(150))
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertGreaterThan(
            composerView.bounds.height,
            50,
            "Long dispatched Today draft must wrap vertically into multiple lines (bounds=\(composerView.bounds), lastReported=\(composerView.lastReportedHeight), expected=\(expectedWrappedHeight))"
        )
        XCTAssertEqual(composerView.contentOffset.x, 0, accuracy: 0.5)
    }

    private func findSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = findSubview(ofType: type, in: child) { return found }
        }
        return nil
    }

    private func eventually(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Voice input state did not settle.")
    }
}

private actor VoiceCaptureFake: ChatVoiceRecording {
    let samples: [Float]
    var started = 0, finished = 0, cancelled = 0
    init(samples: [Float] = [0.1]) { self.samples = samples }
    func start() { started += 1 }
    func meter() -> ChatVoiceMeter { .init(level: 0.3, seconds: 1, recording: true) }
    func finish() throws -> [Float] {
        guard cancelled == 0 else { throw ChatVoiceFailure.interrupted }
        finished += 1
        return samples
    }
    func cancel() { cancelled += 1 }
}

private actor VoiceRecognitionGate {
    private var continuation: CheckedContinuation<String, Never>?
    var waiting: Bool { continuation != nil }
    func wait() async -> String { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(returning: "旧会话文字"); continuation = nil }
}

private struct StatefulComposerProbe: View {
    @State private var text: String
    init(initialText: String) {
        _text = State(initialValue: initialText)
    }
    var body: some View {
        ClientComposer(
            text: $text,
            inputID: "probe.composer.input",
            prompt: "发消息给 MoMo",
            send: {}
        )
    }
}

private final class ReproHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue: DispatchQueue
    private let lock = NSLock()
    let port: UInt16
    var workspaceID = UUID()
    var assistantID = UUID()
    var instanceID = UUID()
    var messagesPayload: [[String: Any]] = []
    private var holdNextCapabilitiesFlag = false
    private var pendingCapabilities: [(@Sendable () -> Void)] = []
    private var activeConnections: [NWConnection] = []
    private var _requestedPaths: [String] = []
    var requestedPaths: [String] { lock.withLock { _requestedPaths } }

    init() async throws {
        let queue = DispatchQueue(label: "repro.http.server")
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        final class ServerBox: @unchecked Sendable {
            let lock = NSLock()
            var server: ReproHTTPServer?
        }
        let box = ServerBox()
        let readyPort = try await Self.startListener(listener, queue: queue) { conn in
            if let server = box.lock.withLock({ box.server }) {
                server.handle(conn)
            } else {
                conn.cancel()
            }
        }
        self.queue = queue
        self.listener = listener
        self.port = readyPort
        box.lock.withLock { box.server = self }
    }

    private static func startListener(
        _ listener: NWListener,
        queue: DispatchQueue,
        onConnection: @escaping @Sendable (NWConnection) -> Void
    ) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { cont in
            final class Gate: @unchecked Sendable {
                let lock = NSLock()
                var done = false
            }
            let gate = Gate()
            listener.newConnectionHandler = onConnection
            listener.stateUpdateHandler = { state in
                gate.lock.lock()
                defer { gate.lock.unlock() }
                guard !gate.done else { return }
                switch state {
                case .ready:
                    gate.done = true
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let err):
                    gate.done = true
                    cont.resume(throwing: err)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func setHoldNextCapabilities(_ hold: Bool) {
        lock.withLock { holdNextCapabilitiesFlag = hold }
    }

    func releaseHeldCapabilities() {
        let waiters = lock.withLock { () -> [(@Sendable () -> Void)] in
            holdNextCapabilitiesFlag = false
            let copy = pendingCapabilities
            pendingCapabilities.removeAll()
            return copy
        }
        for w in waiters { w() }
    }

    func stop() {
        releaseHeldCapabilities()
        listener.cancel()
        let conns = lock.withLock { () -> [NWConnection] in
            let copy = activeConnections
            activeConnections.removeAll()
            return copy
        }
        for c in conns { c.cancel() }
    }

    private func handle(_ conn: NWConnection) {
        lock.withLock { activeConnections.append(conn) }
        conn.start(queue: queue)
        receiveLoop(conn, buffer: Data())
    }

    private func receiveLoop(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            while let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buf[..<range.lowerBound]
                let headerStr = String(decoding: headerData, as: UTF8.self)
                let lines = headerStr.components(separatedBy: "\r\n")
                let firstLine = lines.first ?? ""
                let parts = firstLine.split(separator: " ")
                let pathWithQuery = parts.count >= 2 ? String(parts[1]) : "/"
                let path = pathWithQuery.split(separator: "?").first.map(String.init) ?? "/"
                let contentLength = lines.dropFirst().compactMap { line -> Int? in
                    let kv = line.split(separator: ":", maxSplits: 1)
                    guard kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" else { return nil }
                    return Int(kv[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
                let bodyStart = range.upperBound
                let neededEnd = bodyStart + contentLength
                guard buf.count >= neededEnd else { break }
                buf.removeSubrange(..<neededEnd)
                self.route(path: path, on: conn)
                if path.hasSuffix("/events") { return }
            }
            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.receiveLoop(conn, buffer: buf)
        }
    }

    private func route(path: String, on conn: NWConnection) {
        lock.withLock { _requestedPaths.append(path) }
        if lock.withLock({ holdNextCapabilitiesFlag }),
           path == "/v1/capabilities"
            || path == "/transport/v1/config"
            || path.hasPrefix("/context/v1/")
            || path.hasPrefix("/momo/v1/") {
            let respond: @Sendable () -> Void = { [weak self] in
                self?.sendJSON(on: conn, status: 503, object: ["error": "held"])
            }
            lock.withLock { pendingCapabilities.append(respond) }
            return
        }
        if path == "/v1/capabilities" {
            sendJSON(on: conn, status: 200, object: [
                "features": [
                    "run_submission": true,
                    "runs_idempotency": ["supported": true, "durable": true, "retention_seconds": 86400]
                ]
            ])
            return
        }
        if path == "/transport/v1/config" {
            sendJSON(on: conn, status: 200, object: ["enabled": false])
            return
        }
        if path == "/context/v1/status" {
            let ws = lock.withLock { workspaceID.uuidString }
            sendJSON(on: conn, status: 200, object: [
                "workspace_id": ws,
                "source_sync": true,
                "memory_writer": "SuperAgent",
                "memory_pending": 0,
                "memory_needs_review": 0
            ])
            return
        }
        if path == "/momo/v1/conversation" {
            let (aid, iid) = lock.withLock { (assistantID.uuidString, instanceID.uuidString) }
            sendJSON(on: conn, status: 200, object: [
                "conversation_id": "conv-repro",
                "session_id": "momo-main-" + aid.lowercased(),
                "assistant_id": aid,
                "instance_id": iid,
                "capabilities": [
                    "shared_conversation": true,
                    "server_owned_completion": true,
                    "durable_steering": true,
                    "independent_chat_while_waiting": true,
                    "system_push": false,
                    "conversation_events": true,
                    "message_idempotency": ["supported": true, "durable": true, "retention_seconds": 86400]
                ]
            ])
            return
        }
        if path == "/momo/v1/conversation/snapshot" {
            let msgs = lock.withLock { messagesPayload }
            sendJSON(on: conn, status: 200, object: [
                "conversation_id": "conv-repro",
                "cursor": msgs.count,
                "messages": [
                    "data": msgs,
                    "next_cursor": msgs.first?["seq"] ?? 0,
                    "has_more": false
                ],
                "runs": [],
                "background_work": [],
                "message_states": [:]
            ])
            return
        }
        if path.hasSuffix("/messages") {
            let msgs = lock.withLock { messagesPayload }
            sendJSON(on: conn, status: 200, object: ["data": msgs, "next_cursor": msgs.count, "has_more": false])
            return
        }
        if path.hasSuffix("/runs") {
            sendJSON(on: conn, status: 200, object: ["data": [], "background_work": [], "message_states": [:], "next_cursor": 0, "has_more": false])
            return
        }
        if path.hasSuffix("/subscribe") || path.hasSuffix("/events") {
            let payload = #"{"conversation_id":"conv-repro","kind":"ready","head_cursor":\#(lock.withLock { messagesPayload.count })}"#
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\ndata: \(payload)\n\n: heartbeat\n\n"
            conn.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
            return
        }
        if path == "/context/v1/memories" || path == "/context/v1/sources" {
            sendJSON(on: conn, status: 200, object: ["revision": 1, "items": [], "next_cursor": NSNull()])
            return
        }
        if path == "/momo/v1/briefing/edition" {
            let now = Int(Date().timeIntervalSince1970)
            sendJSON(on: conn, status: 200, object: [
                "day": "2026-12-07",
                "briefing_markdown": "## 今日简报\n" + String(repeating: "测试内容用于验证今日页滚屏与切换。", count: 6),
                "briefing_generated_at": now,
                "todos_updated_at": now,
                "updated_at": now,
                "reading": [
                    "day": "2026-12-07",
                    "status": "empty",
                    "generated_at": now,
                    "items": [],
                    "generating": false
                ],
                "todos": [
                    ["id": "t1", "title": "测试待办", "detail": "确认详情", "category": "work", "status": "confirmed"]
                ],
                "todos_generating": false,
                "available_days": ["2026-12-07"],
                "edition_summaries": [
                    ["day": "2026-12-07", "has_briefing": true, "reading_count": 0, "preview": "今日简报", "generated_at": now]
                ]
            ])
            return
        }
        if path == "/momo/v1/briefing/editions" {
            sendJSON(on: conn, status: 200, object: ["editions": []])
            return
        }
        if path.hasPrefix("/momo/v1/briefing") {
            let now = Int(Date().timeIntervalSince1970)
            sendJSON(on: conn, status: 200, object: ["day": "2026-12-07", "status": "empty", "generated_at": now, "items": [], "generating": false])
            return
        }
        if path == "/transport/v1/config" {
            sendJSON(on: conn, status: 200, object: ["enabled": false])
            return
        }
        sendJSON(on: conn, status: 200, object: [:])
    }

    private func sendJSON(on conn: NWConnection, status: Int, object: Any) {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in })
    }
}

@MainActor
final class ChatComposerAndTodayTabTests: XCTestCase {
    private func activeWindow() throws -> (window: UIWindow, originalRoot: UIViewController?) {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        if let scene, let key = scene.keyWindow {
            return (key, key.rootViewController)
        }
        if let scene {
            let win = UIWindow(windowScene: scene)
            win.frame = scene.coordinateSpace.bounds
            return (win, nil)
        }
        throw XCTSkip("No UIWindowScene available")
    }

    private func makeFixtureRuntime(messages: [[String: Any]] = []) async throws -> (root: URL, runtime: PhoneRuntime, server: ReproHTTPServer, instanceID: UUID) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Repro-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let deviceID = UUID()
        let workspaceID = UUID(), assistantID = UUID(), instanceID = UUID()
        let server = try await ReproHTTPServer()
        server.workspaceID = workspaceID
        server.assistantID = assistantID
        server.instanceID = instanceID
        server.messagesPayload = messages

        let archive = try ArchiveStore(rootURL: root.appendingPathComponent("archive"), receiverDeviceID: deviceID)
        let controls = try ControlInbox(directory: root.appendingPathComponent("controls"))
        let identity = ReceiverIdentity(messageID: archive.libraryInstanceID, receiverDeviceID: deviceID, libraryInstanceID: archive.libraryInstanceID)
        let receiver = PhoneReceiveCoordinator(archive: archive, controls: controls, identity: identity)
        let agent = try PhoneRemoteAgent(directory: root.appendingPathComponent("remote"), archive: archive, deviceID: deviceID)
        let connJSON = """
        {"workspace_id":"\(workspaceID.uuidString)","assistant_id":"\(assistantID.uuidString)","instance_id":"\(instanceID.uuidString)","base_url":"http://127.0.0.1:\(server.port)","data_url":"http://127.0.0.1:\(server.port)/context"}
        """
        let connected = await agent.connect(configuration: connJSON, credential: "repro-secret")
        XCTAssertTrue(connected)
        agent.advanceSetup(.completed)
        let runtime = try PhoneRuntime(archive: archive, remoteAgent: agent, playback: AudioPlaybackController(archive: archive), receiver: receiver, transport: nil, deviceID: deviceID)
        return (root, runtime, server, instanceID)
    }

    private func cleanup(root: URL, server: ReproHTTPServer, instanceID: UUID) {
        server.stop()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "MoMoAgent.MacConnection",
            kSecAttrAccount as String: instanceID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
        try? FileManager.default.removeItem(at: root)
    }

    private func pump(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func findSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = findSubview(ofType: type, in: child) { return found }
        }
        return nil
    }

    func testBug1_ChineseIMEAndMiddleInsertionInPhoneRemoteView() async throws {
        let sampleMessages: [[String: Any]] = [
            ["id": "u1", "seq": 1, "role": "user", "content": "早安", "created_at": 100.0],
            ["id": "a1", "seq": 2, "role": "assistant", "content": "早安，今天有什么安排？", "created_at": 101.0]
        ]
        for (label, msgs) in [("empty", [[String: Any]]()), ("with-history", sampleMessages)] {
            let (root, runtime, server, instanceID) = try await makeFixtureRuntime(messages: msgs)
            let (window, origRoot) = try activeWindow()
            defer {
                window.rootViewController = origRoot
                cleanup(root: root, server: server, instanceID: instanceID)
            }
            let agent = runtime.remoteAgent
            let store = try XCTUnwrap(agent.store)
            if !msgs.isEmpty {
                store.foreground()
                for _ in 0..<40 {
                    if store.messages.count == msgs.count { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTAssertEqual(store.messages.count, msgs.count, "\(label): messages failed to load, failure=\(String(describing: store.failure)), paths=\(server.requestedPaths)")
                XCTAssertFalse(store.isEmpty, "\(label): expected non-empty conversation")
            }

            let view = PhoneRemoteView(agent: agent, openSettings: {}, library: runtime.library, openLibrary: {})
            let host = UIHostingController(rootView: view.environment(runtime.remoteAgent).environment(runtime.uploader))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(400))

            if !msgs.isEmpty {
                XCTAssertNotNil(findSubview(ofType: WKWebView.self, in: host.view), "\(label): expected ChatRendererView WKWebView")
            }

            let composer = try XCTUnwrap(findSubview(ofType: ComposerUITextView.self, in: host.view), "\(label): missing ComposerUITextView")
            XCTAssertTrue(composer.becomeFirstResponder(), "\(label): composer must become first responder")
            try await Task.sleep(for: .milliseconds(350))

            server.setHoldNextCapabilities(true)
            let probeTask = agent.connectionManager.request(.manual)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(agent.connectionManager.state, .checking, "\(label): expected .checking")

            composer.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertNotNil(composer.markedTextRange, "\(label): markedTextRange dropped while checking")
            XCTAssertEqual(composer.text, "ni", "\(label): marked text lost while checking")

            server.releaseHeldCapabilities()
            await probeTask?.value
            if agent.connectionManager.state != .ready {
                let retryTask = agent.connectionManager.request(.manual)
                await retryTask?.value
            }
            XCTAssertEqual(agent.connectionManager.state, .ready, "\(label): expected .ready, failure=\(String(describing: agent.failure)), paths=\(server.requestedPaths)")
            XCTAssertNotNil(composer.markedTextRange, "\(label): markedTextRange dropped when connection transitioned to .ready")
            XCTAssertTrue(composer.isFirstResponder, "\(label): firstResponder lost on .ready transition")

            composer.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
            try await Task.sleep(for: .milliseconds(50))
            composer.insertText("你好")
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertNil(composer.markedTextRange)
            XCTAssertEqual(composer.text, "你好", "\(label): Pinyin commit failed")
            XCTAssertEqual(store.draft, "你好", "\(label): store draft did not sync")

            // Move cursor between "你" and "好" and insert Chinese via IME while .ready
            composer.selectedRange = NSRange(location: 1, length: 0)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(composer.selectedRange, NSRange(location: 1, length: 0), "\(label): cursor moved away from middle")
            composer.setMarkedText("hen", selectedRange: NSRange(location: 3, length: 0))
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(composer.text, "你hen好", "\(label): middle marked text failed")
            XCTAssertNotNil(composer.markedTextRange, "\(label): middle markedTextRange lost")
            composer.insertText("很")
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(composer.text, "你很好", "\(label): middle insertion failed")
            XCTAssertEqual(composer.selectedRange, NSRange(location: 2, length: 0), "\(label): cursor after middle insertion wrong")
            XCTAssertEqual(store.draft, "你很好")
        }
    }


    func testComposerMiddleTapAcrossFullPillHeightAndShrinkTransition() async throws {
        let (root, runtime, server, instanceID) = try await makeFixtureRuntime(messages: [])
        let (window, origRoot) = try activeWindow()
        defer {
            window.rootViewController = origRoot
            cleanup(root: root, server: server, instanceID: instanceID)
        }
        let host = UIHostingController(rootView: PhoneRootView(runtime: runtime))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        let composer = try XCTUnwrap(findSubview(ofType: ComposerUITextView.self, in: window))
        XCTAssertTrue(composer.becomeFirstResponder())
        composer.insertText("你好")
        composer.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(composer.contentOffset.y, 0, accuracy: 0.5)
        let insetSum = composer.textContainerInset.top + composer.textContainerInset.bottom
            + ceil((composer.font ?? .systemFont(ofSize: 17)).lineHeight)
        XCTAssertLessThanOrEqual(insetSum, composer.minBoxHeight + 0.5)

        let caret1 = composer.caretRect(for: try XCTUnwrap(composer.position(from: composer.beginningOfDocument, offset: 1)))
        // Every vertical coordinate across the 44pt composer pill must map horizontally between 你 and 好.
        for y in [CGFloat(4), CGFloat(12), CGFloat(22), CGFloat(31.5), CGFloat(36), CGFloat(40), CGFloat(42)] {
            let pos = try XCTUnwrap(composer.closestPosition(to: CGPoint(x: caret1.midX, y: y)))
            let off = composer.offset(from: composer.beginningOfDocument, to: pos)
            XCTAssertEqual(off, 1, "Expected middle offset 1 at y=\(y), got \(off)")
        }
        // Taps far to the right of text in the lower third still place caret at end.
        let rightPos = try XCTUnwrap(composer.closestPosition(to: CGPoint(x: 140, y: 38)))
        XCTAssertEqual(composer.offset(from: composer.beginningOfDocument, to: rightPos), 2)

        // Expand to multiple lines and shrink back to 1 line: even before SwiftUI async shrink completes,
        // tapping at bounds.midY between characters must still select offset 1.
        composer.text = "第一行测试长文本自动换行\n第二行"
        composer.delegate?.textViewDidChange?(composer)
        composer.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertGreaterThan(composer.bounds.height, 48)

        composer.unmarkText()
        composer.text = "你好"
        composer.delegate?.textViewDidChange?(composer)
        composer.layoutIfNeeded()
        let immediatePos = try XCTUnwrap(composer.closestPosition(to: CGPoint(x: caret1.midX, y: composer.bounds.midY)))
        XCTAssertEqual(composer.offset(from: composer.beginningOfDocument, to: immediatePos), 1)
    }

    func testChineseIMECompositionResistsExternalRevisionAndStoreSwap() async throws {
        let (root, runtime, server, instanceID) = try await makeFixtureRuntime(messages: [])
        let (window, origRoot) = try activeWindow()
        defer {
            window.rootViewController = origRoot
            cleanup(root: root, server: server, instanceID: instanceID)
        }
        let host = UIHostingController(rootView: PhoneRootView(runtime: runtime))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        let composer = try XCTUnwrap(findSubview(ofType: ComposerUITextView.self, in: window))
        let store = try XCTUnwrap(runtime.remoteAgent.store)
        let controller = NativeComposerController()
        controller.attach(composer)

        XCTAssertTrue(composer.becomeFirstResponder())
        composer.insertText("你好")
        XCTAssertEqual(store.draft, "你好")

        // Place cursor in the middle and start Chinese Pinyin composition; verify focus(moveCaretToEnd: true)
        // while already editing preserves active composition & caret instead of jumping to the end.
        composer.selectedRange = NSRange(location: 1, length: 0)
        composer.setMarkedText("hen", selectedRange: NSRange(location: 3, length: 0))
        controller.focus(moveCaretToEnd: true)
        XCTAssertEqual(composer.selectedRange, NSRange(location: 4, length: 0))
        XCTAssertEqual(composer.markedTextRange.flatMap { composer.text(in: $0) }, "hen")

        composer.insertText("很")
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(composer.text, "你很好")
        XCTAssertEqual(store.draft, "你很好")

        // Verify middle cursor is preserved if already focused without marked text too.
        composer.selectedRange = NSRange(location: 1, length: 0)
        controller.focus(moveCaretToEnd: true)
        XCTAssertEqual(composer.selectedRange, NSRange(location: 1, length: 0))

        // Verify ending editing with active marked text cleanly unmarks & commits.
        composer.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertNotNil(composer.markedTextRange)
        composer.delegate?.textViewDidEndEditing?(composer)
        XCTAssertNil(composer.markedTextRange)
        XCTAssertEqual(store.draft, "你ma很好")

        // Verify non-divergent externalRevision bump does NOT wipe active markedTextRange,
        // while draftScopeID swap with matching externalRevision == 0 DOES sync saved draft.
        let (root2, runtime2, server2, instanceID2) = try await makeFixtureRuntime(messages: [])
        defer { cleanup(root: root2, server: server2, instanceID: instanceID2) }
        let store2 = try XCTUnwrap(runtime2.remoteAgent.store)
        store2.setDraft("你好", fromUserTyping: true)

        let isolatedController = NativeComposerController()
        var currentScope = ObjectIdentifier(store)
        var currentRev: UInt64 = 0
        var externalDraft = "你好"
        @MainActor func makeTextView() -> NativeComposerTextView {
            NativeComposerTextView(
                placeholder: "发消息给 MoMo",
                inputID: "remote.input",
                leadingPadding: 4,
                controller: isolatedController,
                draftScopeID: currentScope,
                externalRevision: currentRev,
                readExternalText: { externalDraft },
                onCommitText: { externalDraft = $0 },
                onHasTextChange: { _ in },
                onFocusChange: { _ in },
                onHeightChange: { _ in }
            )
        }
        let harness = UIHostingController(rootView: makeTextView())
        window.rootViewController = harness
        harness.view.frame = window.bounds
        harness.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        let tv = try XCTUnwrap(findSubview(ofType: ComposerUITextView.self, in: harness.view))
        XCTAssertEqual(tv.text, "你好")

        // Bump revision without changing committed text while user is composing Pinyin in the middle.
        tv.selectedRange = NSRange(location: 1, length: 0)
        tv.setMarkedText("hen", selectedRange: NSRange(location: 3, length: 0))
        currentRev &+= 1
        harness.rootView = makeTextView()
        harness.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(tv.text, "你hen好", "Non-divergent revision bump must never wipe active Chinese Pinyin")
        XCTAssertEqual(tv.markedTextRange.flatMap { tv.text(in: $0) }, "hen")

        // Swap store (draftScopeID change with revision reset to 0) when view is cleared picks up saved draft.
        tv.unmarkText()
        tv.text = ""
        currentScope = ObjectIdentifier(store2)
        currentRev = 0
        externalDraft = "跨会话保留草稿"
        harness.rootView = makeTextView()
        harness.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(tv.text, "跨会话保留草稿")

        // Explicit divergent revision replacement cleanly unmarks active IME and loads the external text.
        tv.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0))
        currentRev &+= 1
        externalDraft = "来自今日待办"
        harness.rootView = makeTextView()
        harness.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(tv.markedTextRange)
        XCTAssertEqual(tv.text, "来自今日待办")
    }

    func testTodayConnectingTabBarEdgesAndCenterHitTabBarWithoutFallingThrough() async throws {
        let (root, runtime, server, instanceID) = try await makeFixtureRuntime(messages: [])
        let (window, origRoot) = try activeWindow()
        defer {
            window.rootViewController = origRoot
            cleanup(root: root, server: server, instanceID: instanceID)
        }
        setenv("MOMO_UI_TEST_INITIAL_TAB", "today", 1)
        defer { unsetenv("MOMO_UI_TEST_INITIAL_TAB") }

        await runtime.remoteAgent.interestReading.refresh(minimumInterval: 0)
        server.setHoldNextCapabilities(true)
        runtime.remoteAgent.connectionManager.reset()
        let fgTask = Task { await runtime.foreground() }
        for _ in 0..<80 {
            if runtime.remoteAgent.connectionManager.state == .checking { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let host = UIHostingController(rootView: PhoneRootView(runtime: runtime))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(runtime.remoteAgent.connectionManager.state, .checking)
        let tabBar = try XCTUnwrap(findSubview(ofType: UITabBar.self, in: window))
        let tabBarWinFrame = tabBar.convert(tabBar.bounds, to: window)
        let scrollHostTypeName = "PlatformGroupContainer"

        // Center of "聊天" tab button still hits native _UITabButton directly.
        let centerHit = try XCTUnwrap(window.hitTest(CGPoint(x: 74, y: tabBarWinFrame.minY + 28), with: nil))
        XCTAssertTrue(centerHit.isDescendant(of: tabBar), "Center hit must stay on native UITabBar control")

        // Left gutter, pill border, and bottom safe-area margin beneath "聊天" must NEVER fall through
        // to Today's HostingScrollView PlatformGroupContainer.
        for pt in [
            CGPoint(x: 10, y: tabBarWinFrame.minY + 28),
            CGPoint(x: 24, y: tabBarWinFrame.minY + 28),
            CGPoint(x: 74, y: window.bounds.maxY - 16),
            CGPoint(x: 74, y: window.bounds.maxY - 6)
        ] {
            let hit = try XCTUnwrap(window.hitTest(pt, with: nil), "Expected non-nil hit at \(pt)")
            XCTAssertFalse(String(describing: type(of: hit)).contains(scrollHostTypeName),
                           "Bottom tab bar zone \(pt) fell through to Today scroll view: \(hit)")
        }

        // Above the tab bar, Today scroll content remains normally hit-testable.
        let contentHit = try XCTUnwrap(window.hitTest(CGPoint(x: 180, y: tabBarWinFrame.minY - 40), with: nil))
        XCTAssertFalse(contentHit.isDescendant(of: tabBar))

        server.releaseHeldCapabilities()
        await fgTask.value
    }
    private func findViewController<T: UIViewController>(ofType type: T.Type, in root: UIViewController) -> T? {
        if let match = root as? T { return match }
        for child in root.children {
            if let found = findViewController(ofType: type, in: child) { return found }
        }
        if let presented = root.presentedViewController {
            if let found = findViewController(ofType: type, in: presented) { return found }
        }
        return nil
    }
}
