import Foundation

struct ConversationSnapshot: Decodable, Sendable {
    let conversationID: String, cursor: Int, messages: ConversationPage, runs: [AgentRun]
    let runsBefore: Int?, messagesAfterSeq: Int?, backgroundWork: [ConversationWork], attentionWork: [ConversationWork]?, messageStates: [String: String]
    let providerNotice: ProviderServiceNotice?, messageFeedback: [String: String]?, choiceStates: [String: ChatChoiceState]?, feedbackServerTs: Double?
    enum CodingKeys: String, CodingKey {
        case cursor, messages, runs, runsBefore = "runs_before", messagesAfterSeq = "messages_after_seq"
        case conversationID = "conversation_id", backgroundWork = "background_work", attentionWork = "attention_work", messageStates = "message_states"
        case providerNotice = "provider_notice", messageFeedback = "message_feedback", choiceStates = "choice_states", feedbackServerTs = "feedback_server_ts"
    }
}

struct ConversationEvent: Decodable, Sendable {
    let conversationID: String, cursor: Int?, headCursor: Int?, kind: String, message: ConversationMessage?, run: AgentRun?
    let runEvent: AgentRunEvent?, backgroundWork: [ConversationWork]?, attentionWork: [ConversationWork]?, messageStates: [String: String]?, providerNotice: ProviderServiceNotice?, resource: String?
    let originOpID: String?, etag: String?
    enum CodingKeys: String, CodingKey {
        case headCursor = "head_cursor", cursor, kind, message, run, resource, etag, conversationID = "conversation_id"
        case originOpID = "origin_op_id"
        case runEvent = "run_event", backgroundWork = "background_work", attentionWork = "attention_work", messageStates = "message_states", providerNotice = "provider_notice"
    }
}

extension AgentClient {
    func conversationSnapshot(runsBefore: Int? = nil, afterSeq: Int? = nil, timeout: TimeInterval? = nil) async throws -> ConversationSnapshot {
        let query: [URLQueryItem] = runsBefore.map { [.init(name: "runs_before", value: String($0))] }
            ?? afterSeq.flatMap { $0 >= 0 ? [.init(name: "after_seq", value: String($0))] : nil } ?? []
        let page = try await decode(ConversationSnapshot.self, path: ["momo", "v1", "conversation", "snapshot"], query: query, timeout: timeout)
        if let next = page.runsBefore { guard next > 0, runsBefore.map({ next < $0 }) ?? true else { throw AgentClientError.invalidResponse } }
        return page
    }
}

/// One foreground SSE subscription for the conversation, regardless of run count.
@MainActor final class ConversationSubscription {
    private var worker: Task<Void, Never>?, backoffSleep: Task<Void, Never>?
    private(set) var isRunning = true, isBackingOff = false
    private(set) var isConnected = false { didSet { if isConnected != oldValue { onConnectionStateChanged?(isConnected) } } }
    private let onConnectionStateChanged: (@MainActor (Bool) -> Void)?

    init(client: AgentClient, includeDomains: Bool = false, cursor: @escaping @MainActor () -> Int?,
         deltaAfterSeq: @escaping @MainActor () -> Int? = { nil },
         snapshot: @escaping @MainActor (ConversationSnapshot) throws -> Void,
         event: @escaping @MainActor (ConversationEvent) throws -> Void,
         failed: @escaping @MainActor (Error) -> Void,
         onConnectionStateChanged: (@MainActor (Bool) -> Void)? = nil) {
        self.onConnectionStateChanged = onConnectionStateChanged
        worker = Task { [weak self] in
            defer { self?.isRunning = false; self?.isBackingOff = false; self?.isConnected = false; self?.backoffSleep = nil }
            var backoff: TimeInterval = 0.25, needsSnapshot = cursor() == nil
            while !Task.isCancelled {
                self?.isBackingOff = false; self?.isConnected = false
                var failure: Error?, attemptedStream = false
                do {
                    if needsSnapshot {
                        let before = cursor(), value = try await client.conversationSnapshot()
                        try Task.checkCancellation()
                        if cursor() == before { try snapshot(value) }
                        needsSnapshot = false
                    }
                    guard let after = cursor() else { throw RemoteTaskStore.StoreError.invalidResponse }
                    attemptedStream = true
                    for try await value in try client.conversationEvents(after: after, includeDomains: includeDomains) {
                        try Task.checkCancellation(); try event(value)
                        self?.isConnected = true
                        if value.kind != "ready" { backoff = 0.25 }
                    }
                    failure = URLError(.networkConnectionLost)
                } catch { failure = error }
                self?.isConnected = false
                guard !Task.isCancelled, var failure else { return }
                var recovered = false
                if attemptedStream && Self.canUseSnapshot(after: failure) {
                    do {
                        let before = cursor(), value = try await client.conversationSnapshot(afterSeq: deltaAfterSeq())
                        try Task.checkCancellation()
                        if cursor() == before { try snapshot(value) }
                        recovered = true
                    } catch { guard !Task.isCancelled else { return }; failure = error }
                }
                if !recovered { failed(failure) }
                var delay = backoff * Double.random(in: 0.5...1)
                if case AgentClientError.http(let s, _, _, let retryAfter) = failure {
                    if s == 409 { needsSnapshot = true }
                    else if (400..<500).contains(s) && s != 408 && s != 429 { return }
                    delay = max(delay, retryAfter ?? 0)
                } else if case AgentClientError.responseTooLarge = failure {}
                else if case AgentClientError.invalidResponse = failure {}
                else if !AgentTransportFailure.isTransient(failure) { return }
                self?.isBackingOff = true
                let sleepSeconds = delay
                let sleeper = Task<Void, Never> { try? await Task.sleep(for: .seconds(sleepSeconds)) }
                self?.backoffSleep = sleeper; await sleeper.value; self?.backoffSleep = nil
                guard !Task.isCancelled else { return }
                backoff = min(30, backoff * 2)
            }
        }
    }

    func wakeIfBackingOff() { guard isRunning, isBackingOff else { return }; backoffSleep?.cancel(); backoffSleep = nil }
    func stop() { backoffSleep?.cancel(); backoffSleep = nil; worker?.cancel(); worker = nil; isRunning = false }
    deinit { backoffSleep?.cancel(); worker?.cancel() }

    private static func canUseSnapshot(after error: Error) -> Bool {
        if case AgentClientError.http(let s, _, _, let ra) = error { return ra == nil && [408, 500, 502, 503, 504].contains(s) }
        if case AgentClientError.invalidResponse = error { return true }
        return AgentTransportFailure.isSocketOrLinkFailure(error)
    }
}
