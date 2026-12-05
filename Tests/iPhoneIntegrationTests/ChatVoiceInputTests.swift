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
