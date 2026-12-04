import SwiftUI
import UIKit
import XCTest
import MoMoAgentClient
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

    func testTodayTodoDispatchKeepsScrollModeStableAndDefersFocusCleanly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("tasks.json")
        let connection = AgentConnection(workspaceID: UUID(), assistantID: UUID(), instanceID: UUID(),
                                         baseURL: URL(string: "https://unsent.invalid")!)
        let client = try AgentClient(baseURL: connection.baseURL, credential: "fixture", assistantID: connection.assistantID)
        let store = try RemoteTaskStore(file: file, connection: connection, client: client)

        let driver = TodayDispatchRegressionDriver()
        let host = UIHostingController(rootView: TodayDispatchRegressionProbe(store: store, driver: driver))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow
        let previousRoot: UIViewController?
        if let existing = scene?.windows.first {
            window = existing
            previousRoot = existing.rootViewController
            existing.rootViewController = host
            existing.makeKeyAndVisible()
        } else if let scene {
            window = UIWindow(windowScene: scene)
            previousRoot = nil
            window.rootViewController = host
            window.makeKeyAndVisible()
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
            previousRoot = nil
            window.rootViewController = host
            window.makeKeyAndVisible()
        }
        defer {
            if let previousRoot { window.rootViewController = previousRoot }
        }

        try await Task.sleep(for: .milliseconds(250))
        let initialComposer = try XCTUnwrap(findSubview(ofType: ComposerUITextView.self, in: window))
        XCTAssertTrue(initialComposer.isScrollEnabled, "ComposerUITextView must keep isScrollEnabled=true from init to avoid TextKit 2 mode flips on long Today drafts")
        XCTAssertFalse(initialComposer.bounces, "Single-line composer must not bounce vertically")
        if #available(iOS 18.0, *) {
            XCTAssertFalse(initialComposer.supportsAdaptiveImageGlyph, "Plain-text chat composer must disable adaptive image glyphs")
        }

        // Switch to Today tab and dispatch a >5-line todo draft back to Chat
        driver.selectToday?()
        try await Task.sleep(for: .milliseconds(200))

        let longTodoPrompt = "帮我推进这项待办：「梳理客户反馈重点并同步团队」（结合昨日会议记录整理优先级、负责人与本周推进节点，并核对尚未回复的跟进事项形成行动清单）"
        driver.dispatchTodo?(longTodoPrompt)

        // Immediately after synchronous dispatch, deferred focus must not have synchronously fired inside the tab-switch transaction.
        try await Task.sleep(for: .milliseconds(450))
        let composer = try XCTUnwrap(findSubview(ofType: ComposerUITextView.self, in: window))
        XCTAssertTrue(composer.isScrollEnabled, "isScrollEnabled must remain true after importing a >5-line Today todo")
        XCTAssertTrue(composer.bounces, "Overflowing >5-line draft should allow vertical bounce/scroll")
        XCTAssertTrue(composer.showsVerticalScrollIndicator)
        XCTAssertEqual(composer.text, longTodoPrompt)
        XCTAssertGreaterThan(composer.bounds.height, 80)
        XCTAssertLessThan(composer.bounds.width, window.bounds.width - 80)
        XCTAssertEqual(composer.contentOffset.x, 0, accuracy: 0.5)
        XCTAssertEqual(composer.selectedRange.location, (longTodoPrompt as NSString).length, "Caret must land at the end of the prefilled Today todo")

        // Clearing draft back to empty must still keep isScrollEnabled=true without bouncing
        store.setDraft("")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(composer.isScrollEnabled, "Clearing draft must not toggle isScrollEnabled back to false")
        XCTAssertFalse(composer.bounces, "Cleared composer must disable vertical bounce again")
        XCTAssertFalse(composer.showsVerticalScrollIndicator)
        _ = composer.resignFirstResponder()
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

@MainActor
private final class TodayDispatchRegressionDriver {
    var selectToday: (() -> Void)?
    var dispatchTodo: ((String) -> Void)?
}

private enum RegressionProbeTab: Hashable { case chat, today }

private struct TodayDispatchRegressionProbe: View {
    let store: RemoteTaskStore
    let driver: TodayDispatchRegressionDriver
    @State private var selectedTab: RegressionProbeTab = .chat
    @State private var composerFocusToken: UInt64 = 0
    @State private var todoFocusTask: Task<Void, Never>?

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("聊天", systemImage: "bubble.left.and.bubble.right", value: .chat) {
                NavigationStack {
                    Color.clear
                        .safeAreaInset(edge: .bottom) {
                            ClientComposer(
                                text: Binding(get: { store.draft }, set: { store.setDraft($0) }),
                                store: store,
                                prompt: "发消息给 MoMo",
                                focusRequestToken: composerFocusToken,
                                send: {}
                            )
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        }
                }
            }
            Tab("今日", systemImage: "sun.horizon", value: .today) {
                NavigationStack { Text("今日待办") }
            }
        }
        .onAppear {
            driver.selectToday = { selectedTab = .today }
            driver.dispatchTodo = { draft in
                store.setDraft(draft)
                selectedTab = .chat
                todoFocusTask?.cancel()
                todoFocusTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(220))
                    guard !Task.isCancelled, selectedTab == .chat else { return }
                    composerFocusToken &+= 1
                }
            }
        }
    }
}
