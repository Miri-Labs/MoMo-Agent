import CryptoKit
import Foundation
import Observation

private final class AttachmentUploadProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var receivedBytes: Int
    init(_ initial: Int) { self.receivedBytes = max(0, initial) }
    func set(_ value: Int) { lock.withLock { receivedBytes = max(0, value) } }
    var value: Int { lock.withLock { receivedBytes } }
}

public struct AttachmentUploadProgress: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case uploading
        case failed
    }

    public let phase: Phase
    public let receivedBytes: Int
    public let totalBytes: Int
    public let errorMessage: String?

    public init(phase: Phase, receivedBytes: Int, totalBytes: Int, errorMessage: String? = nil) {
        let clampedTotal = max(0, totalBytes)
        self.phase = phase
        self.receivedBytes = max(0, min(receivedBytes, clampedTotal))
        self.totalBytes = clampedTotal
        self.errorMessage = errorMessage
    }

    public var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
    }
}

public struct RemoteTask: Codable, Sendable, Identifiable, Equatable {
    public enum DeliveryFailure: String, Codable, Sendable { case macUpgradeRequired, recordingReferenceChanged, uploadCancelled }

    public let id: UUID, sessionID: String, input: String, createdAt: Date
    public fileprivate(set) var firstAttemptAt: Date?, deliveryStartedAt: Date?, sourcesPreparedAt: Date?, admittedAt: Date?
    public fileprivate(set) var firstTextReceivedAt: Date?, firstCommittedTextAt: Date?, replayBefore: Date?, run: AgentRun?
    public fileprivate(set) var needsReview: Bool = false, stopRequested: Bool = false, lastError: String?
    public fileprivate(set) var deliveryFailure: DeliveryFailure? = nil, retryableDeliveryError: Bool?, lastConfirmedAt: Date?
    public fileprivate(set) var reply: RemoteReply?, backgroundMessageIDs: [Int]?, replyReceivedAt: [Date]?
    public fileprivate(set) var targetWorkID: String?, steeringRecovered: Bool?, targetRunID: String?, targetGeneration: Int?, finishedAt: Date?
    public fileprivate(set) var attachments: [AgentAttachment]? = nil, replyTo: ChatReplyReference? = nil
    public fileprivate(set) var afterMessageSeq: Int? = nil

    public var isFinished: Bool { run?.isTerminal == true }
    public var isPending: Bool { !isFinished && steeringRecovered != true }
    public var deliveryFailed: Bool { steeringRecovered != true && (run == nil || run?.status == "not_applied") && (needsReview || (lastError != nil && retryableDeliveryError != true)) }
    public var isAwaitingReply: Bool {
        isPending && !needsReview && !stopRequested && lastError == nil
            && (run.map { ["started", "queued", "running"].contains($0.status) } ?? true)
            && run?.pendingControls?.isEmpty != false && run?.output?.isEmpty != false && reply?.messages.isEmpty != false
    }
}

/// Owns durable delivery and snapshots. Window/process lifetime never owns the Mac run.
@MainActor @Observable
public final class RemoteTaskStore {
    public enum ConnectionState: String, Sendable { case ready, retrying, authenticationRequired, unavailable }
    public enum NotificationCatchUpOutcome: Equatable, Sendable { case satisfied, exhausted, needsRetry }
    private enum FailureSource { case storage, control, delivery, adoption, discovery, synchronization }
    private enum OlderPageResult { case loaded, reachedBeginning, failed }
    private enum PendingNotificationTarget: Equatable { case message(String), latestSnapshot }
    private struct Cancellation: Codable, Sendable { let operationID: UUID, generation: Int; var targetRunID: String? = nil }
    private struct ActiveInboxSync { let id: UUID, isNotification: Bool, generation: UInt64, task: Task<Bool, Never> }
    private struct PendingNotificationState {
        var target: PendingNotificationTarget, onSettled: ((NotificationCatchUpOutcome) -> Void)?
        var retryAttempt = 0, retryTimer: Task<Void, Never>?, retryAfterActive = false, confirmingSnapshot = false
    }
    private struct OutboxSidecar: Codable, Sendable {
        let revision: UInt64, draft: String, draftRevision: UInt64, draftAttachments: [AgentAttachment]
        var draftReplyTo: ChatReplyReference? = nil
        let steeringTarget: AgentRun?, tasks: [RemoteTask]
        var deltaMessages: [ConversationMessage] = [], hasEventCursor: Bool = false, eventCursor: Int? = nil
        var hasMessageCursor: Bool = false, messageCursor: Int? = nil, sharedRuns: [AgentRun]? = nil
    }
    private struct DraftSidecar: Codable, Sendable { let draft: String, revision: UInt64 }
    private struct Document: Codable, Sendable {
        var schemaVersion = 2
        let connection: AgentConnection, sessionID: String, draft: String
        var draftRevision: UInt64? = nil, outboxRevision: UInt64? = nil, draftAttachments: [AgentAttachment]? = nil
        var draftReplyTo: ChatReplyReference? = nil
        let tasks: [RemoteTask]
        var conversation: SharedConversation? = nil, messages: [ConversationMessage]? = nil
        var lastSeenMessageSequence: Int? = nil, historyBadgeBaselineSeq: Int? = nil, messageCursor: Int? = nil, eventCursor: Int? = nil
        var olderMessagesBefore: Int? = nil, snapshotRunsBefore: Int? = nil, sharedRuns: [AgentRun]? = nil
        var backgroundWork: [ConversationWork]? = nil, attentionWork: [ConversationWork]? = nil, workOverview: ConversationWorkOverview? = nil, steeringTarget: AgentRun? = nil
        var pendingCancellations: [String: Cancellation]? = nil, pendingReports: [String: UUID]? = nil
        var recoveredSupplements: Set<String>? = nil, messageFeedback: [String: String]? = nil
        var choiceStates: [String: ChatChoiceState]? = nil, feedbackServerTs: Double? = nil
    }

    public static let persistedHotTailLimit = 50
    public static let historyPageSize = 50
    private static let knownRunStatuses: Set<String> = [
        "started", "queued", "running", "steering", "stopping", "waiting_for_approval", "waiting_for_input",
        "waiting_for_computer", "not_applied", "completed", "failed", "cancelled", "interrupted"
    ]
    private static let notificationRetryDelays: [Duration] = [.milliseconds(600), .milliseconds(1_500), .seconds(3), .seconds(6)]

    public private(set) var tasks: [RemoteTask] { didSet { tasksRevision &+= 1; syncIsEmpty() } }
    public private(set) var draft: String { didSet { syncHasDraftContent() } }
    public private(set) var draftAttachments: [AgentAttachment] = [] { didSet { syncHasDraftContent() } }
    public private(set) var draftReplyTo: ChatReplyReference? = nil
    public private(set) var hasDraftContent = false
    public private(set) var isEmpty = true
    public private(set) var draftExternalRevision: UInt64 = 0
    public private(set) var composerFocusRevision: UInt64 = 0
    public private(set) var interactionFailure: String?
    public private(set) var connectionState: ConnectionState = .ready
    public private(set) var connectionReadyRevision: UInt64 = 0
    public private(set) var nextConnectionAttempt: Date?
    public private(set) var lastSeenMessageSequence: Int? { didSet { syncUnreadMessageCount() } }
    public private(set) var unreadMessageCount: Int = 0
    public private(set) var initialMessagesSynced = false { didSet { notifyForegroundChatSyncChangedIfNeeded() } }
    public private(set) var isRefreshing = false
    public private(set) var conversation: SharedConversation?
    public private(set) var messages: [ConversationMessage] = [] { didSet { displayMessagesRevision &+= 1; syncIsEmpty(); syncUnreadMessageCount() } }
    public private(set) var sharedRuns: [AgentRun] = [] { didSet { displayMessagesRevision &+= 1 } }
    public private(set) var sharedRunReplies: [String: RemoteReply] = [:]
    public private(set) var messageFeedback: [String: String] = [:]
    public private(set) var choiceStates: [String: ChatChoiceState] = [:]
    public private(set) var feedbackSyncEpoch: Int = 0
    public private(set) var backgroundWork: [ConversationWork] = [] { didSet { backgroundWorkRevision &+= 1 } }
    public private(set) var attentionWork: [ConversationWork] = [] { didSet { backgroundWorkRevision &+= 1 } }
    public private(set) var workOverview: ConversationWorkOverview?
    public private(set) var pendingMessageFocus: (requestID: String, messageID: String)?
    public private(set) var scheduledTasks: [ScheduledTask] = []
    public private(set) var scheduledTasksLoaded = false
    public private(set) var providerNotice: ProviderServiceNotice?
    public private(set) var messageCursor = 0
    public private(set) var steeringTarget: AgentRun?
    public private(set) var eventCursor: Int?
    public private(set) var isLoadingOlderMessages = false
    public private(set) var olderMessagesError: String?
    public private(set) var attachmentUploadStates: [UUID: AttachmentUploadProgress] = [:]

    private var failures: [FailureSource: String] = [:] { didSet { let n = [FailureSource.storage, .control].compactMap { failures[$0] }.first; if interactionFailure != n { interactionFailure = n } } }
    private var dismissedProviderNoticeIDs: [String] = UserDefaults.standard.stringArray(forKey: "MoMoDismissedProviderNoticeIDs") ?? []
    private var controlsInFlight: Set<String> = []
    private var pendingCancellations: [String: Cancellation] = [:]
    private var pendingReports: [String: UUID] = [:]
    private var recoveredSupplements: Set<String> = []
    private var olderMessagesBefore: Int?

    @ObservationIgnored public private(set) var connection: AgentConnection
    @ObservationIgnored public private(set) var displayMessagesRevision: UInt64 = 0
    @ObservationIgnored public private(set) var feedbackServerTs: Double? = nil
    @ObservationIgnored public var onAuthenticationRequired: (() -> Void)?
    @ObservationIgnored public var onRunSettled: (() -> Void)?
    @ObservationIgnored public var onUserMessageSent: (() -> Void)?
    @ObservationIgnored public var onAssistantReplyStart: (() -> Void)?
    @ObservationIgnored public var onAssistantMessage: (() -> Void)?
    @ObservationIgnored public var onAssistantMessageCreated: ((ConversationMessage) -> Void)?
    @ObservationIgnored public var onLiveRunUpdated: ((_ previous: AgentRun?, _ current: AgentRun) -> Void)?
    @ObservationIgnored public var onUnreadStateChanged: ((_ unreadCount: Int, _ initialSynced: Bool) -> Void)?
    @ObservationIgnored public var onConnectionRestored: (() -> Void)?
    @ObservationIgnored public var onOutboxUploadActivityChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onConnectionDiagnostic: ((StaticString, ConnectionState, Error?, Date?) -> Void)?
    @ObservationIgnored public var onForegroundChatSyncChanged: ((Bool) -> Void)?
    @ObservationIgnored public var prepareSubmission: ((RemoteTask) async throws -> Void)?
    @ObservationIgnored public var onResourceInvalidated: ((ConversationDomainResource) -> Void)?
    @ObservationIgnored public var onSpaceResourceChanged: ((_ originOpID: String?, _ etag: String?) -> Void)?
    @ObservationIgnored public var onNotificationCatchUpLinkFailure: ((Error) -> Void)?

    // Invariant-referenced private storage kept at top-level (single-var @ObservationIgnored for Swift 6).
    @ObservationIgnored private var inFlightSubmissions: Set<UUID> = []
    @ObservationIgnored private var pendingMessagePosts: [UUID: Task<AgentRun, Error>] = [:] { didSet { notifyOutboxUploadActivityIfChanged() } }
    @ObservationIgnored private var pendingAttachmentUploads: [UUID: (generation: UInt64, attachmentID: UUID, attemptID: UUID, progressBox: AttachmentUploadProgressBox, task: Task<AgentClient.UploadedAttachmentReceipt, Error>)] = [:] { didSet { notifyOutboxUploadActivityIfChanged() } }
    @ObservationIgnored private var activeOutboxSubmissions: Set<UUID> = [] { didSet { notifyOutboxUploadActivityIfChanged() } }
    @ObservationIgnored private var draftSaveWorkItem: DispatchWorkItem?
    @ObservationIgnored private var outboxCursorBlockedGeneration: UInt64 = 0
    @ObservationIgnored private var confirmedInCurrentForeground = false
    @ObservationIgnored private var activeInboxSync: ActiveInboxSync? { didSet { notifyForegroundChatSyncChangedIfNeeded() } }
    @ObservationIgnored private var pendingNotification: PendingNotificationState? { didSet { notifyForegroundChatSyncChangedIfNeeded() } }
    @ObservationIgnored private var subscription: ConversationSubscription? { didSet { notifyForegroundChatSyncChangedIfNeeded() } }
    @ObservationIgnored private var subscriptionReadyEpoch: UInt64 = 0 { didSet { notifyForegroundChatSyncChangedIfNeeded() } }
    @ObservationIgnored private var staleSubscriptionEpoch: UInt64? { didSet { notifyForegroundChatSyncChangedIfNeeded() } }
    @ObservationIgnored private var observing: Task<Void, Never>?

    private struct InFlightAttachmentDownload {
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    }
    private struct InternalState {
        var connectionFailures = 0, connectionConfirmation: UInt64 = 0, absorbedInitialStreamSocketFailure = false
        var serverRetryNotBefore: Date?, lifetime = UUID(), needsHistoryBadgeBaseline = false, historyBadgeBaselineSeq: Int?
        var lastNotifiedUnreadState: (count: Int, synced: Bool)?, replayHead: Int?, visibleReadSeq = 0, pendingReadSeq = 0, sendingReadReceipt = false
        var tasksRevision: UInt64 = 0, backgroundWorkRevision: UInt64 = 0
        var cachedDisplayMessages: (revision: UInt64, items: [ConversationMessage])?
        var cachedTaskActivity: (tasksRev: UInt64, displayRev: UInt64, workRev: UInt64, waiting: Bool, active: Bool)?
        var conversationCapabilitiesProbed = false, feedbackRefreshTask: Task<Void, Never>?, feedbackRefreshPending = false
        var feedbackMutationCounter: UInt64 = 0, pendingFeedbackMutations: [String: UInt64] = [:], pendingChoiceMutations: [String: UInt64] = [:], workMutationRevision: UInt64 = 0, pendingWorkDismissals: Set<String> = []
        var cachedLearnedPreferences: (value: LearnedPreferencesResponse, fetchedAt: Date)?, learnedPreferencesGeneration: UInt64 = 0
        var adoptedLegacy = false, refreshConversationOnRecovery = false, adoptingLegacy = false
        var observationID: UUID?, eventTasks: [UUID: Task<Void, Never>] = [:], eventTaskIDs: [UUID: UUID] = [:]
        var loadingOlderMessages: Task<OlderPageResult, Never>?, loadingOlderMessagesID: UUID?, loadingOlderMessagesForNotification = false
        var lastNotifiedForegroundChatSync: Bool?, transportRecoveryGeneration: UInt64 = 0
        var snapshotRunHistory: Task<Void, Never>?, snapshotRunsBefore: Int?, warming: Task<Void, Never>?
        var freshUserTaskIDs: Set<UUID> = [], serialSubmissionInFlight = false
        var cachedCapabilities: (value: AgentCapabilities, until: Date)?, loadingCapabilities: Task<AgentCapabilities, Error>?
        var draftDirty = false, draftRevision: UInt64 = 0, outboxRevision: UInt64 = 0
        var dirtyTaskRevisions: [UUID: UInt64] = [:], dirtyMessageRevisions: [String: UInt64] = [:], dirtySharedRunsOutboxRev: UInt64 = 0
        var lastCommittedJournalGeneration: UInt64 = 0, checkpointSaveTask: Task<Void, Never>?, journalDirty = false, persistGeneration: UInt64 = 0
        var lastNotifiedOutboxUploadActive = false, cachedWorkAttachments: [UUID: AgentAttachment] = [:]
        var inFlightAttachmentDownloads: [String: InFlightAttachmentDownload] = [:]
    }

    @ObservationIgnored private var st = InternalState()
    @ObservationIgnored private var client: AgentClient
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let sessionID: String
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let journalWriter: CoalescedJSONWriter<Document>
    @ObservationIgnored private let draftWriter: CoalescedJSONWriter<DraftSidecar>
    @ObservationIgnored private let outboxWriter: CoalescedJSONWriter<OutboxSidecar>

    private var tasksRevision: UInt64 { get { st.tasksRevision } set { st.tasksRevision = newValue } }
    private var backgroundWorkRevision: UInt64 { get { st.backgroundWorkRevision } set { st.backgroundWorkRevision = newValue } }

    #if DEBUG
    @ObservationIgnored public var journalWriteCount: Int { journalWriter.writeCount }
    @ObservationIgnored public var draftSidecarWriteCount: Int { draftWriter.writeCount }
    @ObservationIgnored public var outboxSidecarWriteCount: Int { outboxWriter.writeCount }
    @ObservationIgnored public private(set) var outboxAsyncOffMainPersistCount = 0
    #endif

    public var failure: String? {
        (connectionState == .ready ? [FailureSource.storage, .control, .delivery, .adoption, .discovery, .synchronization] : [.storage, .control, .delivery]).compactMap { failures[$0] }.first
    }
    private var serverIsThrottling: Bool { st.serverRetryNotBefore.map { now() < $0 } ?? false }
    public var acknowledgedReadSequence: Int { st.visibleReadSeq }
    public var canContactServer: Bool { connectionState != .authenticationRequired }
    public var isObserving: Bool { observing != nil }
    public var supportsChatFeedback: Bool { conversation?.capabilities.chatFeedback == true }
    public var hasOlderMessages: Bool { olderMessagesBefore != nil }
    public var hasPendingTask: Bool { tasks.contains(where: \.isPending) }
    public var waitingForReply: Bool { resolveTaskActivity().waitingForReply }
    public var hasActiveTask: Bool { resolveTaskActivity().hasActiveTask }
    public var hasPendingOutboxDelivery: Bool { tasks.contains(where: Self.isEligibleForOutboxDelivery) }
    public var hasActiveOutboxUpload: Bool { !activeOutboxSubmissions.isEmpty || !pendingAttachmentUploads.isEmpty || !pendingMessagePosts.isEmpty }
    public var hasPendingNotificationCatchUp: Bool { pendingNotification != nil }
    public var hasActiveNotificationCatchUp: Bool { activeInboxSync?.isNotification == true || st.loadingOlderMessagesForNotification }
    public var chatEntryReady: Bool { lastSeenMessageSequence != nil && initialMessagesSynced }
    public var activeProviderNotice: ProviderServiceNotice? { providerNotice.flatMap { dismissedProviderNoticeIDs.contains($0.id) ? nil : $0 } }
    public var interruptedTask: RemoteTask? { tasks.first { $0.run != nil && !$0.isFinished && $0.lastError != nil } }
    public var firstUnreadMessageID: String? { lastSeenMessageSequence.flatMap { w in messages.first { isUnreadAssistantMessage($0, after: w) }?.id } }
    public var hasPendingForegroundChatSync: Bool {
        !initialMessagesSynced || hasPendingNotificationCatchUp || activeInboxSync != nil
            || (staleSubscriptionEpoch.map { subscriptionReadyEpoch <= $0 } ?? false)
            || (subscription != nil && subscription?.isConnected != true)
    }
    public var connectionMessage: String? {
        switch connectionState {
        case .ready: nil
        case .retrying: String(localized: "正在连接 Mac")
        case .authenticationRequired: String(localized: "配对已失效")
        case .unavailable: String(localized: "暂时无法同步")
        }
    }
    private var sharedSessionID: String { "momo-main-" + connection.assistantID.uuidString.lowercased() }
    private var supportsCursorPagination: Bool { conversation?.capabilities.conversationEvents == true }
    private var deltaSnapshotAfterSeq: Int? { (conversation?.capabilities.snapshotDelta == true && eventCursor != nil && messageCursor > 0 && !messages.isEmpty) ? messageCursor : nil }
    private var needsCapabilityContractRefresh: Bool {
        lastSeenMessageSequence == nil || conversation?.capabilities.messageIdempotency == nil || conversation?.capabilities.conversationEvents == nil || conversation?.capabilities.domainEvents == nil
            || (!st.conversationCapabilitiesProbed && (conversation?.capabilities.chatFeedback == nil || conversation?.capabilities.snapshotDelta == nil || conversation?.capabilities.messageReplies == nil || conversation?.capabilities.resumableAttachmentUpload == nil))
    }

    public init(file: URL, connection: AgentConnection, client: AgentClient, now: @escaping () -> Date = Date.init) throws {
        self.file = file; self.connection = connection; self.client = client; self.now = now
        self.journalWriter = CoalescedJSONWriter(file: file, label: "app.momoagent.journal-writer")
        self.draftWriter = CoalescedJSONWriter(file: file.appendingPathExtension("draft"), label: "app.momoagent.draft-writer")
        self.outboxWriter = CoalescedJSONWriter(file: file.appendingPathExtension("outbox"), label: "app.momoagent.outbox-writer") {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else { throw CocoaError(.fileWriteUnknown) }
        }
        if FileManager.default.fileExists(atPath: file.path) {
            var raw = try Data(contentsOf: file), migratedLegacyPrefix = false
            if let text = String(data: raw, encoding: .utf8),
               ["\"wml-", "\"run_wml_", "\"wml_completion_", "\"mcp__wml_computer__", "watchmylife://source/"].contains(where: text.contains) {
                raw = Data(text.replacingOccurrences(of: "\"wml-", with: "\"momo-")
                    .replacingOccurrences(of: "\"run_wml_", with: "\"run_momo_")
                    .replacingOccurrences(of: "\"wml_completion_", with: "\"momo_completion_")
                    .replacingOccurrences(of: "\"mcp__wml_computer__", with: "\"mcp__momo_computer__")
                    .replacingOccurrences(of: "watchmylife://source/", with: "momoagent://source/").utf8)
                migratedLegacyPrefix = true
            }
            let saved = try JSONDecoder().decode(Document.self, from: raw)
            let allowedMain = "momo-main-" + connection.assistantID.uuidString.lowercased()
            guard [1, 2].contains(saved.schemaVersion), saved.connection.hasSameIdentity(as: connection), !saved.sessionID.isEmpty,
                  Set(saved.tasks.map(\.id)).count == saved.tasks.count,
                  saved.tasks.allSatisfy({ $0.sessionID == saved.sessionID || $0.sessionID == allowedMain }) else { throw StoreError.invalidJournal }

            var rTasks = saved.tasks, rDraft = saved.draft, rDraftRev = saved.draftRevision ?? 0, rDraftAtts = saved.draftAttachments ?? []
            var rDraftReplyTo = saved.draftReplyTo, rSteer = saved.steeringTarget, rMsgs = saved.messages ?? []
            var rMsgCursor = saved.messageCursor ?? 0, rEvCursor = saved.eventCursor, rRuns = saved.sharedRuns ?? []
            var rOutboxRev = saved.outboxRevision ?? 0, dirtyTasks: [UUID: UInt64] = [:], dirtyMsgs: [String: UInt64] = [:]
            var dirtyRunsRev: UInt64 = 0, needsConsolidation = false

            if FileManager.default.fileExists(atPath: outboxWriter.file.path),
               let oData = try? Data(contentsOf: outboxWriter.file),
               let o = try? JSONDecoder().decode(OutboxSidecar.self, from: oData),
               o.revision > rOutboxRev, o.tasks.allSatisfy({ $0.sessionID == saved.sessionID || $0.sessionID == allowedMain }) {
                var tIdx = Dictionary(rTasks.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
                for t in o.tasks {
                    if let i = tIdx[t.id] { rTasks[i] = t } else { tIdx[t.id] = rTasks.count; rTasks.append(t) }
                    dirtyTasks[t.id] = o.revision
                }
                if !o.deltaMessages.isEmpty {
                    var mIdx = Dictionary(rMsgs.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
                    for m in o.deltaMessages {
                        if let i = mIdx[m.id] { rMsgs[i] = m } else { mIdx[m.id] = rMsgs.count; rMsgs.append(m) }
                        dirtyMsgs[m.id] = o.revision
                    }
                    rMsgs.sort { $0.seq < $1.seq }
                }
                if o.hasEventCursor { rEvCursor = o.eventCursor }
                if o.hasMessageCursor, let c = o.messageCursor { rMsgCursor = max(rMsgCursor, c) }
                if let runs = o.sharedRuns { rRuns = runs; dirtyRunsRev = o.revision }
                if o.draftRevision >= rDraftRev {
                    rDraft = o.draft; rDraftRev = o.draftRevision; rDraftAtts = o.draftAttachments
                    rDraftReplyTo = o.draftReplyTo; rSteer = o.steeringTarget
                }
                rOutboxRev = o.revision; needsConsolidation = true
            }
            if FileManager.default.fileExists(atPath: draftWriter.file.path),
               let dData = try? Data(contentsOf: draftWriter.file),
               let d = try? JSONDecoder().decode(DraftSidecar.self, from: dData), d.revision > rDraftRev {
                rDraft = d.draft; rDraftRev = d.revision
            }
            sessionID = saved.sessionID; tasks = rTasks; draft = rDraft
            st.draftRevision = rDraftRev; draftWriter.seedCommittedRevision(rDraftRev)
            st.outboxRevision = rOutboxRev; outboxWriter.seedCommittedRevision(rOutboxRev)
            st.dirtyTaskRevisions = dirtyTasks; st.dirtyMessageRevisions = dirtyMsgs; st.dirtySharedRunsOutboxRev = dirtyRunsRev
            if needsConsolidation { st.journalDirty = true }

            let legacyRefMsgs: Set<String> = ["Mac 端尚不支持录音引用，请更新 Mac 上的 MoMo Agent 后重试。", StoreError.unsupportedRecordingReferences.localizedDescription]
            for i in tasks.indices where tasks[i].deliveryFailure == nil && tasks[i].needsReview && tasks[i].firstAttemptAt == nil && tasks[i].lastError.map(legacyRefMsgs.contains) == true {
                tasks[i].deliveryFailure = .macUpgradeRequired
            }
            var compactedOnInit = false
            for i in tasks.indices where tasks[i].needsReview && tasks[i].isFinished && tasks[i].run?.status != "not_applied" {
                tasks[i].needsReview = false; compactedOnInit = true; st.journalDirty = true
            }
            draftAttachments = rDraftAtts; draftReplyTo = rDraftReplyTo
            steeringTarget = (rDraft.isEmpty && rDraftAtts.isEmpty) ? nil : rSteer
            pendingCancellations = saved.pendingCancellations ?? [:]; pendingReports = saved.pendingReports ?? [:]
            var rRecovered = saved.recoveredSupplements ?? [], rOlderBefore = saved.olderMessagesBefore
            let rBgWork = saved.backgroundWork ?? []
            if saved.conversation?.capabilities.conversationEvents == true {
                if rMsgs.count > Self.persistedHotTailLimit {
                    let trimmed = Self.trimToHotTail(messages: rMsgs, tasks: tasks, recoveredSupplements: &rRecovered, existingOlderBefore: rOlderBefore, limit: Self.persistedHotTailLimit)
                    if trimmed.messages.count < rMsgs.count { rMsgs = trimmed.messages; tasks = trimmed.tasks; rOlderBefore = trimmed.olderMessagesBefore; compactedOnInit = true; st.journalDirty = true }
                }
                let pruned = Self.pruneSharedRuns(rRuns, messages: rMsgs, tasks: tasks, backgroundWork: rBgWork, steeringTarget: steeringTarget, pendingCancellations: pendingCancellations)
                if pruned.count < rRuns.count { rRuns = pruned; compactedOnInit = true; st.journalDirty = true }
            }
            recoveredSupplements = rRecovered; conversation = saved.conversation; messages = rMsgs; messageCursor = rMsgCursor
            lastSeenMessageSequence = saved.lastSeenMessageSequence; st.historyBadgeBaselineSeq = saved.historyBadgeBaselineSeq
            eventCursor = rEvCursor; olderMessagesBefore = rOlderBefore; st.snapshotRunsBefore = saved.snapshotRunsBefore
            sharedRuns = rRuns; backgroundWork = rBgWork; attentionWork = saved.attentionWork ?? saved.workOverview?.attention ?? []; workOverview = saved.workOverview
            messageFeedback = saved.messageFeedback ?? [:]; choiceStates = saved.choiceStates ?? [:]; feedbackServerTs = saved.feedbackServerTs
            guard eventCursor.map({ $0 >= 0 }) ?? true else { throw StoreError.invalidJournal }
            if migratedLegacyPrefix { try persist(tasks: tasks, draft: draft) } else if compactedOnInit { scheduleCheckpointSave() }
        } else {
            sessionID = "momo-" + UUID().uuidString.lowercased(); tasks = []; draft = ""
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try persist(tasks: [], draft: "")
        }
        syncHasDraftContent(); syncIsEmpty(); syncUnreadMessageCount()
    }

    public func dismissProviderNotice(_ id: String? = nil) {
        guard let target = id ?? providerNotice?.id, !dismissedProviderNoticeIDs.contains(target) else { return }
        dismissedProviderNoticeIDs = Array((dismissedProviderNoticeIDs + [target]).suffix(32))
        UserDefaults.standard.set(dismissedProviderNoticeIDs, forKey: "MoMoDismissedProviderNoticeIDs")
    }
    public func clearProviderNotice() { providerNotice = nil }
    public func isControlInFlight(_ key: String) -> Bool { controlsInFlight.contains(key) }
    public func title(for run: AgentRun) -> String { run.title ?? messages.first { $0.runID == run.runID && $0.role == "user" }?.content ?? String(localized: "任务") }
    public func canSteer(_ run: AgentRun) -> Bool {
        run.status == "running" && run.pendingControls?.isEmpty != false && run.waitReason == nil && run.cancelRequested != true && run.executionGeneration != nil && run.workID != nil
    }

    @discardableResult public func restoreAsNewMessage(_ task: RemoteTask) -> Bool {
        guard draft.isEmpty, draftAttachments.isEmpty, draftReplyTo == nil, let current = tasks.first(where: { $0.id == task.id }), current.deliveryFailed else { return false }
        let oldTarget = steeringTarget; var updated = tasks; var dirtyIDs: [UUID] = []
        if let i = updated.firstIndex(where: { $0.id == task.id }) { updated[i].steeringRecovered = true; updated[i].needsReview = false; dirtyIDs.append(updated[i].id) }
        let atts = (current.attachments ?? []).filter { current.deliveryFailure != .recordingReferenceChanged || $0.recording == nil }
        do {
            try persistOutbox(tasks: updated, draft: current.input, draftAttachments: atts, draftReplyTo: .some(current.replyTo), steeringTarget: nil, dirtyTaskIDs: dirtyIDs)
            clearAttachmentUploadStates(for: current.id)
            steeringTarget = nil; tasks = updated; draft = current.input; draftAttachments = atts; draftReplyTo = current.replyTo; draftExternalRevision &+= 1
            return true
        } catch { steeringTarget = oldTarget; failures[.storage] = error.localizedDescription; return false }
    }

    @discardableResult public func reselectRecording(id: UUID) throws -> Bool {
        guard let task = tasks.first(where: { $0.id == id }), task.deliveryFailure == .recordingReferenceChanged, task.deliveryFailed else { return false }
        guard draft.isEmpty, draftAttachments.isEmpty, draftReplyTo == nil else { throw StoreError.draftOccupied }
        return restoreAsNewMessage(task)
    }

    public var rejectedSharedSupplements: [ConversationMessage] {
        messages.filter { m in m.deliveryState == "not_applied" && !recoveredSupplements.contains(m.id) && !tasks.contains { $0.id == m.operationID && $0.steeringRecovered == true } }
    }

    @discardableResult public func restoreAsNewMessage(_ message: ConversationMessage) -> Bool {
        guard draft.isEmpty, draftAttachments.isEmpty, draftReplyTo == nil, let current = rejectedSharedSupplements.first(where: { $0.id == message.id }) else { return false }
        let oldTarget = steeringTarget, oldReply = draftReplyTo
        steeringTarget = nil; draftReplyTo = current.replyTo; recoveredSupplements.insert(current.id)
        var updated = tasks
        if let i = updated.firstIndex(where: { $0.id == current.operationID }) { updated[i].steeringRecovered = true; updated[i].needsReview = false }
        do { try persist(tasks: updated, draft: current.content); tasks = updated; draft = current.content; draftExternalRevision &+= 1; return true }
        catch { recoveredSupplements.remove(current.id); steeringTarget = oldTarget; draftReplyTo = oldReply; return false }
    }

    private func isUnreadAssistantMessage(_ m: ConversationMessage, after watermark: Int) -> Bool { m.seq > watermark && m.sourceSession == nil && m.role == "assistant" }
    private func syncIsEmpty() { let next = tasks.isEmpty && messages.isEmpty; if isEmpty != next { isEmpty = next } }
    private func syncHasDraftContent() { let next = !draftAttachments.isEmpty || draft.contains { !$0.isWhitespace && !$0.isNewline }; if hasDraftContent != next { hasDraftContent = next } }
    private func notifyForegroundChatSyncChangedIfNeeded() { let a = hasPendingForegroundChatSync; if st.lastNotifiedForegroundChatSync != a { st.lastNotifiedForegroundChatSync = a; onForegroundChatSyncChanged?(a) } }
    private func notifyOutboxUploadActivityIfChanged() { let a = hasActiveOutboxUpload; if a != st.lastNotifiedOutboxUploadActive { st.lastNotifiedOutboxUploadActive = a; onOutboxUploadActivityChanged?(a) } }

    private func syncUnreadMessageCount() {
        let next = lastSeenMessageSequence.map { l in let w = max(l, st.historyBadgeBaselineSeq ?? 0); return messages.reduce(into: 0) { if isUnreadAssistantMessage($1, after: w) { $0 += 1 } } } ?? 0
        if unreadMessageCount != next { unreadMessageCount = next }
    }

    private func commitUnreadState() {
        if st.needsHistoryBadgeBaseline && initialMessagesSynced {
            st.needsHistoryBadgeBaseline = false
            let maxShared = messages.filter { $0.sourceSession == nil }.map(\.seq).max() ?? 0
            if maxShared > 0 { st.historyBadgeBaselineSeq = maxShared; scheduleCheckpointSave() }
        }
        syncUnreadMessageCount()
        let cur = (count: unreadMessageCount, synced: initialMessagesSynced)
        if st.lastNotifiedUnreadState?.count != cur.count || st.lastNotifiedUnreadState?.synced != cur.synced {
            st.lastNotifiedUnreadState = cur; onUnreadStateChanged?(cur.count, cur.synced)
        }
    }

    public var displayMessages: [ConversationMessage] {
        _ = messages.count; _ = sharedRuns.count
        if let c = st.cachedDisplayMessages, c.revision == displayMessagesRevision { return c.items }
        let ordered = messages.sorted { ($0.sourceSession == nil) != ($1.sourceSession == nil) ? $0.sourceSession != nil : $0.seq < $1.seq }
        let failures = sharedRuns.filter { ["failed", "cancelled", "interrupted"].contains($0.status) }
        let byRun = Dictionary(failures.map { ($0.runID, $0) }, uniquingKeysWith: { _, last in last })
        var lastMsg: [String: String] = [:]
        for r in ordered { if let run = r.runID { lastMsg[run] = r.id } }
        var out: [ConversationMessage] = []; out.reserveCapacity(ordered.count + failures.count)
        for r in ordered {
            out.append(r)
            if r.deliveryState == "not_applied" {
                out.append(ConversationMessage(id: "delivery-" + r.id, seq: r.seq, role: "system", content: String(localized: "这条补充未应用。"), createdAt: r.createdAt, operationID: nil, runID: nil))
            }
            if let id = r.runID, lastMsg[id] == r.id, let run = byRun[id] {
                let text = run.status == "failed" ? String(localized: "这次请求未完成。") + (run.error.map { "\n" + $0 } ?? "") : String(localized: "已停止。")
                out.append(ConversationMessage(id: "run-status-" + run.runID, seq: r.seq, role: "system", content: text, createdAt: r.createdAt, operationID: nil, runID: run.runID, sourceSession: r.sourceSession))
            }
        }
        st.cachedDisplayMessages = (displayMessagesRevision, out)
        return out
    }

    private func resolveTaskActivity() -> (waitingForReply: Bool, hasActiveTask: Bool) {
        _ = tasks.count; _ = messages.count; _ = sharedRuns.count; _ = backgroundWork.count
        if let c = st.cachedTaskActivity, c.tasksRev == tasksRevision, c.displayRev == displayMessagesRevision, c.workRev == backgroundWorkRevision {
            return (c.waiting, c.active)
        }
        var firstRunByOp: [UUID: String] = [:], opIDs = Set<UUID>(), runIDs = Set<String>(), asstRuns = Set<String>(), lastUserByRun: [String: Int] = [:]
        var lastUserSeq = 0, lastAsstSeq = 0
        for m in messages {
            if let op = m.operationID { opIDs.insert(op); if firstRunByOp[op] == nil, let rid = m.runID { firstRunByOp[op] = rid } }
            if let rid = m.runID { runIDs.insert(rid); if m.role == "assistant" { asstRuns.insert(rid) } else if m.role == "user" { lastUserByRun[rid] = m.seq } }
            if m.role == "user" { lastUserSeq = max(lastUserSeq, m.seq) } else if m.role == "assistant" { lastAsstSeq = m.seq }
        }
        let sharedByID = Dictionary(sharedRuns.map { ($0.runID, $0) }, uniquingKeysWith: { a, _ in a })
        var liveWorkIDs = Set<String>(), liveOriginRuns = Set<String>()
        for w in backgroundWork where w.isPending && !(w.state == "cancelled" && w.reportState == "cancelled") {
            if let wid = w.workID { liveWorkIDs.insert(wid) }; if let o = w.originRunID { liveOriginRuns.insert(o) }
        }
        func isPacing(_ r: AgentRun?) -> Bool {
            guard let r, r.waitReason == "segmented_reply", ["started", "queued", "running"].contains(r.status), r.pendingControls?.isEmpty != false else { return false }
            return lastUserByRun[r.runID].map { lastUserSeq <= $0 } ?? true
        }
        func isSuperseded(_ r: AgentRun) -> Bool {
            guard r.pendingControls?.isEmpty != false, !["computer", "computer_human"].contains(r.waitReason ?? ""), !isPacing(r),
                  !(r.workID.map(liveWorkIDs.contains) ?? false), !liveOriginRuns.contains(r.runID) else { return false }
            return lastUserByRun[r.runID].map { lastAsstSeq > $0 } ?? false
        }
        var taskRunIDs = Set<String>(), waiting = false, active = false
        for t in tasks {
            if let rid = t.run?.runID { taskRunIDs.insert(rid) }
            if !active, t.isPending, !t.needsReview, t.lastError == nil, t.run?.pendingControls?.isEmpty != false {
                if t.run.map({ !isSuperseded($0) }) ?? true { active = true }
            }
            if !waiting, !t.needsReview, !t.stopRequested, t.lastError == nil, t.steeringRecovered != true, let rid = t.run?.runID ?? firstRunByOp[t.id] {
                let r = t.run?.isTerminal == true ? t.run : (sharedByID[rid] ?? t.run)
                if (!asstRuns.contains(rid) || isPacing(r)), r?.pendingControls?.isEmpty != false {
                    if opIDs.contains(t.id) || runIDs.contains(rid) {
                        if r?.status == "completed" { if t.run?.status != "completed" || t.run?.output?.isEmpty == false || t.reply?.messages.isEmpty == false { waiting = true } }
                        else if r.map({ ["started", "queued", "running"].contains($0.status) }) ?? true { waiting = true }
                    } else if t.isAwaitingReply && (r.map({ ["started", "queued", "running"].contains($0.status) }) ?? true) { waiting = true }
                }
            }
        }
        if !waiting || !active {
            for r in sharedRuns where ["queued", "running"].contains(r.status) && r.pendingControls?.isEmpty != false && !isSuperseded(r) {
                active = true
                if !waiting && ((!taskRunIDs.contains(r.runID) && !asstRuns.contains(r.runID)) || isPacing(r)) { waiting = true }
                if waiting && active { break }
            }
        }
        st.cachedTaskActivity = (tasksRevision, displayMessagesRevision, backgroundWorkRevision, waiting, active)
        return (waiting, active)
    }

    public func isSupersededHistoricalRun(_ run: AgentRun) -> Bool {
        guard run.pendingControls?.isEmpty != false, !["computer", "computer_human"].contains(run.waitReason ?? "") else { return false }
        if backgroundWork.contains(where: { $0.isPending && !($0.state == "cancelled" && $0.reportState == "cancelled") && ((run.workID != nil && $0.workID == run.workID) || $0.originRunID == run.runID) }) { return false }
        guard let u = messages.last(where: { $0.role == "user" && $0.runID == run.runID }) else { return false }
        let lastU = messages.last(where: { $0.role == "user" })?.seq ?? 0
        if run.waitReason == "segmented_reply", ["started", "queued", "running"].contains(run.status), lastU <= u.seq { return false }
        return (messages.last(where: { $0.role == "assistant" })?.seq ?? 0) > u.seq
    }

    public func setSteeringTarget(_ run: AgentRun?) {
        do { try persistOutbox(tasks: tasks, draft: draft, steeringTarget: run); steeringTarget = run }
        catch { failures[.storage] = error.localizedDescription }
    }

    public func setDraft(_ text: String, fromUserTyping: Bool = false) {
        guard draft != text || st.draftDirty else { return }
        if draft != text { st.draftRevision &+= 1 }
        draft = text
        if !fromUserTyping { draftExternalRevision &+= 1 }
        st.draftDirty = true; draftSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { guard let self else { return }; self.draftSaveWorkItem = nil; if self.st.draftDirty { self.persistDraftInBackground() } }
        }
        draftSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300), execute: item)
    }

    public func prefillDraftAndFocus(_ text: String) { setDraft(text, fromUserTyping: false); composerFocusRevision &+= 1 }
    public func requestComposerFocus() { composerFocusRevision &+= 1 }
    public func requestMessageFocus(_ messageID: String) {
        let trimmed = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let reqID = UUID().uuidString
        pendingMessageFocus = (requestID: reqID, messageID: trimmed)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            if self?.pendingMessageFocus?.requestID == reqID {
                self?.pendingMessageFocus = nil
            }
        }
    }
    public func clearMessageFocus() { pendingMessageFocus = nil }

    public func beginReply(to reference: ChatReplyReference, focusComposer: Bool = true) {
        guard reference.isValid else { return }
        do { try persistOutbox(tasks: tasks, draft: draft, draftReplyTo: .some(reference), asyncOffMain: true); draftReplyTo = reference; if focusComposer { composerFocusRevision &+= 1 } }
        catch { failures[.storage] = error.localizedDescription }
    }

    public func cancelReply() {
        guard draftReplyTo != nil else { return }
        do { try persistOutbox(tasks: tasks, draft: draft, draftReplyTo: .some(nil), asyncOffMain: true); draftReplyTo = nil }
        catch { failures[.storage] = error.localizedDescription }
    }

    private func persistDraftInBackground() {
        let cur = draft, rev = st.draftRevision
        draftSaveWorkItem?.cancel(); draftSaveWorkItem = nil; st.draftDirty = false
        draftWriter.stage(DraftSidecar(draft: cur, revision: rev), revision: rev)
        draftWriter.scheduleBackgroundDrain { [weak self] _, rev, err in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let err { self.failures[.storage] = err.localizedDescription }
                else if rev >= self.st.draftRevision, self.failures[.storage] != nil { self.failures[.storage] = nil }
            }
        }
    }

    public func flushDraft() {
        draftSaveWorkItem?.cancel(); draftSaveWorkItem = nil
        do {
            if st.draftDirty { try draftWriter.writeSync(DraftSidecar(draft: draft, revision: st.draftRevision), revision: st.draftRevision); st.draftDirty = false }
            else { try draftWriter.flushStagedIfNeeded() }
            if failures[.storage] != nil { failures[.storage] = nil }
        } catch { failures[.storage] = error.localizedDescription }
    }

    private func scheduleCheckpointSave() {
        st.journalDirty = true
        guard st.checkpointSaveTask == nil else { return }
        st.checkpointSaveTask = Task { @MainActor [weak self] in
            guard (try? await Task.sleep(for: .milliseconds(1500))) != nil, let self else { return }
            self.st.checkpointSaveTask = nil
            if self.st.journalDirty { self.persistInBackground() }
        }
    }

    private func flushPendingPersistence() {
        draftSaveWorkItem?.cancel(); draftSaveWorkItem = nil; st.checkpointSaveTask?.cancel(); st.checkpointSaveTask = nil
        do {
            if st.journalDirty { try persist(tasks: tasks, draft: draft) }
            else {
                try journalWriter.flushStagedIfNeeded(); try outboxWriter.flushStagedIfNeeded()
                if st.draftDirty { try draftWriter.writeSync(DraftSidecar(draft: draft, revision: st.draftRevision), revision: st.draftRevision); st.draftDirty = false }
                else { try draftWriter.flushStagedIfNeeded() }
            }
        } catch { failures[.storage] = error.localizedDescription }
    }

    public func addAttachments(_ additions: [AgentAttachment]) throws {
        let combined = draftAttachments + additions; try AgentAttachment.validate(combined)
        try persistOutbox(tasks: tasks, draft: draft, draftAttachments: combined)
        draftAttachments = combined; failures[.storage] = nil
    }

    public func addAttachmentsAsync(_ additions: [AgentAttachment]) async throws {
        let starting = draftAttachments, combined = starting + additions; try AgentAttachment.validate(combined)
        let gen = st.lifetime, prevRev = st.outboxRevision
        st.outboxRevision &+= 1; let nextRev = st.outboxRevision
        let sidecar = makeOutboxSidecar(revision: nextRev, draft: draft, draftRev: st.draftRevision, attachments: combined, replyTo: draftReplyTo, steering: (draft.isEmpty && combined.isEmpty) ? nil : steeringTarget, tasks: tasks, includeCursors: false)
        do {
            try await outboxWriter.writeOffMain(sidecar, revision: nextRev)
            guard st.lifetime == gen else { return }
            draftWriter.clearIfNotNewer(than: sidecar.draftRevision)
            if st.draftRevision == sidecar.draftRevision { draftSaveWorkItem?.cancel(); draftSaveWorkItem = nil; st.draftDirty = false }
            let merged = draftAttachments == starting ? combined : (draftAttachments + additions)
            if merged != combined { try AgentAttachment.validate(merged) }
            draftAttachments = merged
            if st.outboxRevision != nextRev || merged != combined { try persistOutbox(tasks: tasks, draft: draft, draftAttachments: merged, asyncOffMain: true) }
            failures[.storage] = nil; scheduleCheckpointSave()
        } catch {
            if st.lifetime == gen { if st.outboxRevision == nextRev { st.outboxRevision = prevRev }; failures[.storage] = error.localizedDescription }
            throw error
        }
    }

    public func setRecordingAttachment(_ attachment: AgentAttachment, replacingDraft: String? = nil) throws {
        guard attachment.recording != nil else { throw AttachmentError.invalid }
        let updated = draftAttachments.filter { $0.recording == nil } + [attachment], text = replacingDraft ?? draft
        try AgentAttachment.validate(updated)
        try persistOutbox(tasks: tasks, draft: text, draftAttachments: updated)
        draft = text; draftExternalRevision &+= 1; draftAttachments = updated
    }

    public func removeAttachment(_ id: UUID) {
        let updated = draftAttachments.filter { $0.id != id }
        do { try persistOutbox(tasks: tasks, draft: draft, draftAttachments: updated); draftAttachments = updated }
        catch { failures[.storage] = error.localizedDescription }
    }

    public func attachment(id: UUID) -> AgentAttachment? {
        draftAttachments.first { $0.id == id }
            ?? tasks.lazy.compactMap { $0.attachments?.first { $0.id == id } }.first
            ?? messages.lazy.compactMap { $0.attachments?.first { $0.id == id } }.first
            ?? st.cachedWorkAttachments[id]
    }

    public func resolveAttachment(_ attachment: AgentAttachment) async throws -> AgentAttachment {
        guard attachment.needsRemotePayload, let digest = attachment.assetSHA256 else { return attachment }
        guard Self.isValidSHA256(digest) else { throw AgentClientError.invalidInput }
        if let cached = await Self.readCachedAttachment(sha256: digest) { return attachment.withResolvedPayload(cached) }
        let fetched = try await request { [client] in try await client.conversationAttachment(sha256: digest) }
        guard Self.sha256Hex(fetched) == digest else { throw AgentClientError.invalidResponse }
        await Self.writeCachedAttachment(fetched, sha256: digest)
        return attachment.withResolvedPayload(fetched)
    }

    public func streamConversationAttachment(sha256: String, range: ClosedRange<Int64>? = nil) async throws -> AgentByteStream {
        try await request { [client] in try await client.streamConversationAttachment(sha256: sha256, range: range) }
    }

    public func cachedAttachmentFileURL(sha256: String, filename: String) async -> URL? {
        guard Self.isValidSHA256(sha256) else { return nil }
        return await Self.cachedLinkedFileURL(sha256: sha256, filename: filename)
    }

    public func resolveAttachmentFileURL(_ attachment: AgentAttachment, filename: String? = nil) async throws -> URL {
        guard let digest = attachment.assetSHA256, Self.isValidSHA256(digest) else {
            throw AgentClientError.invalidInput
        }
        let targetName = filename ?? attachment.name
        if let existing = await Self.cachedLinkedFileURL(sha256: digest, filename: targetName) {
            return existing
        }
        try await ensureRawAttachmentCached(sha256: digest)
        guard let linked = await Self.cachedLinkedFileURL(sha256: digest, filename: targetName, verifyDigest: false) else {
            throw AgentClientError.invalidResponse
        }
        return linked
    }

    private func ensureRawAttachmentCached(sha256 digest: String) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if var existing = st.inFlightAttachmentDownloads[digest] {
                    existing.waiters[waiterID] = continuation
                    st.inFlightAttachmentDownloads[digest] = existing
                    return
                }
                let downloadTask = Task<Void, Never> { [weak self] in
                    let result: Result<Void, Error>
                    do {
                        guard let self else { throw CancellationError() }
                        let stream = try await self.streamConversationAttachment(sha256: digest, range: nil)
                        guard stream.status == 200 else {
                            stream.cancel()
                            throw AgentClientError.invalidResponse
                        }
                        try await Self.persistStreamedAttachmentToCache(stream: stream, sha256: digest)
                        result = .success(())
                    } catch {
                        result = .failure(error)
                    }
                    self?.finishRawAttachmentDownload(sha256: digest, result: result)
                }
                st.inFlightAttachmentDownloads[digest] = InFlightAttachmentDownload(
                    task: downloadTask,
                    waiters: [waiterID: continuation]
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelRawAttachmentDownloadWaiter(sha256: digest, waiterID: waiterID)
            }
        }
    }

    private func finishRawAttachmentDownload(sha256 digest: String, result: Result<Void, Error>) {
        guard let entry = st.inFlightAttachmentDownloads.removeValue(forKey: digest) else { return }
        for continuation in entry.waiters.values {
            continuation.resume(with: result)
        }
    }

    private func cancelRawAttachmentDownloadWaiter(sha256 digest: String, waiterID: UUID) {
        guard var entry = st.inFlightAttachmentDownloads[digest],
              let continuation = entry.waiters.removeValue(forKey: waiterID) else { return }
        if entry.waiters.isEmpty {
            st.inFlightAttachmentDownloads.removeValue(forKey: digest)
            entry.task.cancel()
        } else {
            st.inFlightAttachmentDownloads[digest] = entry
        }
        continuation.resume(throwing: CancellationError())
    }

    private nonisolated static func persistStreamedAttachmentToCache(stream: AgentByteStream, sha256 digest: String) async throws {
        let worker = Task.detached(priority: .utility) {
            guard var dir = attachmentCacheDirectory() else {
                stream.cancel()
                throw AgentClientError.invalidResponse
            }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues(); values.isExcludedFromBackup = true; try? dir.setResourceValues(values)
            let tempURL = dir.appendingPathComponent(".download-\(UUID().uuidString.lowercased())", isDirectory: false)
            guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
                stream.cancel()
                throw AgentClientError.invalidResponse
            }
            var handle: FileHandle?
            var hasher = SHA256()
            var totalBytes = 0
            do {
                let opened = try FileHandle(forWritingTo: tempURL)
                handle = opened
                for try await chunk in stream.chunks {
                    try Task.checkCancellation()
                    guard totalBytes + chunk.count <= AgentClient.maxAttachmentDownloadBytes else {
                        throw AgentClientError.responseTooLarge
                    }
                    if !chunk.isEmpty {
                        hasher.update(data: chunk)
                        try opened.write(contentsOf: chunk)
                        totalBytes += chunk.count
                    }
                }
                try opened.close()
                handle = nil
            } catch {
                stream.cancel()
                try? handle?.close()
                try? FileManager.default.removeItem(at: tempURL)
                throw error
            }
            let actualDigest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard totalBytes > 0, actualDigest == digest else {
                try? FileManager.default.removeItem(at: tempURL)
                throw AgentClientError.invalidResponse
            }
            let target = dir.appendingPathComponent(digest, isDirectory: false)
            if !FileManager.default.fileExists(atPath: target.path) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("files", isDirectory: true).appendingPathComponent(digest, isDirectory: true))
                try? FileManager.default.moveItem(at: tempURL, to: target)
            }
            try? FileManager.default.removeItem(at: tempURL)
        }
        try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            stream.cancel()
            worker.cancel()
        }
    }

    private nonisolated static func linkCachedFile(in dir: URL, sha256: String, filename: String) -> URL? {
        let rawFile = dir.appendingPathComponent(sha256, isDirectory: false)
        guard FileManager.default.fileExists(atPath: rawFile.path) else { return nil }
        let linkDir = dir.appendingPathComponent("files", isDirectory: true).appendingPathComponent(sha256, isDirectory: true)
        try? FileManager.default.createDirectory(at: linkDir, withIntermediateDirectories: true)
        let linkURL = linkDir.appendingPathComponent(sanitizedCacheFilename(filename), isDirectory: false)
        if FileManager.default.fileExists(atPath: linkURL.path) { return linkURL }
        do {
            try FileManager.default.linkItem(at: rawFile, to: linkURL)
            return linkURL
        } catch {
            if FileManager.default.fileExists(atPath: linkURL.path) { return linkURL }
            do {
                try FileManager.default.copyItem(at: rawFile, to: linkURL)
                return linkURL
            } catch {
                return FileManager.default.fileExists(atPath: linkURL.path) ? linkURL : nil
            }
        }
    }

    private nonisolated static func isValidSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
    private nonisolated static func sha256Hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private nonisolated static func sha256Hex(fileAt url: URL, maxBytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var total = 0
        while true {
            guard let chunk = try? handle.read(upToCount: 256 * 1024) else { return nil }
            if chunk.isEmpty { break }
            total += chunk.count
            if total > maxBytes { return nil }
            hasher.update(data: chunk)
        }
        guard total > 0 else { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private nonisolated static func sanitizedCacheFilename(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned.isEmpty || cleaned == "." || cleaned == "..") ? "attachment.bin" : cleaned
    }
    private nonisolated static func attachmentCacheDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MoMoAgent", isDirectory: true).appendingPathComponent("conversation-attachments-v1", isDirectory: true)
    }
    private nonisolated static func cachedLinkedFileURL(sha256: String, filename: String, verifyDigest: Bool = true) async -> URL? {
        await Task.detached(priority: .utility) {
            guard let dir = attachmentCacheDirectory() else { return nil }
            let rawFile = dir.appendingPathComponent(sha256, isDirectory: false)
            guard FileManager.default.fileExists(atPath: rawFile.path) else { return nil }
            if verifyDigest, sha256Hex(fileAt: rawFile, maxBytes: AgentClient.maxAttachmentDownloadBytes) != sha256 {
                try? FileManager.default.removeItem(at: rawFile)
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("files", isDirectory: true).appendingPathComponent(sha256, isDirectory: true))
                return nil
            }
            return linkCachedFile(in: dir, sha256: sha256, filename: filename)
        }.value
    }
    private nonisolated static func readCachedAttachment(sha256: String) async -> Data? {
        await Task.detached(priority: .utility) {
            guard let dir = attachmentCacheDirectory() else { return nil }
            let f = dir.appendingPathComponent(sha256, isDirectory: false)
            guard let d = try? Data(contentsOf: f, options: .mappedIfSafe), !d.isEmpty, d.count <= AgentClient.maxAttachmentDownloadBytes, sha256Hex(d) == sha256 else {
                try? FileManager.default.removeItem(at: f)
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("files", isDirectory: true).appendingPathComponent(sha256, isDirectory: true))
                return nil
            }
            return d
        }.value
    }
    private nonisolated static func writeCachedAttachment(_ data: Data, sha256: String) async {
        await Task.detached(priority: .utility) {
            guard var dir = attachmentCacheDirectory() else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var v = URLResourceValues(); v.isExcludedFromBackup = true; try? dir.setResourceValues(v)
            try? data.write(to: dir.appendingPathComponent(sha256, isDirectory: false), options: .atomic)
        }.value
    }

    @discardableResult public func enqueue() throws -> UUID { try enqueueMessage(draft, attachments: draftAttachments, consumingDraft: true) }
    @discardableResult public func enqueueIndependentMessage(_ text: String) throws -> UUID { try enqueueMessage(text, attachments: [], consumingDraft: false) }

    private func enqueueMessage(_ text: String, attachments: [AgentAttachment], consumingDraft: Bool) throws -> UUID {
        guard (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty), text.utf8.count <= 16_384 else { throw StoreError.invalidSubmission }
        if !attachments.isEmpty { try AgentAttachment.validate(attachments) }
        if case .blocked(_, let msg) = ContentSafetyGuard.evaluate(text: text, hasImageAttachments: attachments.contains { $0.kind == .image || $0.mediaType.lowercased().hasPrefix("image/") }) {
            throw StoreError.contentPolicyBlocked(msg)
        }
        let maxSeq = messages.lazy.filter { $0.sourceSession == nil }.map(\.seq).max()
        let anchorSeq: Int? = maxSeq.map { max(messageCursor, $0) } ?? (messageCursor > 0 ? messageCursor : (initialMessagesSynced ? 0 : nil))
        let replyTo = consumingDraft ? draftReplyTo : nil
        var task = RemoteTask(id: UUID(), sessionID: sharedSessionID, input: text, createdAt: now(), attachments: attachments.isEmpty ? nil : attachments, replyTo: replyTo, afterMessageSeq: anchorSeq)
        if consumingDraft && attachments.isEmpty && replyTo == nil {
            task.targetWorkID = steeringTarget?.workID; task.targetRunID = steeringTarget?.runID; task.targetGeneration = steeringTarget?.executionGeneration
        }
        let updated = tasks + [task]
        try persistOutbox(tasks: updated, draft: consumingDraft ? "" : draft, draftAttachments: consumingDraft ? [] : draftAttachments,
                          draftReplyTo: consumingDraft ? .some(nil) : nil, steeringTarget: consumingDraft ? nil : steeringTarget, dirtyTaskIDs: [task.id])
        tasks = updated
        markPendingVideoUploads(in: attachments, phase: .uploading)
        if consumingDraft { draft = ""; draftAttachments = []; draftReplyTo = nil; steeringTarget = nil; draftExternalRevision &+= 1 }
        if connectionState == .ready, canSubmitConcurrently(task) { st.freshUserTaskIDs.insert(task.id) }
        onUserMessageSent?()
        return task.id
    }

    public func foreground() {
        guard observing == nil, canContactServer else { return }
        initialMessagesSynced = false; st.replayHead = nil; confirmedInCurrentForeground = false; st.absorbedInitialStreamSocketFailure = false
        if !serverIsThrottling { st.connectionFailures = 0; nextConnectionAttempt = nil; if connectionState == .retrying { connectionState = .ready } }
        if connectionState == .unavailable { connectionState = .retrying; nextConnectionAttempt = nil }
        let id = UUID(); st.observationID = id
        observing = Task { [weak self] in
            await self?.discoverConversation(refreshContract: self?.needsCapabilityContractRefresh == true)
            if let self, !Task.isCancelled, !self.serverIsThrottling, let c = self.conversation, c.capabilities.conversationEvents != true {
                self.st.warming = Task { [client = self.client] in try? await client.warmSubmission() }
            }
            if self?.conversation?.capabilities.messageIdempotency == nil { _ = try? await self?.submissionCapabilities() }
            var first = true
            while !Task.isCancelled {
                guard let self else { return }
                self.startConversationSubscription(respectBackoff: !first); first = false
                await self.refresh()
                guard (try? await Task.sleep(for: .seconds(2))) != nil else { break }
            }
            if self?.st.observationID == id { self?.observing = nil }
        }
    }

    private static func isSettledForInboxCatchUp(_ run: AgentRun) -> Bool { run.isTerminal || run.status == "waiting_for_input" }
    private static func isEligibleForOutboxDelivery(_ task: RemoteTask) -> Bool {
        task.run == nil && task.steeringRecovered != true && !task.needsReview
            && (!task.deliveryFailed || task.backgroundMessageIDs != nil) && (task.backgroundMessageIDs == nil || task.firstAttemptAt != nil)
    }

    private func settlePendingNotification(_ outcome: NotificationCatchUpOutcome) {
        let cb = pendingNotification?.onSettled; pendingNotification?.retryTimer?.cancel(); pendingNotification = nil; cb?(outcome)
    }
    private func clearPendingNotificationIfSatisfied() { if case .message(let id) = pendingNotification?.target, notificationMessageIsReady(id) { settlePendingNotification(.satisfied) } }

    private func cancelActiveNotificationSync() {
        pendingNotification?.retryTimer?.cancel(); pendingNotification?.retryTimer = nil; pendingNotification?.retryAfterActive = false
        if activeInboxSync?.isNotification == true { activeInboxSync?.task.cancel(); activeInboxSync = nil }
        if st.loadingOlderMessagesForNotification {
            st.loadingOlderMessages?.cancel(); st.loadingOlderMessages = nil; st.loadingOlderMessagesID = nil
            isLoadingOlderMessages = false; st.loadingOlderMessagesForNotification = false
        }
    }

    private func schedulePendingNotificationRetry(generation: UUID, target: PendingNotificationTarget) {
        guard let state = pendingNotification, state.target == target, state.retryTimer == nil,
              state.retryAttempt < Self.notificationRetryDelays.count, canContactServer, !serverIsThrottling else { return }
        let delay = Self.notificationRetryDelays[state.retryAttempt]; pendingNotification?.retryAttempt += 1
        pendingNotification?.retryTimer = Task { @MainActor [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil, let self, !Task.isCancelled, self.st.lifetime == generation,
                  self.pendingNotification?.target == target else { return }
            self.pendingNotification?.retryTimer = nil; self.retryPendingNotificationCatchUp(queueIfInFlight: false)
        }
    }

    public func cancelBackgroundOutboxDelivery() {
        guard observing == nil else { return }
        cancelPendingAttachmentUploads()
    }

    private static func isPendingVideoUpload(_ item: AgentAttachment) -> Bool {
        item.isVideoDocument && item.data != nil && item.assetSHA256 == nil
    }

    @discardableResult
    public func cancelAttachmentUpload(attachmentID: UUID) -> Bool {
        guard let task = tasks.first(where: { t in
            t.run == nil && (t.attachments?.contains(where: { $0.id == attachmentID && Self.isPendingVideoUpload($0) }) == true)
        }) else { return false }
        let id = task.id
        let active = pendingAttachmentUploads.removeValue(forKey: id)
        active?.task.cancel()
        markPendingVideoUploads(
            in: task.attachments ?? [],
            phase: .failed,
            activeBox: active.map { ($0.attachmentID, $0.progressBox) }
        )
        do {
            try update(id) {
                $0.needsReview = true
                $0.deliveryFailure = .uploadCancelled
                $0.retryableDeliveryError = false
                $0.lastError = String(localized: "已取消上传")
            }
            return true
        } catch {
            failures[.storage] = error.localizedDescription
            return false
        }
    }

    private func markPendingVideoUploads(
        in attachments: [AgentAttachment],
        phase: AttachmentUploadProgress.Phase,
        errorMessage: String? = nil,
        activeBox: (attachmentID: UUID, box: AttachmentUploadProgressBox)? = nil
    ) {
        for item in attachments where Self.isPendingVideoUpload(item) {
            let prev = attachmentUploadStates[item.id]
            let received = (activeBox?.attachmentID == item.id) ? activeBox!.box.value : (prev?.receivedBytes ?? 0)
            setAttachmentUploadState(
                .init(phase: phase, receivedBytes: received, totalBytes: prev?.totalBytes ?? item.byteCount, errorMessage: errorMessage),
                for: item.id
            )
        }
    }

    private func setAttachmentUploadState(_ state: AttachmentUploadProgress, for attachmentID: UUID) {
        if attachmentUploadStates[attachmentID] != state {
            attachmentUploadStates[attachmentID] = state
        }
    }

    private func clearAttachmentUploadStates(for taskID: UUID) {
        guard !attachmentUploadStates.isEmpty,
              let atts = tasks.first(where: { $0.id == taskID })?.attachments else { return }
        for item in atts {
            attachmentUploadStates.removeValue(forKey: item.id)
        }
    }

    private func pruneAttachmentUploadStates() {
        guard !attachmentUploadStates.isEmpty else { return }
        let confirmedOps = Set(messages.compactMap(\.operationID))
        var activeIDs: Set<UUID> = []
        for task in tasks where task.run == nil && task.steeringRecovered != true && !confirmedOps.contains(task.id) {
            for item in task.attachments ?? [] where Self.isPendingVideoUpload(item) {
                activeIDs.insert(item.id)
            }
        }
        for id in Array(attachmentUploadStates.keys) where !activeIDs.contains(id) {
            attachmentUploadStates.removeValue(forKey: id)
        }
    }

    private func cancelPendingAttachmentUploads(onlyBeforeGeneration generation: UInt64? = nil) {
        if let gen = generation {
            for (tid, entry) in pendingAttachmentUploads where entry.generation < gen { entry.task.cancel(); pendingAttachmentUploads.removeValue(forKey: tid) }
        } else {
            pendingAttachmentUploads.values.forEach { $0.task.cancel() }; pendingAttachmentUploads.removeAll()
        }
    }

    public func noteTransportRecovery() { st.transportRecoveryGeneration &+= 1; cancelPendingAttachmentUploads(onlyBeforeGeneration: st.transportRecoveryGeneration) }
    public func markCurrentSubscriptionStale() { if subscription != nil || observing != nil { staleSubscriptionEpoch = subscriptionReadyEpoch } }
    public func requestNotificationCatchUp(throughMessageID id: String, onSettled: ((NotificationCatchUpOutcome) -> Void)? = nil) { startNotificationTarget(.message(id), onSettled: onSettled) }
    public func requestNotificationSnapshotCatchUp(onSettled: ((NotificationCatchUpOutcome) -> Void)? = nil) {
        cancelActiveNotificationSync(); pendingNotification = PendingNotificationState(target: .latestSnapshot, onSettled: onSettled)
        retryPendingNotificationCatchUp(queueIfInFlight: false)
    }

    private func startNotificationTarget(_ target: PendingNotificationTarget, onSettled: ((NotificationCatchUpOutcome) -> Void)?) {
        if pendingNotification?.target != target { cancelActiveNotificationSync(); pendingNotification = PendingNotificationState(target: target, onSettled: onSettled) }
        else { if let onSettled { pendingNotification?.onSettled = onSettled }; pendingNotification?.retryAttempt = 0; if activeInboxSync?.isNotification == true { return } }
        retryPendingNotificationCatchUp(queueIfInFlight: false)
    }

    public func retryPendingNotificationCatchUp(queueIfInFlight: Bool = true, supersedeInFlight: Bool = false) {
        guard let target = pendingNotification?.target else { return }
        if case .message(let id) = target, notificationMessageIsReady(id) { cancelActiveNotificationSync(); settlePendingNotification(.satisfied); return }
        guard canContactServer, !serverIsThrottling else { return }
        pendingNotification?.retryTimer?.cancel(); pendingNotification?.retryTimer = nil
        if let cur = activeInboxSync {
            if !cur.isNotification { cur.task.cancel(); activeInboxSync = nil }
            else if supersedeInFlight, pendingNotification?.confirmingSnapshot != true, st.transportRecoveryGeneration == 0 || cur.generation < st.transportRecoveryGeneration {
                cancelActiveNotificationSync()
            } else { if queueIfInFlight { pendingNotification?.retryAfterActive = true }; return }
        }
        let gen = st.lifetime, syncID = UUID(), recoveryGen = st.transportRecoveryGeneration
        let task = Task { [weak self] () -> Bool in
            defer { if let self, self.st.lifetime == gen, self.activeInboxSync?.id == syncID { self.activeInboxSync = nil } }
            guard let self, !Task.isCancelled else { return false }
            var lastOK = false
            repeat {
                pendingNotification?.retryAfterActive = false
                let outcome = await runNotificationTarget(target, generation: gen); lastOK = (outcome == .satisfied)
                guard !Task.isCancelled, st.lifetime == gen, pendingNotification?.target == target else { return lastOK }
                switch outcome {
                case .satisfied, .exhausted: settlePendingNotification(outcome); return lastOK
                case .needsRetry: if pendingNotification?.retryAfterActive != true { schedulePendingNotificationRetry(generation: gen, target: target) }
                }
            } while pendingNotification?.retryAfterActive == true && canContactServer && !serverIsThrottling
            return lastOK
        }
        activeInboxSync = ActiveInboxSync(id: syncID, isNotification: true, generation: recoveryGen, task: task)
    }

    private func notificationMessageIsReady(_ id: String) -> Bool {
        guard let row = messages.first(where: { $0.id == id }) else { return false }
        guard let rid = row.runID else { return true }
        return !sharedRuns.contains { $0.runID == rid && !Self.isSettledForInboxCatchUp($0) }
            && !tasks.contains { $0.run?.runID == rid && $0.run.map { !Self.isSettledForInboxCatchUp($0) } == true }
    }

    public func catchUpInbox(throughMessageID: String? = nil) async {
        guard !Task.isCancelled, canContactServer, !serverIsThrottling else { return }
        let gen = st.lifetime
        if let id = throughMessageID {
            if let existing = activeInboxSync, existing.isNotification {
                _ = await existing.task.value
                guard st.lifetime == gen, !Task.isCancelled, canContactServer, !serverIsThrottling, !notificationMessageIsReady(id) else { return }
            }
            if let cur = activeInboxSync { if cur.isNotification { _ = await cur.task.value; return }; cur.task.cancel(); activeInboxSync = nil }
            let syncID = UUID()
            let t = Task { [weak self] () -> Bool in
                defer { if let self, self.st.lifetime == gen, self.activeInboxSync?.id == syncID { self.activeInboxSync = nil } }
                return await self?.runNotificationTarget(.message(id), generation: gen) == .satisfied
            }
            activeInboxSync = ActiveInboxSync(id: syncID, isNotification: true, generation: st.transportRecoveryGeneration, task: t)
            _ = await t.value; return
        }
        if let existing = activeInboxSync { _ = await existing.task.value; return }
        let syncID = UUID()
        let t = Task { [weak self] () -> Bool in
            defer { if let self, self.st.lifetime == gen, self.activeInboxSync?.id == syncID { self.activeInboxSync = nil } }
            return await self?.fetchInboxUpdate(isNotification: false) ?? false
        }
        activeInboxSync = ActiveInboxSync(id: syncID, isNotification: false, generation: st.transportRecoveryGeneration, task: t)
        _ = await t.value
    }

    private func runNotificationTarget(_ target: PendingNotificationTarget, generation: UUID) async -> NotificationCatchUpOutcome {
        guard !Task.isCancelled, canContactServer, !serverIsThrottling else { return .needsRetry }
        switch target {
        case .latestSnapshot: return await fetchInboxUpdate(isNotification: true) ? .satisfied : .needsRetry
        case .message(let id):
            if notificationMessageIsReady(id) { return .satisfied }
            guard await fetchInboxUpdate(isNotification: true), generation == st.lifetime, !Task.isCancelled else { return .needsRetry }
            if messages.contains(where: { $0.id == id }) { return .satisfied }
            for _ in 0..<3 {
                guard generation == st.lifetime, !Task.isCancelled else { return .needsRetry }
                guard olderMessagesBefore != nil else { return .exhausted }
                switch await loadOlderPageInternal(limit: 100, forNotification: true) {
                case .loaded: if messages.contains(where: { $0.id == id }) { return .satisfied }
                case .reachedBeginning: return messages.contains(where: { $0.id == id }) ? .satisfied : .exhausted
                case .failed: return .needsRetry
                }
            }
            return messages.contains(where: { $0.id == id }) ? .satisfied : .exhausted
        }
    }

    private var hasUnsettledInboxRuns: Bool {
        sharedRuns.contains { !Self.isSettledForInboxCatchUp($0) } || tasks.contains { $0.run.map { !Self.isSettledForInboxCatchUp($0) } ?? (!$0.isFinished && $0.firstAttemptAt != nil) }
    }

    private func snapshotContainsUnappliedTail(_ snapshot: ConversationSnapshot) -> Bool {
        let known = Set(messages.lazy.map(\.id))
        if snapshot.messages.data.contains(where: { !known.contains($0.id) }) { return true }
        if case .message(let id) = pendingNotification?.target, !notificationMessageIsReady(id), snapshot.messages.data.contains(where: { $0.id == id }) { return true }
        return false
    }

    private func readInboxSnapshot(isNotification: Bool) async throws -> Bool {
        let snapshot = try await request(source: "inboxCatchUp", bestEffort: true) { try await client.conversationSnapshot(afterSeq: deltaSnapshotAfterSeq, timeout: isNotification ? 10 : nil) }
        guard canContactServer, !serverIsThrottling else { return false }
        let prevConfirm = pendingNotification?.confirmingSnapshot ?? false
        if isNotification { pendingNotification?.confirmingSnapshot = true }
        defer { if isNotification { pendingNotification?.confirmingSnapshot = prevConfirm } }
        if (eventCursor.map({ snapshot.cursor > $0 }) ?? true) || snapshotContainsUnappliedTail(snapshot) {
            try applyConversationSnapshot(snapshot, preservingReplay: eventCursor != nil || messageCursor != 0)
        } else {
            guard snapshot.conversationID == conversation?.conversationID, snapshot.cursor >= 0 else { throw StoreError.invalidResponse }
            liveConnectionConfirmed()
        }
        return true
    }

    private func fetchInboxUpdate(isNotification: Bool) async -> Bool {
        await discoverConversation(bestEffort: true, timeout: isNotification ? 10 : nil,
                                   onBestEffortLinkFailure: isNotification ? { [weak self] in self?.onNotificationCatchUpLinkFailure?($0) } : nil)
        guard !Task.isCancelled, canContactServer, !serverIsThrottling, conversation != nil else { return false }
        do {
            if supportsCursorPagination, isNotification || (eventCursor == nil && messageCursor == 0) || hasUnsettledInboxRuns {
                return try await readInboxSnapshot(isNotification: isNotification)
            }
            for _ in 0..<3 {
                guard !Task.isCancelled, canContactServer, !serverIsThrottling else { return false }
                let after = messageCursor
                let page = try await request(source: "inboxCatchUp", bestEffort: true) { try await client.conversationMessages(after: after) }
                guard canContactServer, !serverIsThrottling else { return false }
                try Self.validateMessagePage(page, after: after)
                if supportsCursorPagination, !page.data.isEmpty, hasUnsettledInboxRuns { return try await readInboxSnapshot(isNotification: isNotification) }
                if messageCursor != after { if messageCursor > after, messageCursor < page.nextCursor || page.hasMore { continue }; return true }
                if !page.data.isEmpty {
                    let prev = messages
                    do { try mergeConversationMessages(page.data, fromHistory: true) } catch { messages = prev; messageCursor = after; throw error }
                    mergeEmbeddedFeedback(from: page)
                    outboxCursorBlockedGeneration = max(outboxCursorBlockedGeneration, persistInBackground())
                    clearPendingNotificationIfSatisfied()
                }
                failures[.synchronization] = nil; markConnectionReady()
                if !page.hasMore { return true }
            }
            return true
        } catch {
            if error is StoreError { failures[.synchronization] = connectionErrorDescription(error) }
            let transientNotif: Bool = {
                if case AgentClientError.http(let s, _, _, let ra) = error { return ra == nil && [408, 500, 502, 503, 504].contains(s) }
                if case AgentClientError.invalidResponse = error { return true }
                return AgentTransportFailure.isSocketOrLinkFailure(error)
            }()
            if isNotification, !Task.isCancelled, !AgentTransportFailure.isCancelled(error), transientNotif { onNotificationCatchUpLinkFailure?(error) }
            return false
        }
    }

    @discardableResult public func refreshInboxInBackground() async throws -> Bool {
        guard observing == nil else { return false }
        guard canContactServer, !serverIsThrottling else { throw URLError(.resourceUnavailable) }
        await discoverConversation(bestEffort: true, timeout: 12); try Task.checkCancellation()
        guard observing == nil else { return false }
        guard conversation != nil else { throw URLError(.resourceUnavailable) }
        let prev = eventCursor
        let snapshot = try await request(source: "backgroundInboxRefresh", bestEffort: true) { try await client.conversationSnapshot(afterSeq: deltaSnapshotAfterSeq, timeout: 12) }
        guard observing == nil, prev == eventCursor else { return false }
        try applyConversationSnapshot(snapshot, persistImmediately: true)
        return eventCursor != prev
    }

    @discardableResult public func deliverPendingInBackground() async throws -> Bool {
        guard observing == nil else { return false }
        guard hasPendingOutboxDelivery, inFlightSubmissions.isEmpty && !st.serialSubmissionInFlight else { return false }
        guard canContactServer, !serverIsThrottling else { throw URLError(.resourceUnavailable) }
        let prevState = connectionState, prevFails = st.connectionFailures, prevNext = nextConnectionAttempt
        if conversation == nil { await discoverConversation(bestEffort: true, timeout: 12); try Task.checkCancellation() }
        guard observing == nil, inFlightSubmissions.isEmpty && !st.serialSubmissionInFlight else { return false }
        guard canContactServer, !serverIsThrottling else { throw URLError(.resourceUnavailable) }
        if nextConnectionAttempt != nil, !serverIsThrottling { nextConnectionAttempt = nil }
        let pendingBefore = Set(tasks.filter(Self.isEligibleForOutboxDelivery).map(\.id))
        guard !pendingBefore.isEmpty else { return false }
        await deliverPending(userInitiated: false); try Task.checkCancellation()
        if observing == nil && !serverIsThrottling && connectionState == .retrying {
            connectionState = prevState; st.connectionFailures = prevFails; nextConnectionAttempt = prevNext
        }
        if connectionState == .authenticationRequired { throw URLError(.userAuthenticationRequired) }
        guard observing == nil, inFlightSubmissions.isEmpty, !st.serialSubmissionInFlight else { return false }
        if tasks.contains(where: { pendingBefore.contains($0.id) && Self.isEligibleForOutboxDelivery($0) }) { throw URLError(.networkConnectionLost) }
        return true
    }

    public func background() { flushPendingPersistence(); stopActiveNetworkTasks(cancelInFlightPost: false) }

    private func stopActiveNetworkTasks(cancelInFlightPost: Bool) {
        st.absorbedInitialStreamSocketFailure = false; confirmedInCurrentForeground = false
        subscription?.stop(); subscription = nil; staleSubscriptionEpoch = nil
        st.loadingOlderMessages?.cancel(); st.loadingOlderMessages = nil; st.loadingOlderMessagesID = nil; st.loadingOlderMessagesForNotification = false
        activeInboxSync?.task.cancel(); activeInboxSync = nil
        pendingNotification?.retryTimer?.cancel(); pendingNotification?.retryTimer = nil; pendingNotification?.retryAfterActive = false; pendingNotification?.confirmingSnapshot = false
        st.snapshotRunHistory?.cancel(); st.snapshotRunHistory = nil; st.feedbackRefreshTask?.cancel(); st.feedbackRefreshTask = nil; st.feedbackRefreshPending = false
        isLoadingOlderMessages = false; st.warming?.cancel(); st.warming = nil; st.lifetime = UUID(); st.observationID = nil
        observing?.cancel(); observing = nil; st.loadingCapabilities?.cancel(); st.loadingCapabilities = nil
        cancelPendingAttachmentUploads()
        if cancelInFlightPost { pendingMessagePosts.values.forEach { $0.cancel() } }
        st.freshUserTaskIDs.removeAll(); st.eventTaskIDs.removeAll()
        st.eventTasks.values.forEach { $0.cancel() }; st.eventTasks.removeAll()
    }

    public func rebindConnection(_ updated: AgentConnection, client updatedClient: AgentClient) throws {
        guard connection.hasSameIdentity(as: updated) else { throw StoreError.invalidJournal }
        let wasObserving = observing != nil, hadNotif = activeInboxSync?.isNotification == true || pendingNotification?.retryTimer != nil
        stopActiveNetworkTasks(cancelInFlightPost: true); noteTransportRecovery()
        pendingNotification?.retryAttempt = 0; connection = updated; client = updatedClient; st.cachedCapabilities = nil
        failures[.discovery] = nil; failures[.synchronization] = nil
        if !serverIsThrottling { st.connectionFailures = 0; nextConnectionAttempt = nil; if connectionState == .retrying || connectionState == .unavailable { connectionState = .ready } }
        scheduleCheckpointSave()
        if wasObserving, canContactServer { foreground() }
        if (wasObserving || hadNotif), canContactServer { retryPendingNotificationCatchUp(queueIfInFlight: false) }
    }

    public func retire() {
        background(); pendingNotification?.retryTimer?.cancel(); pendingNotification = nil
        journalWriter.invalidate(); draftWriter.invalidate(); outboxWriter.invalidate()
    }

    public func resumeAfterCredentialVerification() {
        guard connectionState == .authenticationRequired else { return }
        background(); connectionState = .retrying; nextConnectionAttempt = nil
    }

    public func retryConnection(ifNeeded: Bool = false) async {
        guard canContactServer, !serverIsThrottling else { return }
        let stale = staleSubscriptionEpoch.map { subscriptionReadyEpoch <= $0 } ?? false
        if ifNeeded, !stale, connectionState != .unavailable, let sub = subscription, sub.isRunning, !sub.isBackingOff {
            nextConnectionAttempt = nil; await refresh(); return
        }
        staleSubscriptionEpoch = nil; subscription?.stop(); subscription = nil
        if connectionState == .unavailable { connectionState = .retrying }
        startConversationSubscription(); nextConnectionAttempt = nil; await refresh()
    }

    public func refresh(userInitiated: Bool = false) async {
        if serverIsThrottling { return }
        if userInitiated, canContactServer {
            st.absorbedInitialStreamSocketFailure = true
            if connectionState == .unavailable { connectionState = .retrying; nextConnectionAttempt = nil; startConversationSubscription() }
            else if connectionState == .retrying { nextConnectionAttempt = nil }
        }
        guard canContactServer, connectionState != .unavailable, nextConnectionAttempt.map({ now() >= $0 }) ?? true else { return }
        nextConnectionAttempt = nil
        await discoverConversation(refreshContract: !userInitiated && st.refreshConversationOnRecovery)
        guard connectionState != .authenticationRequired, connectionState != .unavailable, userInitiated || nextConnectionAttempt == nil else { return }
        let hasLegacy = tasks.contains { $0.sessionID == sessionID && $0.run == nil }
        if hasLegacy { await adoptLegacyConversationIfNeeded() }
        guard canContactServer else { return }
        await deliverPending(userInitiated: userInitiated); await deliverCancellations(); await deliverReports()
        guard canContactServer else { return }
        if conversation?.capabilities.conversationEvents == true, let sub = subscription, sub.isRunning {
            if connectionState == .retrying, nextConnectionAttempt == nil {
                if sub.isBackingOff { sub.wakeIfBackingOff() }
                else if sub.isConnected, !isRefreshing {
                    isRefreshing = true; defer { isRefreshing = false }
                    let before = eventCursor
                    if let snap = try? await request(source: "recoveryProbe", { try await client.conversationSnapshot(afterSeq: deltaSnapshotAfterSeq) }), eventCursor == before {
                        try? applyConversationSnapshot(snap)
                    }
                }
            }
            return
        }
        guard !isRefreshing else { return }
        isRefreshing = true; defer { isRefreshing = false }
        if !hasLegacy { await adoptLegacyConversationIfNeeded() }
        for id in tasks.filter({ $0.run != nil && !$0.isFinished && !$0.needsReview && !$0.deliveryFailed }).map(\.id) {
            guard !Task.isCancelled else { return }; await reconcile(id)
        }
        await receiveSharedMessages()
    }

    private func adoptLegacyConversationIfNeeded() async {
        guard !st.adoptingLegacy else { return }
        st.adoptingLegacy = true; defer { st.adoptingLegacy = false }
        if conversation != nil && !tasks.contains(where: { $0.sessionID == sessionID }) { st.adoptedLegacy = true }
        guard conversation != nil, !st.adoptedLegacy, !tasks.contains(where: { $0.sessionID == sessionID && $0.firstAttemptAt != nil && $0.run == nil }) else { return }
        do {
            let cons = tasks.compactMap { t -> LegacyConsumption? in
                guard t.sessionID == sessionID, let ids = t.backgroundMessageIDs, let r = t.run else { return nil }
                return LegacyConsumption(runID: r.runID, messageIDs: ids)
            }
            st.adoptedLegacy = try await request { try await client.adoptLegacyConversation(sessionID: sessionID, consumptions: cons) }
            failures[.adoption] = nil
        } catch { failures[.adoption] = error.localizedDescription }
    }

    public func checkAgain(id: UUID) async {
        guard let task = tasks.first(where: { $0.id == id }), !task.isFinished else { return }
        let awaitingUpgrade = task.firstAttemptAt == nil && task.deliveryFailure == .macUpgradeRequired
        let retryableVideoUpload = task.run == nil && task.deliveryFailure != .recordingReferenceChanged
            && (task.deliveryFailure == .uploadCancelled || (task.attachments?.contains(where: Self.isPendingVideoUpload) == true))
        guard !task.needsReview || task.run != nil || awaitingUpgrade || retryableVideoUpload else { return }
        guard !inFlightSubmissions.contains(id), pendingAttachmentUploads[id] == nil else { return }
        if task.run == nil {
            if nextConnectionAttempt != nil, !serverIsThrottling {
                nextConnectionAttempt = nil
                if connectionState == .retrying { connectionState = .ready }
            }
            guard canContactServer, !serverIsThrottling else { return }
            markPendingVideoUploads(in: task.attachments ?? [], phase: .uploading)
            do {
                try update(id) {
                    $0.lastError = nil; $0.retryableDeliveryError = nil
                    if awaitingUpgrade || retryableVideoUpload {
                        $0.needsReview = false; $0.deliveryFailure = nil
                        if retryableVideoUpload, let deadline = $0.replayBefore, now() >= deadline {
                            $0.firstAttemptAt = nil; $0.replayBefore = nil
                        }
                    }
                }
            } catch { failures[.storage] = error.localizedDescription; return }
            onUserMessageSent?(); await deliverPending()
        }
        guard !isRefreshing else { return }
        isRefreshing = true; defer { isRefreshing = false }
        await reconcile(id)
    }

    public func requestStop(id: UUID) async {
        guard !isRefreshing, let task = tasks.first(where: { $0.id == id }), let run = task.run, !run.isTerminal else { return }
        if run.workID != nil { await stopSharedRun(run); return }
        isRefreshing = true; defer { isRefreshing = false }
        do { try update(id) { $0.stopRequested = true }; try await request { try await client.requestStop(runID: run.runID) }; await reconcile(id) }
        catch { record(error, id: id) }
    }

    private func discoverConversation(refreshContract: Bool = false, bestEffort: Bool = false, timeout: TimeInterval? = nil,
                                      onBestEffortLinkFailure: ((Error) -> Void)? = nil) async {
        guard conversation == nil || refreshContract else { return }
        do {
            let found = try await request(bestEffort: bestEffort) { try await client.conversation(timeout: timeout) }
            guard found.assistantID == connection.assistantID, found.instanceID == connection.instanceID, found.sessionID == sharedSessionID else { throw StoreError.invalidResponse }
            guard found.capabilities.sharedConversation, found.capabilities.serverOwnedCompletion else { throw StoreError.unsupportedServer }
            failures[.discovery] = nil; st.refreshConversationOnRecovery = false; markConnectionReady()
            if let confirmed = found.readThrough { st.visibleReadSeq = max(st.visibleReadSeq, confirmed) }
            if lastSeenMessageSequence == nil && found.readThrough == nil && messageCursor == 0 { st.needsHistoryBadgeBaseline = true }
            lastSeenMessageSequence = max(lastSeenMessageSequence ?? found.readThrough ?? messageCursor, st.visibleReadSeq)
            conversation = found; st.conversationCapabilitiesProbed = true
            do { try persist(tasks: tasks, draft: draft) } catch { conversation = nil }
            commitUnreadState(); flushPendingReadReceiptIfNeeded()
        } catch {
            if bestEffort {
                if !Task.isCancelled, !AgentTransportFailure.isCancelled(error), AgentTransportFailure.isSocketOrLinkFailure(error) { onBestEffortLinkFailure?(error) }
                return
            }
            if AgentTransportFailure.isCancelled(error) { return }
            st.refreshConversationOnRecovery = conversation != nil
            if case AgentClientError.http(let s, _, _, _) = error, [404, 405, 501].contains(s) {
                markUnavailable(error, operation: #function); failures[.discovery] = StoreError.unsupportedServer.localizedDescription
            } else {
                if case StoreError.unsupportedServer = error { markUnavailable(error, operation: #function) }
                failures[.discovery] = connectionErrorDescription(error)
            }
        }
    }

    private static func validateMessagePage(_ page: ConversationPage, after cursor: Int) throws {
        guard page.data.allSatisfy({ $0.seq > cursor }), zip(page.data, page.data.dropFirst()).allSatisfy({ $0.seq < $1.seq }),
              page.nextCursor == (page.data.last?.seq ?? cursor), !page.hasMore || !page.data.isEmpty else { throw StoreError.invalidResponse }
    }

    private func receiveSharedMessages() async {
        guard conversation != nil else { return }
        do {
            while !Task.isCancelled {
                let after = messageCursor
                let page = try await request { try await client.conversationMessages(after: after) }
                if messageCursor != after { continue }
                try Self.validateMessagePage(page, after: after)
                if page.data.isEmpty { initialMessagesSynced = true; commitUnreadState(); break }
                let oldMsgs = messages, oldCur = messageCursor, oldBase = st.historyBadgeBaselineSeq, oldNeeds = st.needsHistoryBadgeBaseline
                let known = Set(messages.map(\.id))
                messages = (messages + page.data.filter { !known.contains($0.id) }).sorted { $0.seq < $1.seq }
                messageCursor = page.nextCursor; mergeEmbeddedFeedback(from: page)
                if !page.hasMore && st.needsHistoryBadgeBaseline {
                    st.needsHistoryBadgeBaseline = false
                    let maxShared = messages.filter { $0.sourceSession == nil }.map(\.seq).max() ?? 0
                    st.historyBadgeBaselineSeq = maxShared > 0 ? maxShared : nil
                }
                do { try persist(tasks: tasks, draft: draft) }
                catch { messages = oldMsgs; messageCursor = oldCur; st.historyBadgeBaselineSeq = oldBase; st.needsHistoryBadgeBaseline = oldNeeds; return }
                if !page.hasMore { initialMessagesSynced = true; commitUnreadState(); break }
                commitUnreadState()
            }
            var runs: [AgentRun] = [], cursor = 0, states: [String: String] = [:], latestWork: [ConversationWork] = [], latestAttention: [ConversationWork]? = nil, latestNotice: ProviderServiceNotice?
            while !Task.isCancelled {
                let snap = try await request { try await client.conversationRunSnapshot(after: cursor) }
                if cursor == 0 { latestNotice = snap.providerNotice; latestAttention = snap.attentionWork }
                runs += snap.data; latestWork = snap.backgroundWork ?? []; states.merge(snap.messageStates ?? [:]) { _, l in l }
                if snap.hasMore != true { break }
                guard let next = snap.nextCursor, next > cursor else { throw StoreError.invalidResponse }
                cursor = next
            }
            try Task.checkCancellation()
            let prevMsgs = messages, prevRuns = sharedRuns, prevReplies = sharedRunReplies, prevWork = backgroundWork, prevAttention = attentionWork, rev = displayMessagesRevision
            if sharedRuns != runs { sharedRuns = runs }
            applyLiveWork(latestWork, attention: latestAttention, states: states, notice: latestNotice); pruneSharedRunReplies()
            let changed = rev != displayMessagesRevision || prevWork != backgroundWork || prevAttention != attentionWork || prevReplies != sharedRunReplies
            if changed || failures[.storage] != nil || (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != true {
                do { try persist(tasks: tasks, draft: draft) }
                catch { messages = prevMsgs; sharedRuns = prevRuns; sharedRunReplies = prevReplies; backgroundWork = prevWork; attentionWork = prevAttention; return }
            }
            failures[.synchronization] = nil; if st.refreshConversationOnRecovery { failures[.discovery] = nil }; markConnectionReady()
        } catch {
            if AgentTransportFailure.isCancelled(error) { return }
            failures[.synchronization] = connectionErrorDescription(error)
        }
    }

    public func respond(run: AgentRun, control: AgentControl, answer: String) async {
        guard controlsInFlight.insert(run.runID).inserted else { return }
        defer { controlsInFlight.remove(run.runID) }
        do {
            let cur = try await request { try await client.run(id: run.runID) }
            guard let gen = run.executionGeneration, gen == cur.executionGeneration, cur.pendingControls?.contains(control) == true else { throw StoreError.invalidResponse }
            try await request { try await client.respond(runID: run.runID, control: control, generation: gen, answer: answer) }
            failures[.control] = nil; await refresh()
        } catch { recordControlFailure(error); if canContactServer { await receiveSharedMessages() } }
    }

    public func stopSharedRun(_ run: AgentRun) async {
        guard controlsInFlight.insert(run.runID).inserted else { return }
        defer { controlsInFlight.remove(run.runID) }
        if let work = run.workID { await cancel(id: work, generation: run.executionGeneration ?? 0, targetRunID: run.runID) }
        else { do { try await request { try await client.requestStop(runID: run.runID) }; failures[.control] = nil; await refresh() } catch { recordControlFailure(error) } }
    }

    public func cancelBackgroundWork(_ work: ConversationWork) async {
        guard let gen = work.executionGeneration, controlsInFlight.insert(work.id).inserted else { return }
        defer { controlsInFlight.remove(work.id) }; await cancel(id: work.id, generation: gen)
    }

    @discardableResult
    public func cancelBackgroundWorkByID(_ id: String, generation: Int = 1) async -> String? {
        guard controlsInFlight.insert(id).inserted else { return nil }
        defer { controlsInFlight.remove(id) }
        failures[.control] = nil
        await cancel(id: id, generation: generation)
        return failures[.control]
    }

    public func chatMode(setting mode: ChatMode? = nil) async throws -> ChatMode {
        struct Preference: Codable { let mode: ChatMode }
        return try await client.decode(Preference.self, path: ["momo", "v1", "conversation", "mode"],
                                       method: mode == nil ? "GET" : "POST", body: try mode.map { try JSONEncoder().encode(Preference(mode: $0)) }).mode
    }
    public func fetchModelQuota(refresh: Bool = false) async throws -> ModelQuotaSnapshot { try await client.modelQuota(refresh: refresh) }
    public func uploadDiagnostics(_ payload: DiagnosticsUploadPayload) async throws -> DiagnosticsUploadResult { try await client.uploadDiagnostics(payload) }
    public func exportDiagnostics(_ payload: DiagnosticsUploadPayload) async throws -> DiagnosticsExportResult { try await client.exportDiagnostics(payload) }

    public func outboxDiagnosticsSummary(now currentDate: Date? = nil) -> [String: String] {
        let ref = currentDate ?? now()
        var pending = 0, retrying = 0, failed = 0, review = 0, attRem = 0, attTot = 0, oldest: Date?
        for t in tasks {
            if t.needsReview { review += 1 }; if t.deliveryFailed { failed += 1 }
            if Self.isEligibleForOutboxDelivery(t) {
                pending += 1
                if t.lastError != nil && t.retryableDeliveryError == true { retrying += 1 }
                if let a = t.attachments, !a.isEmpty { attTot += a.count; attRem += a.filter { $0.data != nil && $0.assetSHA256 == nil }.count }
                if oldest.map({ t.createdAt < $0 }) ?? true { oldest = t.createdAt }
            }
        }
        var out = [
            "outbox_total_tasks": "\(tasks.count)", "outbox_pending_count": "\(pending)", "outbox_retrying_count": "\(retrying)",
            "outbox_failed_count": "\(failed)", "outbox_needs_review_count": "\(review)", "outbox_pending_attachments": "\(attRem)/\(attTot)",
            "outbox_in_flight_count": "\(inFlightSubmissions.count)", "outbox_serial_in_flight": st.serialSubmissionInFlight ? "true" : "false",
            "outbox_pending_uploads": "\(pendingAttachmentUploads.count)", "outbox_store_connection_state": connectionState.rawValue,
            "outbox_has_backoff": nextConnectionAttempt != nil ? "true" : "false",
        ]
        if let oldest { out["outbox_oldest_pending_age_s"] = "\(max(0, Int(ref.timeIntervalSince(oldest))))" }
        return out
    }

    public func fetchWorkOverview(limit: Int = 50) async throws -> ConversationWorkOverview { guard canContactServer else { throw CancellationError() }; return try await client.workOverview(limit: limit) }
    public func refreshWorkOverview() async throws {
        let gen = st.lifetime, rev = st.workMutationRevision, rawOverview = try await fetchWorkOverview()
        try Task.checkCancellation(); guard gen == st.lifetime, rev == st.workMutationRevision else { return }
        let overview = filteredForPendingDismissals(rawOverview)
        if attentionWork != overview.attention { attentionWork = overview.attention }
        if overview != workOverview { workOverview = overview; scheduleCheckpointSave() }
    }
    @discardableResult
    public func retryBackgroundWork(_ work: ConversationWork, fresh: Bool = false) async -> Bool {
        guard canContactServer, !controlsInFlight.contains(work.id) else { return false }
        controlsInFlight.insert(work.id)
        defer { controlsInFlight.remove(work.id) }
        do {
            try await client.retryWork(id: work.id, mode: fresh ? "fresh" : "resume")
            attentionWork.removeAll { $0.id == work.id }
            if let ov = workOverview {
                workOverview = ConversationWorkOverview(
                    attention: ov.attention.filter { $0.id != work.id },
                    active: ov.active, recent: ov.recent, skipped: ov.skipped
                )
            }
            _ = try? await refreshWorkOverview()
            return true
        } catch {
            return false
        }
    }
    @discardableResult
    public func dismissWorkAttention(_ work: ConversationWork) async -> Bool {
        guard canContactServer, !controlsInFlight.contains(work.id) else { return false }
        controlsInFlight.insert(work.id)
        defer { controlsInFlight.remove(work.id) }
        do {
            try await client.dismissWorkAttention(id: work.id)
            attentionWork.removeAll { $0.id == work.id }
            if let ov = workOverview {
                workOverview = ConversationWorkOverview(
                    attention: ov.attention.filter { $0.id != work.id },
                    active: ov.active, recent: ov.recent, skipped: ov.skipped
                )
            }
            scheduleCheckpointSave()
            return true
        } catch {
            return false
        }
    }
    private func filteredForPendingDismissals(_ overview: ConversationWorkOverview) -> ConversationWorkOverview {
        let pending = st.pendingWorkDismissals
        guard !pending.isEmpty else { return overview }
        return ConversationWorkOverview(
            attention: overview.attention.filter { !pending.contains($0.id) },
            active: overview.active,
            recent: overview.recent.filter { !pending.contains($0.id) },
            skipped: overview.skipped.filter { !pending.contains($0.id) }
        )
    }

    private static func insertingWork(_ work: ConversationWork, into list: [ConversationWork]) -> [ConversationWork] {
        guard !list.contains(where: { $0.id == work.id }) else { return list }
        var next = list
        next.append(work)
        next.sort { ($0.updatedAt ?? $0.createdAt ?? 0) > ($1.updatedAt ?? $1.createdAt ?? 0) }
        return next
    }

    private func removeWorkLocally(id: String) {
        attentionWork.removeAll { $0.id == id }
        if let ov = workOverview {
            workOverview = ConversationWorkOverview(
                attention: ov.attention.filter { $0.id != id },
                active: ov.active,
                recent: ov.recent.filter { $0.id != id },
                skipped: ov.skipped.filter { $0.id != id }
            )
        }
    }

    public func dismissWork(_ work: ConversationWork) async throws {
        guard canContactServer else { throw URLError(.notConnectedToInternet) }
        guard controlsInFlight.insert(work.id).inserted else { return }
        st.pendingWorkDismissals.insert(work.id)
        defer {
            controlsInFlight.remove(work.id)
            st.pendingWorkDismissals.remove(work.id)
        }
        let gen = st.lifetime
        let prevOverview = workOverview
        let prevAttention = attentionWork
        let wasInAttention = attentionWork.contains(where: { $0.id == work.id }) || (workOverview?.attention.contains(where: { $0.id == work.id }) ?? false)
        let wasInRecent = workOverview?.recent.contains(where: { $0.id == work.id }) ?? false
        let wasInSkipped = workOverview?.skipped.contains(where: { $0.id == work.id }) ?? false
        st.workMutationRevision &+= 1
        let rev = st.workMutationRevision
        removeWorkLocally(id: work.id)
        do {
            try await client.dismissWork(id: work.id)
            guard gen == st.lifetime else { return }
            scheduleCheckpointSave()
        } catch {
            if gen == st.lifetime {
                st.pendingWorkDismissals.remove(work.id)
                if st.workMutationRevision == rev {
                    workOverview = prevOverview
                    attentionWork = prevAttention
                } else {
                    st.workMutationRevision &+= 1
                    if wasInAttention { attentionWork = Self.insertingWork(work, into: attentionWork) }
                    if let ov = workOverview {
                        workOverview = ConversationWorkOverview(
                            attention: wasInAttention ? Self.insertingWork(work, into: ov.attention) : ov.attention,
                            active: ov.active,
                            recent: wasInRecent ? Self.insertingWork(work, into: ov.recent) : ov.recent,
                            skipped: wasInSkipped ? Self.insertingWork(work, into: ov.skipped) : ov.skipped
                        )
                    }
                    Task { @MainActor [weak self] in _ = try? await self?.refreshWorkOverview() }
                }
            }
            throw error
        }
    }
    public func restoreWork(_ work: ConversationWork) async throws {
        guard canContactServer else { throw URLError(.notConnectedToInternet) }
        guard controlsInFlight.insert(work.id).inserted else { return }
        defer { controlsInFlight.remove(work.id) }
        let gen = st.lifetime
        let prevOverview = workOverview
        let prevAttention = attentionWork
        st.pendingWorkDismissals.remove(work.id)
        st.workMutationRevision &+= 1
        let rev = st.workMutationRevision
        if let ov = workOverview {
            let isDropped = work.state == "dropped"
            workOverview = ConversationWorkOverview(
                attention: ov.attention,
                active: ov.active,
                recent: isDropped ? ov.recent : Self.insertingWork(work, into: ov.recent),
                skipped: isDropped ? Self.insertingWork(work, into: ov.skipped) : ov.skipped
            )
        }
        do {
            try await client.restoreWork(id: work.id)
            guard gen == st.lifetime else { return }
            scheduleCheckpointSave()
            _ = try? await refreshWorkOverview()
        } catch {
            if gen == st.lifetime {
                if st.workMutationRevision == rev {
                    workOverview = prevOverview
                    attentionWork = prevAttention
                } else {
                    st.workMutationRevision &+= 1
                    removeWorkLocally(id: work.id)
                    Task { @MainActor [weak self] in _ = try? await self?.refreshWorkOverview() }
                }
            }
            throw error
        }
    }
    public func resolveCachedWork(id workID: String) -> ConversationWork {
        Self.resolveCachedWork(
            id: workID,
            backgroundWork: backgroundWork,
            attentionWork: attentionWork,
            workOverview: workOverview,
            workRef: displayMessages.last(where: { $0.workRef?.id == workID })?.workRef
        )
    }

    public nonisolated static func resolveCachedWork(
        id workID: String,
        backgroundWork: [ConversationWork],
        attentionWork: [ConversationWork],
        workOverview: ConversationWorkOverview?,
        workRef: ChatWorkReference?
    ) -> ConversationWork {
        let activeStates: Set<String> = ["queued", "running", "started", "waiting_for_input", "finalizing", "stalling"]
        let refIsTerminal = workRef.map { !activeStates.contains($0.status.lowercased()) } ?? false

        let overviewMatch: ConversationWork? = {
            guard let overview = workOverview else { return nil }
            for list in [overview.attention, overview.recent, overview.skipped] {
                if let found = list.first(where: { $0.id == workID }) { return found }
            }
            if !refIsTerminal, let found = overview.active.first(where: { $0.id == workID }) {
                return found
            }
            return nil
        }()

        var resolved: ConversationWork
        if let live = backgroundWork.first(where: { $0.id == workID }) ?? attentionWork.first(where: { $0.id == workID }) {
            resolved = live
            if (resolved.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let cachedSummary = overviewMatch?.summary,
               !cachedSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolved.summary = cachedSummary
            }
        } else if let overviewMatch {
            resolved = overviewMatch
        } else {
            let status = workRef?.status ?? "completed"
            let reportState = activeStates.contains(status.lowercased()) ? "pending" : "reported"
            resolved = ConversationWork(id: workID, state: status, reportState: reportState, title: workRef?.title)
            if let workRef {
                resolved.stepCount = workRef.stepCount > 0 ? workRef.stepCount : nil
                resolved.durationSeconds = workRef.durationSeconds
            }
        }

        if (resolved.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let refTitle = workRef?.title.trimmingCharacters(in: .whitespacesAndNewlines),
           !refTitle.isEmpty {
            resolved.title = refTitle
        }
        return resolved
    }

    public func fetchWorkDetail(id: String, interactive: Bool = true) async throws -> ConversationWorkDetail {
        guard canContactServer else { throw CancellationError() }
        let detail = try await client.workDetail(id: id, interactive: interactive)
        detail.attachments.forEach { st.cachedWorkAttachments[$0.id] = $0 }
        return detail
    }
    @discardableResult
    public func sendWorkMessage(id: String, content: String, operationID: UUID = UUID()) async throws -> WorkMessageResponse {
        guard canContactServer else { throw CancellationError() }
        let response = try await client.sendWorkMessage(id: id, content: content, operationID: operationID)
        _ = try? await refreshWorkOverview()
        return response
    }

    @discardableResult
    public func setMessageFeedback(messageID: String, reaction: String?, operationID: UUID = UUID()) async -> Bool {
        let id = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return false }
        if conversation != nil && !supportsChatFeedback { feedbackSyncEpoch &+= 1; return false }
        let raw = reaction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let norm: String? = raw.isEmpty ? nil : ChatMessageReaction.normalize(raw)
        if !raw.isEmpty && norm == nil { feedbackSyncEpoch &+= 1; return false }
        let prev = messageFeedback[id]; st.feedbackMutationCounter &+= 1; let tok = st.feedbackMutationCounter
        st.pendingFeedbackMutations[id] = tok; messageFeedback[id] = norm
        do {
            let resp = try await request(source: "messageFeedback") { try await client.setMessageFeedback(messageID: id, reaction: norm, operationID: operationID) }
            if st.pendingFeedbackMutations[id] == tok {
                st.pendingFeedbackMutations.removeValue(forKey: id)
                messageFeedback[id] = (resp.reaction?.isEmpty == false) ? resp.reaction : nil
                feedbackSyncEpoch &+= 1; scheduleCheckpointSave()
            }
            return true
        } catch {
            if st.pendingFeedbackMutations[id] == tok { st.pendingFeedbackMutations.removeValue(forKey: id); messageFeedback[id] = prev; feedbackSyncEpoch &+= 1 }
            return false
        }
    }

    @discardableResult
    public func respondToChoice(_ d: ChatChoiceDecisionRequest, operationID: UUID = UUID()) async -> ChoiceRespondResponse? {
        guard !d.messageID.isEmpty, !d.cardKey.isEmpty else { return nil }
        let key = "\(d.messageID):\(d.cardKey)", prev = choiceStates[key]
        let optimistic = ChatChoiceState(
            messageID: d.messageID, cardKey: d.cardKey, cardID: d.cardID.isEmpty ? (prev?.cardID ?? "") : d.cardID,
            cardKind: d.cardKind.isEmpty ? (prev?.cardKind ?? "choice") : d.cardKind, cardTopic: d.cardTopic.isEmpty ? (prev?.cardTopic ?? "") : d.cardTopic,
            cardTitle: d.cardTitle.isEmpty ? (prev?.cardTitle ?? "") : d.cardTitle,
            disposition: d.updateReason ? (prev?.disposition ?? d.disposition) : d.disposition,
            status: d.updateReason ? (prev?.status ?? (d.disposition == "proceed" ? "submitted" : "declined")) : (d.disposition == "proceed" ? "submitted" : "declined"),
            selectedOptionIDs: d.updateReason ? (prev?.selectedOptionIDs ?? d.selectedOptionIDs) : d.selectedOptionIDs,
            selectedLabels: d.updateReason ? (prev?.selectedLabels ?? d.selectedLabels) : d.selectedLabels,
            unselectedLabels: d.updateReason ? (prev?.unselectedLabels ?? d.unselectedLabels) : d.unselectedLabels,
            reason: d.updateReason ? d.reason : (d.disposition == "proceed" ? "" : d.reason),
            replyMessageID: prev?.replyMessageID, operationID: operationID.uuidString.lowercased(), updatedAt: now().timeIntervalSince1970)
        func downgradeQuickReply() async -> ChoiceRespondResponse? {
            let reply = d.replyText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reply.isEmpty, (try? enqueueIndependentMessage(reply)) != nil else { return nil }
            choiceStates[key] = optimistic; feedbackSyncEpoch &+= 1; scheduleCheckpointSave()
            if conversation == nil { await discoverConversation() }
            await deliverPending(userInitiated: true)
            return ChoiceRespondResponse(ok: true, changed: true, choiceState: optimistic)
        }
        if conversation != nil && !supportsChatFeedback {
            if d.disposition == "proceed", d.sendReply {
                if let r = await downgradeQuickReply() { return r }
                feedbackSyncEpoch &+= 1; return nil
            }
            if !d.updateReason { choiceStates[key] = optimistic; scheduleCheckpointSave() }
            feedbackSyncEpoch &+= 1; return nil
        }
        st.feedbackMutationCounter &+= 1; let tok = st.feedbackMutationCounter
        st.pendingChoiceMutations[key] = tok; choiceStates[key] = optimistic
        do {
            let resp = try await request(source: "choiceRespond") { try await client.respondToChoice(d, operationID: operationID) }
            if st.pendingChoiceMutations[key] == tok {
                st.pendingChoiceMutations.removeValue(forKey: key)
                if let auth = resp.choiceState { choiceStates[key] = auth }
                feedbackSyncEpoch &+= 1
            }
            if let run = resp.run, !run.runID.isEmpty { _ = try? applyLiveRun(run); if subscription == nil { await receiveSharedMessages() } }
            scheduleCheckpointSave(); return resp
        } catch {
            if case AgentClientError.http(404, let code, _, _) = error, !supportsChatFeedback, code != "not_found", d.disposition == "proceed", d.sendReply {
                let reply = d.replyText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !reply.isEmpty, (try? enqueueIndependentMessage(reply)) != nil {
                    if st.pendingChoiceMutations[key] == tok { st.pendingChoiceMutations.removeValue(forKey: key); choiceStates[key] = optimistic; feedbackSyncEpoch &+= 1 }
                    scheduleCheckpointSave(); if conversation == nil { await discoverConversation() }; await deliverPending(userInitiated: true)
                    return ChoiceRespondResponse(ok: true, changed: true, choiceState: optimistic)
                }
            }
            if st.pendingChoiceMutations[key] == tok { st.pendingChoiceMutations.removeValue(forKey: key); choiceStates[key] = prev; feedbackSyncEpoch &+= 1 }
            return nil
        }
    }

    public func refreshConversationFeedbackIncremental() async {
        guard canContactServer, !serverIsThrottling else { return }
        let gen = st.lifetime, initialTs = feedbackServerTs; var changed = false
        do {
            for _ in 0..<10 {
                let before = feedbackServerTs
                let snap = try await request(source: "feedbackSync", bestEffort: true) { try await client.fetchConversationFeedback(afterTs: before) }
                guard gen == st.lifetime else { return }
                for (mid, r) in snap.messageFeedback where st.pendingFeedbackMutations[mid] == nil && messageFeedback[mid] != r { messageFeedback[mid] = r; changed = true }
                for mid in snap.clearedMessageIDs where st.pendingFeedbackMutations[mid] == nil && messageFeedback.removeValue(forKey: mid) != nil { changed = true }
                for (k, s) in snap.choiceStates where st.pendingChoiceMutations[k] == nil && choiceStates[k] != s { choiceStates[k] = s; changed = true }
                if let ts = snap.serverTs { feedbackServerTs = max(feedbackServerTs ?? 0, ts) }
                guard snap.hasMore, let nextTs = snap.serverTs, nextTs > (before ?? -1) else { break }
            }
            if changed || feedbackServerTs != initialTs { scheduleCheckpointSave() }
        } catch {}
    }

    private func scheduleIncrementalFeedbackRefresh() {
        if st.feedbackRefreshTask != nil { st.feedbackRefreshPending = true; return }
        let gen = st.lifetime
        st.feedbackRefreshTask = Task { @MainActor [weak self] in
            defer { if let self, self.st.lifetime == gen { self.st.feedbackRefreshTask = nil; self.st.feedbackRefreshPending = false } }
            guard let self else { return }
            repeat { self.st.feedbackRefreshPending = false; await self.refreshConversationFeedbackIncremental() } while self.st.feedbackRefreshPending && !Task.isCancelled && self.st.lifetime == gen
        }
    }

    private func mergeEmbeddedFeedback(from page: ConversationPage) {
        page.messageFeedback?.forEach { if st.pendingFeedbackMutations[$0.key] == nil, messageFeedback[$0.key] != $0.value { messageFeedback[$0.key] = $0.value } }
        page.choiceStates?.forEach { if st.pendingChoiceMutations[$0.key] == nil, choiceStates[$0.key] != $0.value { choiceStates[$0.key] = $0.value } }
    }

    private func applySnapshotFeedback(messageFeedback incoming: [String: String]?, choiceStates choices: [String: ChatChoiceState]?, pageMessageIDs: Set<String>) {
        if let incoming {
            var next = messageFeedback
            for id in pageMessageIDs where st.pendingFeedbackMutations[id] == nil { next[id] = incoming[id] }
            for (id, r) in incoming where st.pendingFeedbackMutations[id] == nil { next[id] = r }
            if next != messageFeedback { messageFeedback = next }
        }
        if let choices {
            var next = choiceStates
            for (k, s) in choices where st.pendingChoiceMutations[k] == nil { next[k] = s }
            if next != choiceStates { choiceStates = next }
        }
    }

    public func invalidateLearnedPreferencesCache() { st.learnedPreferencesGeneration &+= 1; st.cachedLearnedPreferences = nil }
    public func fetchLearnedPreferences(minimumInterval: TimeInterval = 0) async throws -> LearnedPreferencesResponse {
        if minimumInterval > 0, let c = st.cachedLearnedPreferences, now().timeIntervalSince(c.fetchedAt) < minimumInterval { return c.value }
        let gen = st.learnedPreferencesGeneration, fetched = try await request(source: "learnedPreferences") { try await client.fetchLearnedPreferences() }
        if st.learnedPreferencesGeneration == gen { st.cachedLearnedPreferences = (fetched, now()) }
        return fetched
    }
    public func decideLearnedPreferenceProposal(proposalID: String, action: String, operationID: UUID = UUID()) async throws -> LearnedPreferenceDecideResponse {
        let r = try await request(source: "learnedPreferencesDecide") { try await client.decideLearnedPreferenceProposal(proposalID: proposalID, action: action, operationID: operationID) }
        invalidateLearnedPreferencesCache(); return r
    }
    public func editLearnedPreference(ruleID: String, ruleText: String, operationID: UUID = UUID()) async throws -> LearnedPreferenceEditResponse {
        let r = try await request(source: "learnedPreferencesEdit") { try await client.editLearnedPreference(ruleID: ruleID, ruleText: ruleText, operationID: operationID) }
        invalidateLearnedPreferencesCache(); return r
    }
    public func revokeLearnedPreference(ruleID: String, restore: Bool = false, operationID: UUID = UUID()) async throws -> LearnedPreferenceRevokeResponse {
        let r = try await request(source: "learnedPreferencesRevoke") { try await client.revokeLearnedPreference(ruleID: ruleID, restore: restore, operationID: operationID) }
        invalidateLearnedPreferencesCache(); return r
    }

    public func refreshScheduledTasks() async throws {
        guard canContactServer else { throw CancellationError() }
        let gen = st.lifetime, fetched = try await client.scheduledTasks()
        try Task.checkCancellation(); guard gen == st.lifetime else { throw CancellationError() }
        scheduledTasks = fetched; scheduledTasksLoaded = true
    }
    public func toggleScheduledTask(_ task: ScheduledTask, enabled: Bool) async throws {
        guard canContactServer else { throw CancellationError() }
        let gen = st.lifetime, prev = scheduledTasks.first { $0.id == task.id }?.enabled ?? task.enabled
        if let i = scheduledTasks.firstIndex(where: { $0.id == task.id }) { scheduledTasks[i].enabled = enabled }
        do {
            let u = try await client.toggleScheduledTask(id: task.id, enabled: enabled)
            guard gen == st.lifetime else { throw CancellationError() }
            if let i = scheduledTasks.firstIndex(where: { $0.id == u.id }) { scheduledTasks[i] = u } else { scheduledTasks.append(u) }
        } catch {
            if gen == st.lifetime, let i = scheduledTasks.firstIndex(where: { $0.id == task.id }) { scheduledTasks[i].enabled = prev }
            throw error
        }
    }
    public func deleteScheduledTask(id: String) async throws {
        guard canContactServer else { throw CancellationError() }
        let gen = st.lifetime; try await client.deleteScheduledTask(id: id)
        guard gen == st.lifetime else { throw CancellationError() }
        scheduledTasks.removeAll { $0.id == id }
    }
    public func runScheduledTaskNow(id: String) async throws -> ScheduledTaskRunReceipt {
        guard canContactServer else { throw CancellationError() }
        let gen = st.lifetime, receipt = try await client.runScheduledTask(id: id)
        guard gen == st.lifetime else { throw CancellationError() }
        if let i = scheduledTasks.firstIndex(where: { $0.id == id }) { scheduledTasks[i].lastRunStatus = ScheduledTask.RunStatus.running.rawValue }
        Task { @MainActor [weak self] in guard let self, self.st.lifetime == gen else { return }; _ = try? await self.refreshWorkOverview(); _ = try? await self.refreshScheduledTasks() }
        return receipt
    }

    private func deliverPendingControl(_ send: () async throws -> Void, remove: () -> Void) async throws {
        do { try await request(send) }
        catch {
            if case AgentClientError.http(let s, _, _, _) = error, [400, 404, 409].contains(s) { remove(); try persist(tasks: tasks, draft: draft) }
            throw error
        }
        remove(); try persist(tasks: tasks, draft: draft); failures[.control] = nil
    }
    private func cancel(id: String, generation: Int, targetRunID: String? = nil) async {
        if pendingCancellations[id] == nil { pendingCancellations[id] = Cancellation(operationID: UUID(), generation: generation, targetRunID: targetRunID) }
        do { try persist(tasks: tasks, draft: draft); try await sendCancellation(id); await receiveSharedMessages() } catch { recordControlFailure(error) }
    }
    private func sendCancellation(_ id: String) async throws {
        guard let v = pendingCancellations[id] else { return }
        try await deliverPendingControl({ try await client.cancelWork(id: id, operationID: v.operationID, generation: v.generation, targetRunID: v.targetRunID) },
                                        remove: { pendingCancellations.removeValue(forKey: id) })
    }
    private func deliverCancellations() async {
        for id in Array(pendingCancellations.keys) { guard canContactServer, nextConnectionAttempt == nil else { return }; do { try await sendCancellation(id) } catch { recordControlFailure(error) } }
    }
    public func retryReport(_ work: ConversationWork) async {
        guard work.reportRetryAvailable == true, controlsInFlight.insert(work.id).inserted else { return }
        defer { controlsInFlight.remove(work.id) }
        if pendingReports[work.id] == nil { pendingReports[work.id] = UUID() }
        do { try persist(tasks: tasks, draft: draft); try await sendReport(work.id); await receiveSharedMessages() } catch { recordControlFailure(error) }
    }
    private func sendReport(_ id: String) async throws {
        guard let op = pendingReports[id] else { return }
        try await deliverPendingControl({ try await client.retryReport(id: id, operationID: op) }, remove: { pendingReports.removeValue(forKey: id) })
    }
    private func deliverReports() async {
        for id in Array(pendingReports.keys) { guard canContactServer, nextConnectionAttempt == nil else { return }; do { try await sendReport(id) } catch { recordControlFailure(error) } }
    }
    public func resolveUnknown(_ run: AgentRun) async {
        guard controlsInFlight.insert(run.runID).inserted else { return }
        defer { controlsInFlight.remove(run.runID) }
        do { try await request { try await client.resolveUnknown(run: run) }; failures[.control] = nil; await refresh() } catch { recordControlFailure(error) }
    }

    public func markVisibleMessagesRead(through sequence: Int) async -> Bool {
        guard conversation != nil, messages.contains(where: { $0.seq == sequence && $0.sourceSession == nil }) else { return false }
        st.needsHistoryBadgeBaseline = false; st.historyBadgeBaselineSeq = nil
        if let last = lastSeenMessageSequence, sequence > last { lastSeenMessageSequence = sequence; scheduleCheckpointSave() }
        commitUnreadState()
        guard lastSeenMessageSequence != nil else { return false }
        return await sendReadReceipt(through: sequence)
    }

    private func sendReadReceipt(through sequence: Int) async -> Bool {
        guard canContactServer, sequence > st.visibleReadSeq else { return false }
        st.pendingReadSeq = max(st.pendingReadSeq, sequence)
        guard !st.sendingReadReceipt else { return false }
        st.sendingReadReceipt = true; defer { st.sendingReadReceipt = false }
        do {
            while st.pendingReadSeq > st.visibleReadSeq {
                let through = st.pendingReadSeq
                try await request { try await client.markConversationRead(through: through) }
                st.visibleReadSeq = max(st.visibleReadSeq, through)
            }
            return true
        } catch { return false }
    }

    private func flushPendingReadReceiptIfNeeded() {
        guard conversation != nil, canContactServer, !st.sendingReadReceipt, let target = lastSeenMessageSequence, target > st.visibleReadSeq else { return }
        Task { @MainActor [weak self] in _ = await self?.sendReadReceipt(through: target) }
    }

    private func reconcile(_ id: UUID) async {
        guard let original = tasks.first(where: { $0.id == id }), let run = original.run else { return }
        do {
            let snap = try await request { try await client.run(id: run.runID) }
            guard snap.runID == run.runID, !snap.runID.isEmpty, snap.sessionID == original.sessionID else { throw StoreError.invalidResponse }
            try update(id) {
                $0.run = snap; $0.lastConfirmedAt = now(); $0.lastError = nil
                $0.needsReview = !Self.knownRunStatuses.contains(snap.status)
                if snap.status == "not_applied" { $0.needsReview = true; $0.lastError = String(localized: "补充未送达，可改为新消息。") }
                else if $0.needsReview { $0.lastError = StoreError.unknownOutcome.localizedDescription }
            }
            failures[.delivery] = nil; observeReplyIfNeeded(id)
        } catch { record(error, id: id) }
    }

    private func canSubmitConcurrently(_ task: RemoteTask) -> Bool {
        task.sessionID == sharedSessionID && task.targetRunID == nil && task.targetWorkID == nil
            && (task.attachments?.isEmpty ?? true) && task.backgroundMessageIDs == nil
    }

    private func deliverPending(userInitiated: Bool = false) async {
        guard canContactServer, !serverIsThrottling else { return }
        if nextConnectionAttempt != nil { st.freshUserTaskIDs.removeAll(); return }
        if !userInitiated && (!inFlightSubmissions.isEmpty || st.serialSubmissionInFlight) { return }
        var attempted: Set<UUID> = []
        while let next = tasks.first(where: { t in
            let busy = !inFlightSubmissions.isEmpty || st.serialSubmissionInFlight
            let concurrent = canSubmitConcurrently(t)
            return Self.isEligibleForOutboxDelivery(t) && !inFlightSubmissions.contains(t.id) && !attempted.contains(t.id)
                && (!busy || (userInitiated && concurrent && st.freshUserTaskIDs.contains(t.id))) && (concurrent || !st.serialSubmissionInFlight)
        }) {
            guard !Task.isCancelled, canContactServer, !serverIsThrottling else { return }
            if nextConnectionAttempt != nil { st.freshUserTaskIDs.removeAll(); return }
            attempted.insert(next.id); st.freshUserTaskIDs.remove(next.id)
            let concurrent = canSubmitConcurrently(next)
            inFlightSubmissions.insert(next.id); if !concurrent { st.serialSubmissionInFlight = true }
            defer { inFlightSubmissions.remove(next.id); if !concurrent { st.serialSubmissionInFlight = false } }
            await submit(next.id)
        }
    }

    private func submit(_ id: UUID, repairConnection: Bool = true) async {
        guard let original = tasks.first(where: { $0.id == id }), original.run == nil, !original.needsReview else { return }
        guard original.sessionID != sharedSessionID || conversation != nil else { return }
        var activeUploadBox: (attachmentID: UUID, box: AttachmentUploadProgressBox)? = nil
        do {
            if original.retryableDeliveryError == true, original.lastError != nil {
                try? update(id, persistImmediately: false) { $0.lastError = nil; $0.retryableDeliveryError = nil }
            }
            if original.firstAttemptAt == nil {
                if original.attachments?.contains(where: { $0.recording != nil }) == true {
                    if conversation?.capabilities.recordingReferences != true { await discoverConversation(refreshContract: true) }
                    guard conversation?.capabilities.recordingReferences == true else {
                        guard connectionState == .ready, !st.refreshConversationOnRecovery else { return }
                        throw StoreError.unsupportedRecordingReferences
                    }
                }
                try update(id, persistImmediately: false) { $0.deliveryStartedAt = now() }
                if original.backgroundMessageIDs == nil { try await prepareSubmission?(original) }
                try Task.checkCancellation()
                try update(id, persistImmediately: false) { $0.sourcesPreparedAt = now() }
                let guarantee: AgentCapabilities.Features.Idempotency?
                if original.sessionID == sharedSessionID, let shared = conversation?.capabilities.messageIdempotency { guarantee = shared }
                else {
                    let caps = try await submissionCapabilities()
                    guard caps.features.runSubmission == true else { throw StoreError.unsupportedServer }
                    guarantee = caps.features.runsIdempotency
                }
                guard let guarantee, guarantee.supported == true, guarantee.durable == true, let ret = guarantee.retentionSeconds, ret > 120 else { throw StoreError.unsupportedServer }
                let start = now()
                try update(id) { $0.firstAttemptAt = start; $0.replayBefore = start.addingTimeInterval(TimeInterval(ret - 60)) }
            }
            guard let current = tasks.first(where: { $0.id == id }), let deadline = current.replayBefore, now() < deadline else {
                try update(id) { $0.needsReview = true; $0.lastError = StoreError.expiredReceipt.localizedDescription }
                if original.backgroundMessageIDs != nil { failures[.delivery] = StoreError.expiredReceipt.localizedDescription }
                return
            }
            activeOutboxSubmissions.insert(id); defer { activeOutboxSubmissions.remove(id) }
            var submissionAttachments = current.attachments
            if original.sessionID == sharedSessionID, let pendingAtts = submissionAttachments, pendingAtts.contains(where: { $0.data != nil && $0.assetSHA256 == nil }) {
                let inlineTotal = pendingAtts.filter { $0.kind == .image && $0.assetSHA256 == nil }.reduce(0) { $0 + ($1.data?.count ?? 0) }
                let requiresBin = pendingAtts.contains { item in
                    guard let raw = item.data, item.assetSHA256 == nil else { return false }
                    return item.kind != .image || raw.count > AgentAttachment.maxInlineLegacyImageBytes || !["image/jpeg", "image/png"].contains(item.mediaType.lowercased())
                } || inlineTotal > AgentAttachment.maxInlineLegacyTotalImageBytes
                var supportsBin = conversation?.capabilities.binaryAttachmentUpload == true
                if (requiresBin && !supportsBin) || (supportsBin && conversation?.capabilities.resumableAttachmentUpload == nil && !st.conversationCapabilitiesProbed) {
                    await discoverConversation(refreshContract: true); supportsBin = conversation?.capabilities.binaryAttachmentUpload == true
                }
                if requiresBin && !supportsBin { guard connectionState == .ready, !st.refreshConversationOnRecovery else { return }; throw StoreError.unsupportedBinaryAttachmentUpload }
                if supportsBin {
                    let resumable = conversation?.capabilities.resumableAttachmentUpload == true
                    var resolved = pendingAtts
                    markPendingVideoUploads(in: resolved, phase: .uploading)
                    for i in resolved.indices {
                        guard tasks.first(where: { $0.id == id })?.deliveryFailure != .uploadCancelled else { return }
                        let item = resolved[i]; guard let raw = item.data, item.assetSHA256 == nil else { continue }
                        let expected = Self.sha256Hex(raw), gen = st.transportRecoveryGeneration, attemptID = UUID()
                        let trackVideo = item.isVideoDocument
                        let progressBox = AttachmentUploadProgressBox(trackVideo ? (attachmentUploadStates[item.id]?.receivedBytes ?? 0) : 0)
                        let probeFirst = original.firstAttemptAt != nil || progressBox.value > 0
                        let progressHandler: (@Sendable (Int, Int) -> Void)?
                        if trackVideo {
                            progressHandler = { [weak self] received, total in
                                progressBox.set(received)
                                Task { @MainActor [weak self] in
                                    guard let self,
                                          let active = self.pendingAttachmentUploads[id],
                                          active.attemptID == attemptID,
                                          active.attachmentID == item.id,
                                          self.tasks.first(where: { $0.id == id })?.deliveryFailure != .uploadCancelled else { return }
                                    self.setAttachmentUploadState(.init(phase: .uploading, receivedBytes: received, totalBytes: total), for: item.id)
                                }
                            }
                        } else {
                            progressHandler = nil
                        }
                        let uploadTask = Task { [client] in
                            try await client.uploadConversationAttachment(
                                raw, mediaType: item.mediaType, filename: item.name, operationID: item.id,
                                resumable: resumable, probeServerOffsetFirst: probeFirst, onProgress: progressHandler
                            )
                        }
                        if trackVideo { activeUploadBox = (item.id, progressBox) }
                        pendingAttachmentUploads[id] = (generation: gen, attachmentID: item.id, attemptID: attemptID, progressBox: progressBox, task: uploadTask)
                        defer { if pendingAttachmentUploads[id]?.attemptID == attemptID { pendingAttachmentUploads.removeValue(forKey: id) } }
                        let receipt = try await request { try await withTaskCancellationHandler { try await uploadTask.value } onCancel: { uploadTask.cancel() } }
                        try Task.checkCancellation()
                        guard tasks.first(where: { $0.id == id })?.deliveryFailure != .uploadCancelled else { return }
                        guard receipt.assetSHA256 == expected else { throw StoreError.invalidResponse }
                        await Self.writeCachedAttachment(raw, sha256: receipt.assetSHA256)
                        let updatedItem = item.withUploadedAsset(sha256: receipt.assetSHA256); resolved[i] = updatedItem
                        try update(id) { t in
                            t.lastError = nil; t.retryableDeliveryError = nil
                            if var cur = t.attachments, let idx = cur.firstIndex(where: { $0.id == item.id }) { cur[idx] = updatedItem; t.attachments = cur } else { t.attachments = resolved }
                        }
                        if trackVideo {
                            activeUploadBox = nil
                            attachmentUploadStates.removeValue(forKey: item.id)
                        }
                        submissionAttachments = resolved
                    }
                }
            }
            guard tasks.first(where: { $0.id == id })?.deliveryFailure != .uploadCancelled else { return }
            if original.replyTo != nil && conversation?.capabilities.messageReplies == nil && !st.conversationCapabilitiesProbed { await discoverConversation(refreshContract: true) }
            let structured = conversation?.capabilities.messageReplies == true
            let wireReply = structured ? original.replyTo : nil
            let wireInput = (!structured && original.replyTo != nil) ? Self.fallbackQuotedWireInput(original.input, replyTo: original.replyTo!) : original.input
            let receipt: AgentRun; var events: AsyncThrowingStream<AgentRunEvent, Error>?
            if conversation?.capabilities.conversationEvents != true && conversation?.capabilities.messageStreaming == true && original.sessionID == sharedSessionID {
                let feed = try await request { try await client.submitMessageFeed(input: wireInput, operationID: id, targetRunID: original.targetRunID, generation: original.targetGeneration, workID: original.targetWorkID, attachments: submissionAttachments, replyTo: wireReply) }
                receipt = feed.receipt; events = feed.events
            } else if conversation != nil && original.sessionID == sharedSessionID {
                let atts = submissionAttachments
                let post = Task { [client] in try await client.submitMessage(input: wireInput, operationID: id, targetRunID: original.targetRunID, generation: original.targetGeneration, workID: original.targetWorkID, attachments: atts, replyTo: wireReply) }
                pendingMessagePosts[id] = post; defer { pendingMessagePosts.removeValue(forKey: id) }
                receipt = try await request { try await withTaskCancellationHandler { try await post.value } onCancel: { post.cancel() } }
            } else {
                receipt = try await request { try await client.submit(input: wireInput, sessionID: original.sessionID, operationID: id) }
            }
            guard !receipt.runID.isEmpty, receipt.sessionID == nil || receipt.sessionID == original.sessionID else { throw StoreError.invalidResponse }
            markConnectionReady()
            try update(id) {
                if $0.lastConfirmedAt == nil { $0.run = receipt }
                $0.lastError = nil; $0.admittedAt = $0.admittedAt ?? now()
                if receipt.status == "not_applied" { $0.needsReview = true; $0.lastError = String(localized: "补充未送达，可改为新消息。") }
            }
            clearAttachmentUploadStates(for: id)
            observeReplyIfNeeded(id, events: events)
            if original.sessionID == sessionID { await adoptLegacyConversationIfNeeded() }
        } catch {
            if tasks.first(where: { $0.id == id })?.deliveryFailure == .uploadCancelled { return }
            if (AgentTransportFailure.isTransient(error) || AgentTransportFailure.isCancelled(error)), tasks.first(where: { $0.id == id })?.run != nil { return }
            let timedOutLargeAtt = (error as? URLError)?.code == .timedOut && original.attachments?.contains(where: { $0.data != nil || ($0.text?.utf8.count ?? 0) > 32 * 1024 }) == true
            if repairConnection, !timedOutLargeAtt, Self.isRepairableSocketFailure(error), tasks.first(where: { $0.id == id })?.firstAttemptAt != nil {
                nextConnectionAttempt = nil; await submit(id, repairConnection: false); return
            }
            if !AgentTransportFailure.isCancelled(error), let currentTask = tasks.first(where: { $0.id == id }), currentTask.run == nil {
                markPendingVideoUploads(
                    in: currentTask.attachments ?? [],
                    phase: .failed,
                    errorMessage: error.localizedDescription,
                    activeBox: activeUploadBox
                )
            }
            record(error, id: id)
        }
    }

    private func submissionCapabilities() async throws -> AgentCapabilities {
        if let c = st.cachedCapabilities, now() < c.until { return c.value }
        if let l = st.loadingCapabilities { return try await l.value }
        let t = Task { try await request { try await client.capabilities() } }
        st.loadingCapabilities = t; defer { st.loadingCapabilities = nil }
        let val = try await t.value; try Task.checkCancellation()
        st.cachedCapabilities = (val, now().addingTimeInterval(60)); return val
    }

    nonisolated private static func shouldPersistImmediately(_ event: AgentRunEvent, existingFirstText: Date?) -> Bool {
        ["message.committed", "message.interim", "run.completed", "run.failed", "run.cancelled", "run.interrupted", "replay.truncated"].contains(event.event)
            || (existingFirstText == nil && event.event == "message.delta" && event.delta?.isEmpty == false)
    }

    private func pruneSharedRunReplies() {
        guard !sharedRunReplies.isEmpty else { return }
        let local = Set(tasks.compactMap { $0.run?.runID }), activeShared = Set(sharedRuns.lazy.filter { !$0.isTerminal }.map(\.runID))
        for rid in Array(sharedRunReplies.keys) where local.contains(rid) || !activeShared.contains(rid) { sharedRunReplies.removeValue(forKey: rid) }
    }

    private func stripConfirmedAttachmentPayloads(_ source: [RemoteTask]) -> [RemoteTask] {
        guard source.contains(where: { $0.attachments?.contains(where: { $0.data != nil }) == true }) else { return source }
        let ops = Set(messages.compactMap(\.operationID)), runs = Set(messages.lazy.filter { $0.role == "user" }.compactMap(\.runID))
        return source.map { t in
            guard let run = t.run, run.status != "not_applied", let atts = t.attachments, atts.contains(where: { $0.data != nil }),
                  ops.contains(t.id) || runs.contains(run.runID) || run.isTerminal || conversation == nil else { return t }
            var copy = t; copy.attachments = atts.map { $0.strippingRawPayload() }; return copy
        }
    }

    private func observeReplyIfNeeded(_ id: UUID, events: AsyncThrowingStream<AgentRunEvent, Error>? = nil) {
        guard conversation?.capabilities.conversationEvents != true, observing != nil, st.eventTasks[id] == nil,
              let task = tasks.first(where: { $0.id == id }), !task.isFinished, !task.needsReview,
              task.reply?.streamUnavailable != true, let runID = task.run?.runID else { return }
        let obs = UUID(); st.eventTaskIDs[id] = obs
        st.eventTasks[id] = Task { [weak self, client] in
            defer { if self?.st.eventTaskIDs[id] == obs { self?.st.eventTasks[id] = nil; self?.st.eventTaskIDs[id] = nil } }
            do {
                let handle: @MainActor (AgentRunEvent) throws -> Void = { [weak self] ev in
                    let imm = Self.shouldPersistImmediately(ev, existingFirstText: self?.tasks.first { $0.id == id }?.firstTextReceivedAt)
                    try self?.receive(ev, for: id, persistImmediately: imm); if !imm { self?.scheduleCheckpointSave() }
                }
                if let events { for try await ev in events { try Task.checkCancellation(); try handle(ev) } }
                else { try await client.observe(runID: runID, after: task.reply?.sequence) { ev in try await handle(ev) } }
                if let self, self.st.draftDirty || self.st.journalDirty { self.persistInBackground(tasksChanged: self.st.journalDirty) }
            } catch {
                guard !Task.isCancelled else { return }
                if let self, self.st.draftDirty || self.st.journalDirty { self.persistInBackground(tasksChanged: self.st.journalDirty) }
                if case AgentClientError.http(401, _, _, _) = error { self?.recordConnectionFailure(error); return }
                if case AgentClientError.http(404, _, _, _) = error {
                    do { try self?.update(id) { if $0.reply == nil { $0.reply = RemoteReply() }; $0.reply?.streamUnavailable = true } }
                    catch { self?.failures[.storage] = error.localizedDescription }
                }
            }
        }
    }

    private func receive(_ event: AgentRunEvent, for id: UUID, persistImmediately: Bool = true) throws {
        try Task.checkCancellation()
        guard let task = tasks.first(where: { $0.id == id }), task.run?.runID == event.runID else { throw StoreError.invalidResponse }
        if event.event == "message.committed" {
            guard conversation != nil, let msg = event.message, msg.role == "assistant", msg.runID == event.runID,
                  msg.seq > 0, !msg.id.isEmpty, !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw StoreError.invalidResponse }
            let prev = messages; var incoming = [msg]
            if let input = event.input {
                let matches = input.content == task.input || (task.replyTo.map { input.content == Self.fallbackQuotedWireInput(task.input, replyTo: $0) } ?? false)
                guard input.role == "user", input.runID == event.runID, input.operationID == task.id, matches, input.seq > 0, input.seq < msg.seq, !input.id.isEmpty else { throw StoreError.invalidResponse }
                incoming.insert(input, at: 0)
            } else if !messages.contains(where: { $0.role == "user" && $0.runID == event.runID }) { return }
            for row in incoming {
                if let ex = messages.first(where: { $0.id == row.id }) { guard ex.seq == row.seq, ex.role == row.role, ex.content == row.content else { throw StoreError.invalidResponse } }
                else { guard !messages.contains(where: { $0.seq == row.seq }) else { throw StoreError.invalidResponse } }
            }
            let known = Set(messages.map(\.id))
            messages = (messages + incoming.filter { !known.contains($0.id) }).sorted { $0.seq < $1.seq }
            do {
                let dirtyIDs = incoming.map(\.id)
                try update(id, persistImmediately: persistImmediately, dirtyMessageIDs: dirtyIDs, asyncOffMain: hasDirtyBinaryAttachments(extraTaskIDs: [id], extraMessageIDs: dirtyIDs)) {
                    if $0.firstCommittedTextAt == nil { $0.firstCommittedTextAt = now() }
                }
            } catch { messages = prev; throw error }
        }
        var reply = task.reply ?? RemoteReply(); reply.apply(event)
        if reply != task.reply {
            var started = false
            try update(id, persistImmediately: persistImmediately, asyncOffMain: hasDirtyBinaryAttachments(extraTaskIDs: [id])) {
                $0.reply = reply
                if $0.firstTextReceivedAt == nil, event.event == "message.delta", event.delta?.isEmpty == false { $0.firstTextReceivedAt = now(); started = true }
            }
            if started { onAssistantReplyStart?() }
        }
    }

    private func record(_ error: Error, id: UUID) {
        if AgentTransportFailure.isCancelled(error) { return }
        do {
            try update(id) {
                $0.lastError = error.localizedDescription; $0.retryableDeliveryError = AgentTransportFailure.isTransient(error)
                switch error {
                case StoreError.unsupportedRecordingReferences, StoreError.unsupportedBinaryAttachmentUpload: $0.deliveryFailure = .macUpgradeRequired; $0.needsReview = true
                case StoreError.recordingReferenceChanged, AgentClientError.http(409, "recording_reference_changed", _, _):
                    $0.deliveryFailure = .recordingReferenceChanged; $0.lastError = StoreError.recordingReferenceChanged.localizedDescription; $0.needsReview = true
                case AgentClientError.http(409, "upload_offset_mismatch", _, _), AgentClientError.http(400, "digest_mismatch", _, _): $0.retryableDeliveryError = true
                case AgentClientError.http(let s, _, _, _) where [400, 403, 404, 409, 410, 413, 422].contains(s): $0.needsReview = true
                case is StoreError: $0.needsReview = true
                default: break
                }
            }
            if tasks.first(where: { $0.id == id }).map({ $0.backgroundMessageIDs != nil && $0.needsReview }) == true { failures[.delivery] = error.localizedDescription }
        } catch { failures[.storage] = error.localizedDescription }
    }

    private func startConversationSubscription(respectBackoff: Bool = false) {
        if subscription?.isRunning == false { subscription = nil }
        if respectBackoff, let d = nextConnectionAttempt, now() < d { return }
        guard subscription == nil, !serverIsThrottling, conversation?.capabilities.conversationEvents == true,
              canContactServer, connectionState != .unavailable, let owner = st.observationID else { return }
        subscription = ConversationSubscription(
            client: client, includeDomains: conversation?.capabilities.domainEvents == true,
            cursor: { [weak self] in self?.eventCursor }, deltaAfterSeq: { [weak self] in self?.deltaSnapshotAfterSeq },
            snapshot: { [weak self] v in guard let self, self.st.observationID == owner, self.canContactServer else { throw CancellationError() }; try self.applyConversationSnapshot(v) },
            event: { [weak self] v in guard let self, self.st.observationID == owner, self.canContactServer else { throw CancellationError() }; try self.applyConversationEvent(v) },
            failed: { [weak self] error in
                guard let self, self.st.observationID == owner else { return }
                if self.st.journalDirty { self.persistInBackground(tasksChanged: true) } else if self.st.draftDirty { self.persistDraftInBackground() }
                if !self.confirmedInCurrentForeground, !self.st.absorbedInitialStreamSocketFailure, self.connectionState == .ready, AgentTransportFailure.isTransient(error) {
                    self.st.absorbedInitialStreamSocketFailure = true; self.onConnectionDiagnostic?("conversationSubscription", .ready, error, nil)
                    self.failures[.synchronization] = self.connectionErrorDescription(error); return
                }
                self.recordConnectionFailure(error, operation: "conversationSubscription")
                self.failures[.synchronization] = self.connectionErrorDescription(error)
                if error is StoreError || error is DecodingError { self.markUnavailable(error, operation: "conversationSubscription") }
            }, onConnectionStateChanged: { [weak self] _ in self?.notifyForegroundChatSyncChangedIfNeeded() })
    }

    func mergeConversationMessages(_ incoming: [ConversationMessage], fromHistory: Bool) throws {
        guard !incoming.isEmpty else { return }
        let idxByID = Dictionary(messages.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        let seqs = Set(messages.lazy.map(\.seq))
        for m in incoming {
            guard m.seq > 0, !m.id.isEmpty, ["user", "assistant"].contains(m.role) else { throw StoreError.invalidResponse }
            if let i = idxByID[m.id] {
                let s = messages[i]; guard s.seq == m.seq, s.role == m.role else { throw StoreError.invalidResponse }
                if s.content != m.content {
                    guard m.role == "assistant", m.sourceKey?.hasPrefix("dream-briefing:") == true, s.sourceKey?.hasPrefix("dream-briefing:") != false,
                          s.createdAt == m.createdAt, s.runID == nil, m.runID == nil, s.operationID == nil, m.operationID == nil else { throw StoreError.invalidResponse }
                    if fromHistory { messages[i] = m }; continue
                }
                if s.runID != m.runID || s.operationID != m.operationID || (m.deliveryState != nil && s.deliveryState != m.deliveryState) || (m.attachments != nil && s.attachments != m.attachments) || (m.workRef != nil && s.workRef != m.workRef) || (m.notificationKind != nil && s.notificationKind != m.notificationKind) {
                    var u = m
                    u.deliveryState = m.deliveryState ?? s.deliveryState
                    u.attachments = m.attachments ?? s.attachments
                    u.workRef = m.workRef ?? s.workRef
                    u.notificationKind = m.notificationKind ?? s.notificationKind
                    messages[i] = u
                }
            } else { guard !seqs.contains(m.seq) else { throw StoreError.invalidResponse } }
        }
        let adds = incoming.filter { idxByID[$0.id] == nil }
        if !adds.isEmpty { messages = (messages + adds).sorted { $0.seq < $1.seq } }
        messageCursor = max(messageCursor, incoming.map(\.seq).max() ?? 0)
        pruneAttachmentUploadStates()
    }

    @discardableResult
    private func applyLiveRun(_ run: AgentRun) throws -> UUID? {
        guard !run.runID.isEmpty else { throw StoreError.invalidResponse }
        if !run.isTerminal, let s = sharedRuns.first(where: { $0.runID == run.runID }) ?? tasks.first(where: { $0.run?.runID == run.runID })?.run,
           s.isTerminal, (run.executionGeneration ?? 0) <= (s.executionGeneration ?? 0) { return nil }
        if let i = sharedRuns.firstIndex(where: { $0.runID == run.runID }) { if sharedRuns[i] != run { sharedRuns[i] = run } } else { sharedRuns.append(run) }
        let op = messages.first(where: { $0.runID == run.runID && $0.role == "user" })?.operationID
        if let i = tasks.firstIndex(where: { $0.run?.runID == run.runID || $0.id == op }) {
            tasks[i].run = run; tasks[i].admittedAt = tasks[i].admittedAt ?? now(); tasks[i].lastConfirmedAt = now(); tasks[i].lastError = nil
            if run.isTerminal { tasks[i].finishedAt = tasks[i].finishedAt ?? now() }
            tasks[i].needsReview = !Self.knownRunStatuses.contains(run.status) || run.status == "not_applied"
            sharedRunReplies.removeValue(forKey: run.runID); clearAttachmentUploadStates(for: tasks[i].id); return tasks[i].id
        } else if run.isTerminal { sharedRunReplies.removeValue(forKey: run.runID) }
        return nil
    }

    private func finishConfirmedPost() {
        for (op, post) in pendingMessagePosts where tasks.contains(where: { $0.id == op && $0.run != nil && $0.lastConfirmedAt != nil }) { post.cancel() }
    }

    private func applyLiveWork(_ work: [ConversationWork], attention: [ConversationWork]? = nil, states: [String: String], notice: ProviderServiceNotice? = nil) {
        if backgroundWork != work { backgroundWork = work }
        if let attention {
            let pending = st.pendingWorkDismissals
            let visibleAttention = pending.isEmpty ? attention : attention.filter { !pending.contains($0.id) }
            if attentionWork != visibleAttention { attentionWork = visibleAttention }
            if let ov = workOverview, ov.attention != visibleAttention {
                workOverview = ConversationWorkOverview(attention: visibleAttention, active: ov.active, recent: ov.recent, skipped: ov.skipped)
            }
        }
        if providerNotice != notice { providerNotice = notice }
        for i in messages.indices { if let s = states[messages[i].id], messages[i].deliveryState != s { messages[i].deliveryState = s } }
    }

    private func markConnectionReady(operation: StaticString = #function) {
        let restored = connectionState != .ready || !confirmedInCurrentForeground
        if restored { onConnectionDiagnostic?(operation, .ready, nil, nil) }
        confirmedInCurrentForeground = true; connectionState = .ready; st.connectionFailures = 0; nextConnectionAttempt = nil
        if restored { connectionReadyRevision &+= 1; onConnectionRestored?() }
        flushPendingReadReceiptIfNeeded()
    }

    private func liveConnectionConfirmed() {
        st.connectionConfirmation &+= 1; markConnectionReady(); failures[.synchronization] = nil; olderMessagesError = nil
        if pendingNotification != nil, activeInboxSync?.isNotification != true { pendingNotification?.retryAttempt = 0; retryPendingNotificationCatchUp(queueIfInFlight: false) }
    }

    private func applyConversationSnapshot(_ value: ConversationSnapshot, persistImmediately: Bool = false, preservingReplay: Bool = false) throws {
        guard value.conversationID == conversation?.conversationID, value.cursor >= 0 else { throw StoreError.invalidResponse }
        let wasInitiallySynced = initialMessagesSynced
        let oldMaxSeq = messages.map(\.seq).max() ?? 0
        let old = (messages, sharedRuns, tasks, backgroundWork, attentionWork, sharedRunReplies, recoveredSupplements, eventCursor, messageCursor, olderMessagesBefore, st.snapshotRunsBefore, messageFeedback, choiceStates, feedbackServerTs, st.historyBadgeBaselineSeq, st.needsHistoryBadgeBaseline)
        var needsFeedbackDelta = false
        do {
            let isDelta = value.messagesAfterSeq != nil && !value.messages.hasMore
            let snapMin = value.messages.data.map(\.seq).min()
            let localBridgesSnapshot = !old.0.isEmpty && snapMin != nil && old.8 >= snapMin! - 1
            if !isDelta, value.messages.hasMore, let snapMin, !localBridgesSnapshot {
                let dOps = Set(old.0.compactMap(\.operationID)), dRuns = Set(old.0.compactMap(\.runID))
                let nOps = Set(value.messages.data.compactMap(\.operationID)), nRuns = Set(value.messages.data.compactMap(\.runID))
                let recOps = Set(tasks.lazy.filter { $0.steeringRecovered == true }.map(\.id))
                if !recOps.isEmpty { old.0.filter { $0.operationID.map(recOps.contains) == true }.forEach { recoveredSupplements.insert($0.id) } }
                tasks = tasks.filter { t in
                    guard t.isFinished && !t.deliveryFailed else { return true }
                    return !((dOps.contains(t.id) || (t.run.map { dRuns.contains($0.runID) } ?? false)) && !(nOps.contains(t.id) || (t.run.map { nRuns.contains($0.runID) } ?? false)))
                }
                messages = []; try mergeConversationMessages(value.messages.data, fromHistory: true); olderMessagesBefore = snapMin
            } else {
                try mergeConversationMessages(value.messages.data, fromHistory: true)
                if isDelta { olderMessagesBefore = old.9 }
                else if value.messages.hasMore, let snapMin {
                    if old.9 == nil && localBridgesSnapshot && (old.0.first.map { $0.seq < snapMin } ?? false) { olderMessagesBefore = nil }
                    else if let b = old.9, localBridgesSnapshot && b < snapMin { olderMessagesBefore = b }
                    else { olderMessagesBefore = snapMin }
                } else { olderMessagesBefore = nil }
            }
            guard value.runs.allSatisfy({ !$0.runID.isEmpty }) else { throw StoreError.invalidResponse }
            let runs = supportsCursorPagination ? Self.pruneSharedRuns(value.runs, messages: messages, tasks: tasks, backgroundWork: preservingReplay ? backgroundWork : value.backgroundWork, steeringTarget: steeringTarget, pendingCancellations: pendingCancellations) : value.runs
            if preservingReplay { for r in runs where Self.isSettledForInboxCatchUp(r) { try applyLiveRun(r) } }
            else { sharedRuns.removeAll { !$0.isTerminal }; for r in runs { try applyLiveRun(r) }; applyLiveWork(value.backgroundWork, attention: value.attentionWork, states: value.messageStates, notice: value.providerNotice) }
            for r in runs where r.status == "waiting_for_input" && messages.contains(where: { $0.runID == r.runID && $0.role == "assistant" }) {
                sharedRunReplies.removeValue(forKey: r.runID)
                if let i = tasks.firstIndex(where: { $0.run?.runID == r.runID }) { tasks[i].reply?.clearPartial() }
            }
            if supportsCursorPagination {
                let pruned = Self.pruneSharedRuns(sharedRuns, messages: messages, tasks: tasks, backgroundWork: backgroundWork, steeringTarget: steeringTarget, pendingCancellations: pendingCancellations)
                if pruned.count < sharedRuns.count { sharedRuns = pruned }
            }
            if eventCursor == nil && !preservingReplay { for i in tasks.indices where tasks[i].isPending { tasks[i].reply = nil }; sharedRunReplies.removeAll() } else { pruneSharedRunReplies() }
            tasks = stripConfirmedAttachmentPayloads(tasks)
            let snapIDs = Set(value.messages.data.map(\.id))
            applySnapshotFeedback(messageFeedback: value.messageFeedback ?? value.messages.messageFeedback, choiceStates: value.choiceStates ?? value.messages.choiceStates, pageMessageIDs: snapIDs)
            if let ts = value.feedbackServerTs {
                if let pTs = old.13, pTs >= 0, messages.contains(where: { !snapIDs.contains($0.id) }), ts > pTs { needsFeedbackDelta = true }
                else { feedbackServerTs = max(feedbackServerTs ?? 0, ts) }
            }
            if !preservingReplay {
                eventCursor = value.cursor
                if st.needsHistoryBadgeBaseline {
                    st.needsHistoryBadgeBaseline = false
                    let maxShared = messages.filter { $0.sourceSession == nil }.map(\.seq).max() ?? 0
                    st.historyBadgeBaselineSeq = maxShared > 0 ? maxShared : nil
                }
            }
            st.snapshotRunsBefore = value.runsBefore
            if persistImmediately { try persist(tasks: tasks, draft: draft) }
            else { outboxCursorBlockedGeneration = max(outboxCursorBlockedGeneration, persistInBackground(tasksChanged: true)) }
        } catch {
            (messages, sharedRuns, tasks, backgroundWork, attentionWork, sharedRunReplies, recoveredSupplements, eventCursor, messageCursor, olderMessagesBefore, st.snapshotRunsBefore, messageFeedback, choiceStates, feedbackServerTs, st.historyBadgeBaselineSeq, st.needsHistoryBadgeBaseline) = old
            throw error
        }
        finishConfirmedPost(); if !preservingReplay { initialMessagesSynced = true }; commitUnreadState(); clearPendingNotificationIfSatisfied(); liveConnectionConfirmed()
        if wasInitiallySynced, let onAssistantMessageCreated {
            let oldByID = Dictionary(old.0.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            for m in messages where m.role == "assistant" && m.sourceSession == nil {
                if let prev = oldByID[m.id] {
                    if prev.notificationKind == "progress", m.notificationKind != "progress" {
                        onAssistantMessageCreated(m)
                    }
                } else if m.seq > oldMaxSeq {
                    onAssistantMessageCreated(m)
                }
            }
        }
        if wasInitiallySynced, !preservingReplay, let onLiveRunUpdated {
            var oldRunsByID = Dictionary(old.2.compactMap(\.run).map { ($0.runID, $0) }, uniquingKeysWith: { _, last in last })
            for r in old.1 { oldRunsByID[r.runID] = r }
            for r in value.runs {
                let prev = oldRunsByID[r.runID]
                let prevControlIDs = prev?.executionGeneration == r.executionGeneration ? Set(prev?.pendingControls?.map(\.promptID) ?? []) : []
                let hasNewControl = r.pendingControls?.contains { !prevControlIDs.contains($0.promptID) } == true
                let becameFailed = r.status == "failed" && prev != nil && prev?.status != "failed"
                if hasNewControl || becameFailed {
                    onLiveRunUpdated(prev, r)
                }
            }
        }
        if needsFeedbackDelta { scheduleIncrementalFeedbackRefresh() }
        st.snapshotRunHistory?.cancel(); st.snapshotRunHistory = nil
        if subscription?.isConnected == true { loadSnapshotRunHistory() }
    }

    private func loadSnapshotRunHistory() {
        guard st.snapshotRunHistory == nil, let before = st.snapshotRunsBefore, canContactServer, let owner = st.observationID else { return }
        st.snapshotRunHistory = Task { [weak self, client] in
            defer { self?.st.snapshotRunHistory = nil }
            var cursor: Int? = before
            while !Task.isCancelled, let next = cursor {
                guard let self, self.st.observationID == owner, self.canContactServer else { return }
                do {
                    let page = try await client.conversationSnapshot(runsBefore: next)
                    try Task.checkCancellation(); guard self.st.observationID == owner, page.conversationID == self.conversation?.conversationID else { return }
                    self.applySnapshotRunHistory(page); cursor = page.runsBefore; self.st.snapshotRunsBefore = cursor
                } catch { return }
            }
        }
    }

    private func applySnapshotRunHistory(_ page: ConversationSnapshot) {
        var changed = false
        for r in page.runs where !r.runID.isEmpty && !sharedRuns.contains(where: { $0.runID == r.runID }) {
            if (try? applyLiveRun(r)) != nil { changed = true } else { sharedRuns.append(r); changed = true }
        }
        for i in messages.indices { if let s = page.messageStates[messages[i].id], messages[i].deliveryState != s { messages[i].deliveryState = s; changed = true } }
        if changed { finishConfirmedPost(); clearPendingNotificationIfSatisfied() }
    }

    private func applyConversationEvent(_ value: ConversationEvent) throws {
        guard value.conversationID == conversation?.conversationID else { throw StoreError.invalidResponse }
        if value.kind == "ready" {
            subscriptionReadyEpoch &+= 1; if let s = staleSubscriptionEpoch, subscriptionReadyEpoch > s { staleSubscriptionEpoch = nil }
            st.replayHead = value.headCursor; initialMessagesSynced = (eventCursor ?? 0) >= (value.headCursor ?? 0)
            commitUnreadState(); liveConnectionConfirmed(); loadSnapshotRunHistory(); return
        }
        if value.kind == "heartbeat" { liveConnectionConfirmed(); return }
        if value.kind == "resource.changed" {
            liveConnectionConfirmed()
            if let raw = value.resource, let res = ConversationDomainResource(rawValue: raw) {
                if res == .chatFeedback { scheduleIncrementalFeedbackRefresh() }
                else if res == .memories { invalidateLearnedPreferencesCache() }
                else if res == .scheduledTasks, canContactServer { Task { @MainActor [weak self] in _ = try? await self?.refreshScheduledTasks() } }
                else if res == .works, canContactServer { Task { @MainActor [weak self] in _ = try? await self?.refreshWorkOverview() } }
                if res == .space, let onSpaceResourceChanged {
                    onSpaceResourceChanged(value.originOpID, value.etag)
                } else {
                    onResourceInvalidated?(res)
                }
            }
            return
        }
        guard let cursor = value.cursor, cursor > 0 else { throw StoreError.invalidResponse }
        if cursor <= (eventCursor ?? 0) { return }
        let old = (messages, sharedRuns, tasks, backgroundWork, attentionWork, sharedRunReplies, eventCursor, messageCursor)
        var shouldPersist = true, mutatedTaskID: UUID?, mutatedMsgIDs: [String] = [], includeRuns = false, sharedReplyStarted = false
        do {
            switch value.kind {
            case "message.created":
                guard let m = value.message else { throw StoreError.invalidResponse }
                try mergeConversationMessages([m], fromHistory: false); mutatedMsgIDs.append(m.id)
                if m.role == "assistant", let i = tasks.firstIndex(where: { $0.run?.runID == m.runID }), tasks[i].firstCommittedTextAt == nil {
                    tasks[i].firstCommittedTextAt = now(); mutatedTaskID = tasks[i].id
                }
                tasks = stripConfirmedAttachmentPayloads(tasks)
            case "run.updated":
                guard let r = value.run else { throw StoreError.invalidResponse }
                mutatedTaskID = try applyLiveRun(r); includeRuns = true; tasks = stripConfirmedAttachmentPayloads(tasks)
            case "work.updated":
                guard let w = value.backgroundWork, let s = value.messageStates else { throw StoreError.invalidResponse }
                applyLiveWork(w, attention: value.attentionWork, states: s, notice: value.providerNotice); shouldPersist = false
            case "run.event":
                guard let ev = value.runEvent, ev.seq == cursor else { throw StoreError.invalidResponse }
                if let t = tasks.first(where: { $0.run?.runID == ev.runID }) {
                    sharedRunReplies.removeValue(forKey: ev.runID)
                    shouldPersist = Self.shouldPersistImmediately(ev, existingFirstText: t.firstTextReceivedAt)
                    if shouldPersist {
                        mutatedTaskID = t.id
                        if ev.event == "message.committed" { if let inp = ev.input { mutatedMsgIDs.append(inp.id) }; if let m = ev.message { mutatedMsgIDs.append(m.id) } }
                    }
                    try receive(ev, for: t.id, persistImmediately: false)
                } else {
                    if sharedRuns.first(where: { $0.runID == ev.runID })?.isTerminal != true {
                        let hadVis = sharedRunReplies[ev.runID].map { !$0.partial.isEmpty || !$0.messages.isEmpty } ?? false
                        var reply = sharedRunReplies[ev.runID] ?? RemoteReply(); reply.apply(ev)
                        if ["run.completed", "run.failed", "run.cancelled", "run.interrupted"].contains(ev.event) { sharedRunReplies.removeValue(forKey: ev.runID) }
                        else if reply != sharedRunReplies[ev.runID] { sharedRunReplies[ev.runID] = reply; if !hadVis && (!reply.partial.isEmpty || !reply.messages.isEmpty) { sharedReplyStarted = true } }
                    }
                    shouldPersist = false
                }
            default: throw StoreError.invalidResponse
            }
            eventCursor = cursor
            if shouldPersist {
                let dTasks = mutatedTaskID.map { [$0] } ?? []
                try persistOutbox(tasks: tasks, draft: draft, dirtyTaskIDs: dTasks, dirtyMessageIDs: mutatedMsgIDs, includeCursors: true,
                                  includeSharedRuns: includeRuns, asyncOffMain: hasDirtyBinaryAttachments(extraTaskIDs: dTasks, extraMessageIDs: mutatedMsgIDs))
            } else {
                outboxCursorBlockedGeneration = max(outboxCursorBlockedGeneration, st.persistGeneration &+ 1); scheduleCheckpointSave()
            }
            if value.kind == "run.updated" { finishConfirmedPost() }
            if value.kind == "run.updated", let r = value.run {
                let prevRun = old.1.first(where: { $0.runID == r.runID }) ?? old.2.first(where: { $0.run?.runID == r.runID })?.run
                if r.isTerminal, prevRun?.isTerminal != true { onRunSettled?() }
                if initialMessagesSynced { onLiveRunUpdated?(prevRun, r) }
            }
            if sharedReplyStarted, initialMessagesSynced { onAssistantReplyStart?() }
            if value.kind == "message.created", let m = value.message, m.role == "assistant", initialMessagesSynced {
                onAssistantMessage?()
                let prev = old.0.first(where: { $0.id == m.id })
                if m.sourceSession == nil, prev == nil || (prev?.notificationKind == "progress" && m.notificationKind != "progress") {
                    onAssistantMessageCreated?(m)
                }
            }
        } catch {
            (messages, sharedRuns, tasks, backgroundWork, attentionWork, sharedRunReplies, eventCursor, messageCursor) = old; throw error
        }
        if let head = st.replayHead, cursor >= head { initialMessagesSynced = true }
        commitUnreadState(); clearPendingNotificationIfSatisfied(); liveConnectionConfirmed()
    }

    @discardableResult public func loadOlderPage(limit: Int = RemoteTaskStore.historyPageSize) async -> Bool { await loadOlderPageInternal(limit: limit, forNotification: false) == .loaded }

    private func loadOlderPageInternal(limit: Int, forNotification: Bool) async -> OlderPageResult {
        if let active = st.loadingOlderMessages { return await active.value }
        guard let before = olderMessagesBefore else { return .reachedBeginning }
        guard canContactServer, connectionState != .unavailable, !serverIsThrottling else {
            olderMessagesError = serverIsThrottling ? String(localized: "请求过于频繁，请稍后重试") : String(localized: "当前离线，联网后可加载更早消息"); return .failed
        }
        let gen = st.lifetime, loadID = UUID()
        isLoadingOlderMessages = true; olderMessagesError = nil; st.loadingOlderMessagesID = loadID; st.loadingOlderMessagesForNotification = forNotification
        let task = Task<OlderPageResult, Never> { [weak self, client] in
            defer { if let self, self.st.lifetime == gen, self.st.loadingOlderMessagesID == loadID { self.isLoadingOlderMessages = false; self.st.loadingOlderMessages = nil; self.st.loadingOlderMessagesID = nil; self.st.loadingOlderMessagesForNotification = false } }
            do {
                let page = try await client.conversationMessages(before: before, limit: max(1, min(100, limit)))
                guard let self, self.st.lifetime == gen else { return .failed }
                if self.olderMessagesBefore != before { return self.olderMessagesBefore == nil ? .reachedBeginning : .failed }
                try Task.checkCancellation()
                guard page.data.allSatisfy({ $0.seq < before }), !page.hasMore || (page.nextCursor < before && !page.data.isEmpty) else { throw StoreError.invalidResponse }
                try self.mergeConversationMessages(page.data, fromHistory: true); self.mergeEmbeddedFeedback(from: page)
                self.olderMessagesBefore = page.hasMore ? page.nextCursor : nil; self.olderMessagesError = nil
                return page.data.isEmpty ? .reachedBeginning : .loaded
            } catch {
                guard let self, self.st.lifetime == gen, !AgentTransportFailure.isCancelled(error) else { return .failed }
                if case AgentClientError.http(401, _, _, _) = error { self.recordConnectionFailure(error, operation: "loadOlderPage") }
                else if !AgentTransportFailure.isTransient(error) { self.recordConnectionFailure(error, operation: "loadOlderPage") }
                self.olderMessagesError = self.connectionErrorDescription(error); return .failed
            }
        }
        st.loadingOlderMessages = task; return await task.value
    }

    private static func trimToHotTail(messages: [ConversationMessage], tasks: [RemoteTask], recoveredSupplements: inout Set<String>,
                                      existingOlderBefore: Int?, limit: Int) -> (messages: [ConversationMessage], tasks: [RemoteTask], olderMessagesBefore: Int?) {
        guard limit > 0, messages.count > limit else { return (messages, tasks, existingOlderBefore) }
        func unwindAssistantGroup(_ start: Int) -> Int {
            var idx = start
            while idx > 0, messages[idx].role == "assistant", messages[idx - 1].role == "assistant", let rid = messages[idx].runID, rid == messages[idx - 1].runID { idx -= 1 }
            return idx
        }
        var tailStart = unwindAssistantGroup(messages.count - limit)
        let retainedOps = Set(tasks.lazy.filter { !$0.isFinished || $0.deliveryFailed }.map(\.id))
        let retainedRuns = Set(tasks.lazy.filter { !$0.isFinished || $0.deliveryFailed }.compactMap { $0.run?.runID })
        if (!retainedOps.isEmpty || !retainedRuns.isEmpty),
           let earliest = messages[..<tailStart].firstIndex(where: { ($0.operationID.map(retainedOps.contains) ?? false) || ($0.runID.map(retainedRuns.contains) ?? false) }) {
            tailStart = unwindAssistantGroup(earliest)
        }
        guard tailStart > 0 else { return (messages, tasks, existingOlderBefore) }
        let dropped = messages[..<tailStart], kept = Array(messages[tailStart...])
        let dOps = Set(dropped.compactMap(\.operationID)), dRuns = Set(dropped.compactMap(\.runID))
        let kOps = Set(kept.compactMap(\.operationID)), kRuns = Set(kept.compactMap(\.runID))
        let recOps = Set(tasks.lazy.filter { $0.steeringRecovered == true }.map(\.id))
        if !recOps.isEmpty { dropped.filter { $0.operationID.map(recOps.contains) == true }.forEach { recoveredSupplements.insert($0.id) } }
        let compacted = tasks.filter { t in
            guard t.isFinished && !t.deliveryFailed else { return true }
            return !((dOps.contains(t.id) || (t.run.map { dRuns.contains($0.runID) } ?? false)) && !(kOps.contains(t.id) || (t.run.map { kRuns.contains($0.runID) } ?? false)))
        }
        return (kept, compacted, kept.first?.seq ?? existingOlderBefore)
    }

    private static func pruneSharedRuns(_ runs: [AgentRun], messages: [ConversationMessage], tasks: [RemoteTask], backgroundWork: [ConversationWork],
                                        steeringTarget: AgentRun?, pendingCancellations: [String: Cancellation], recentTerminalLimit: Int = 16) -> [AgentRun] {
        guard !runs.isEmpty else { return runs }
        var ref = Set(messages.compactMap(\.runID))
        tasks.forEach { if let r = $0.run?.runID { ref.insert(r) }; if let tr = $0.targetRunID { ref.insert(tr) } }
        backgroundWork.forEach { if let o = $0.originRunID { ref.insert(o) } }
        if let s = steeringTarget?.runID { ref.insert(s) }
        pendingCancellations.forEach { ref.insert($0.key); if let tr = $0.value.targetRunID { ref.insert(tr) } }
        let keptTerminal = Set(runs.reversed().lazy.filter(\.isTerminal).prefix(recentTerminalLimit).map(\.runID))
        return runs.filter { !$0.isTerminal || ref.contains($0.runID) || keptTerminal.contains($0.runID) }
    }

    private func hasDirtyBinaryAttachments(tasks: [RemoteTask]? = nil, extraTaskIDs: [UUID] = [], extraMessageIDs: [String] = []) -> Bool {
        if draftAttachments.contains(where: { $0.data != nil || $0.preview != nil }) { return true }
        let eTasks = Set(extraTaskIDs), eMsgs = Set(extraMessageIDs)
        return (tasks ?? self.tasks).contains { (st.dirtyTaskRevisions[$0.id] != nil || eTasks.contains($0.id)) && ($0.attachments?.contains { $0.data != nil || $0.preview != nil } == true) }
            || messages.contains { (st.dirtyMessageRevisions[$0.id] != nil || eMsgs.contains($0.id)) && ($0.attachments?.contains { $0.data != nil || $0.preview != nil } == true) }
    }

    private func update(_ id: UUID, persistImmediately: Bool = true, dirtyMessageIDs: [String] = [], asyncOffMain: Bool = false, change: (inout RemoteTask) -> Void) throws {
        var updated = tasks; guard let i = updated.firstIndex(where: { $0.id == id }) else { throw StoreError.invalidJournal }
        change(&updated[i])
        var ts = updated[i].replyReceivedAt ?? []; while ts.count < (updated[i].reply?.messages.count ?? 0) { ts.append(now()) }; updated[i].replyReceivedAt = ts
        if updated[i].run?.isTerminal == true, updated[i].finishedAt == nil { updated[i].finishedAt = now() }
        updated = stripConfirmedAttachmentPayloads(updated)
        if persistImmediately { try persistOutbox(tasks: updated, draft: draft, dirtyTaskIDs: [id], dirtyMessageIDs: dirtyMessageIDs, asyncOffMain: asyncOffMain) }
        tasks = updated
    }

    private static func fallbackQuotedWireInput(_ input: String, replyTo: ChatReplyReference) -> String {
        let ex = ChatReplyReference.compactExcerpt(replyTo.excerpt, maxCharacters: 160); guard !ex.isEmpty else { return input }
        let prefix = "> \(ex)\n\n"
        if input.isEmpty { return prefix.trimmingCharacters(in: .whitespacesAndNewlines) }
        let combined = prefix + input; return combined.utf8.count <= 16_384 ? combined : input
    }

    private func makeOutboxSidecar(revision: UInt64, draft: String, draftRev: UInt64, attachments: [AgentAttachment], replyTo: ChatReplyReference?,
                                   steering: AgentRun?, tasks: [RemoteTask], includeCursors: Bool) -> OutboxSidecar {
        let dirtyTasks = tasks.filter { st.dirtyTaskRevisions[$0.id] != nil }, dirtyMsgs = messages.filter { st.dirtyMessageRevisions[$0.id] != nil }
        let cursorSafe = st.lastCommittedJournalGeneration >= outboxCursorBlockedGeneration
        let writeCursors = cursorSafe && (includeCursors || !dirtyMsgs.isEmpty)
        return OutboxSidecar(revision: revision, draft: draft, draftRevision: draftRev, draftAttachments: attachments, draftReplyTo: replyTo,
                             steeringTarget: steering, tasks: dirtyTasks, deltaMessages: dirtyMsgs, hasEventCursor: writeCursors,
                             eventCursor: cursorSafe ? eventCursor : nil, hasMessageCursor: writeCursors, messageCursor: cursorSafe ? messageCursor : nil,
                             sharedRuns: st.dirtySharedRunsOutboxRev > 0 ? sharedRuns : nil)
    }

    private func makeSnapshotDocument(tasks: [RemoteTask], draft: String, draftAttachments: [AgentAttachment]? = nil, tasksChanged: Bool = true) -> (Document, [RemoteTask], UInt64, UInt64, UInt64) {
        let atts = draftAttachments ?? self.draftAttachments, sanitized = tasksChanged ? stripConfirmedAttachmentPayloads(tasks) : tasks
        if draft != self.draft { st.draftRevision &+= 1 }
        st.persistGeneration &+= 1
        var pRec = recoveredSupplements
        let (pMsgs, pTasks, pOlder): ([ConversationMessage], [RemoteTask], Int?) = (supportsCursorPagination && messages.count > Self.persistedHotTailLimit)
            ? Self.trimToHotTail(messages: messages, tasks: sanitized, recoveredSupplements: &pRec, existingOlderBefore: olderMessagesBefore, limit: Self.persistedHotTailLimit)
            : (messages, sanitized, olderMessagesBefore)
        let effSteer = (draft.isEmpty && atts.isEmpty) ? nil : steeringTarget
        let pRuns = supportsCursorPagination ? Self.pruneSharedRuns(sharedRuns, messages: pMsgs, tasks: pTasks, backgroundWork: backgroundWork, steeringTarget: effSteer, pendingCancellations: pendingCancellations) : sharedRuns
        let pIDs = Set(pMsgs.map(\.id))
        let pFb = messageFeedback.filter { pIDs.contains($0.key) }, pCh = choiceStates.filter { pIDs.contains($0.value.messageID) }
        let doc = Document(connection: connection, sessionID: sessionID, draft: draft, draftRevision: st.draftRevision, outboxRevision: st.outboxRevision,
                           draftAttachments: atts.isEmpty ? nil : atts, draftReplyTo: draftReplyTo, tasks: pTasks, conversation: conversation,
                           messages: pMsgs, lastSeenMessageSequence: lastSeenMessageSequence, historyBadgeBaselineSeq: st.historyBadgeBaselineSeq,
                           messageCursor: messageCursor, eventCursor: eventCursor, olderMessagesBefore: pOlder, snapshotRunsBefore: st.snapshotRunsBefore,
                           sharedRuns: pRuns, backgroundWork: backgroundWork, attentionWork: attentionWork, workOverview: workOverview, steeringTarget: effSteer,
                           pendingCancellations: pendingCancellations, pendingReports: pendingReports, recoveredSupplements: pRec,
                           messageFeedback: pFb.isEmpty ? nil : pFb, choiceStates: pCh.isEmpty ? nil : pCh, feedbackServerTs: feedbackServerTs)
        return (doc, sanitized, st.persistGeneration, st.draftRevision, st.outboxRevision)
    }

    private func persistOutbox(tasks: [RemoteTask], draft: String, draftAttachments: [AgentAttachment]? = nil, draftReplyTo: ChatReplyReference?? = nil,
                               steeringTarget: AgentRun?? = nil, dirtyTaskIDs: [UUID] = [], dirtyMessageIDs: [String] = [],
                               includeCursors: Bool = false, includeSharedRuns: Bool = false, asyncOffMain: Bool = false) throws {
        let atts = draftAttachments ?? self.draftAttachments, nextReply = draftReplyTo ?? self.draftReplyTo
        let nextSteer: AgentRun? = (draft.isEmpty && atts.isEmpty) ? nil : (steeringTarget ?? self.steeringTarget)
        let prev = (st.outboxRevision, st.draftRevision, st.dirtyTaskRevisions, st.dirtyMessageRevisions, st.dirtySharedRunsOutboxRev)
        st.outboxRevision &+= 1; if draft != self.draft { st.draftRevision &+= 1 }
        let oRev = st.outboxRevision, dRev = st.draftRevision
        dirtyTaskIDs.forEach { st.dirtyTaskRevisions[$0] = oRev }; dirtyMessageIDs.forEach { st.dirtyMessageRevisions[$0] = oRev }
        if includeSharedRuns { st.dirtySharedRunsOutboxRev = oRev }
        let sidecar = makeOutboxSidecar(revision: oRev, draft: draft, draftRev: dRev, attachments: atts, replyTo: nextReply, steering: nextSteer, tasks: tasks, includeCursors: includeCursors)
        if asyncOffMain {
            #if DEBUG
            outboxAsyncOffMainPersistCount += 1
            #endif
            outboxWriter.stage(sidecar, revision: oRev); draftWriter.clearIfNotNewer(than: dRev)
            draftSaveWorkItem?.cancel(); draftSaveWorkItem = nil; st.draftDirty = false
            outboxWriter.scheduleBackgroundDrain { [weak self] _, rev, err in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let err { self.failures[.storage] = err.localizedDescription }
                    else if rev >= self.st.outboxRevision, self.failures[.storage] != nil { self.failures[.storage] = nil }
                }
            }
            scheduleCheckpointSave(); return
        }
        do {
            try outboxWriter.writeSync(sidecar, revision: oRev); draftWriter.clearIfNotNewer(than: dRev)
            draftSaveWorkItem?.cancel(); draftSaveWorkItem = nil; st.draftDirty = false
            failures[.storage] = nil; scheduleCheckpointSave()
        } catch {
            (st.outboxRevision, st.draftRevision, st.dirtyTaskRevisions, st.dirtyMessageRevisions, st.dirtySharedRunsOutboxRev) = prev
            failures[.storage] = error.localizedDescription; throw error
        }
    }

    @discardableResult
    private func persistInBackground(tasksChanged: Bool = true) -> UInt64 {
        let (doc, sanitized, gen, _, _) = makeSnapshotDocument(tasks: tasks, draft: draft, tasksChanged: tasksChanged)
        if tasksChanged && sanitized != self.tasks { self.tasks = sanitized }
        journalWriter.stage(doc, revision: gen)
        draftSaveWorkItem?.cancel(); draftSaveWorkItem = nil; st.draftDirty = false
        st.checkpointSaveTask?.cancel(); st.checkpointSaveTask = nil; st.journalDirty = false
        let dWriter = draftWriter, oWriter = outboxWriter
        journalWriter.scheduleBackgroundDrain { [weak self] committedDoc, committedGen, err in
            let cDraft = committedDoc.draftRevision ?? 0, cOutbox = committedDoc.outboxRevision ?? 0
            if err == nil { dWriter.clearIfNotNewer(than: cDraft); oWriter.clearIfNotNewer(than: cOutbox) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let err { self.failures[.storage] = err.localizedDescription }
                else {
                    if committedGen > self.st.lastCommittedJournalGeneration { self.st.lastCommittedJournalGeneration = committedGen }
                    self.st.dirtyTaskRevisions = self.st.dirtyTaskRevisions.filter { $0.value > cOutbox }
                    self.st.dirtyMessageRevisions = self.st.dirtyMessageRevisions.filter { $0.value > cOutbox }
                    if self.st.dirtySharedRunsOutboxRev <= cOutbox { self.st.dirtySharedRunsOutboxRev = 0 }
                    if committedGen >= self.st.persistGeneration, cOutbox >= self.st.outboxRevision, cDraft >= self.st.draftRevision, self.failures[.storage] != nil {
                        self.failures[.storage] = nil
                    }
                }
            }
        }
        return gen
    }

    private func persist(tasks: [RemoteTask], draft: String, draftAttachments: [AgentAttachment]? = nil) throws {
        do {
            let (doc, sanitized, gen, dRev, oRev) = makeSnapshotDocument(tasks: tasks, draft: draft, draftAttachments: draftAttachments)
            try journalWriter.writeData(try JSONEncoder().encode(doc), revision: gen)
            if gen > st.lastCommittedJournalGeneration { st.lastCommittedJournalGeneration = gen }
            draftWriter.clearIfNotNewer(than: dRev); outboxWriter.clearIfNotNewer(than: oRev, sync: true)
            st.dirtyTaskRevisions = st.dirtyTaskRevisions.filter { $0.value > oRev }
            st.dirtyMessageRevisions = st.dirtyMessageRevisions.filter { $0.value > oRev }
            if st.dirtySharedRunsOutboxRev <= oRev { st.dirtySharedRunsOutboxRev = 0 }
            if sanitized != self.tasks, tasks == self.tasks { self.tasks = sanitized }
            draftSaveWorkItem?.cancel(); draftSaveWorkItem = nil; st.draftDirty = false
            st.checkpointSaveTask?.cancel(); st.checkpointSaveTask = nil; st.journalDirty = false; failures[.storage] = nil
        } catch { failures[.storage] = error.localizedDescription; throw error }
    }

    private func request<T>(source: StaticString = #function, bestEffort: Bool = false, _ operation: () async throws -> T) async throws -> T {
        guard canContactServer else { throw CancellationError() }
        let gen = st.lifetime, conf = st.connectionConfirmation
        do {
            let value = try await operation()
            guard gen == st.lifetime else { throw CancellationError() }
            try Task.checkCancellation(); st.connectionConfirmation &+= 1; return value
        } catch {
            guard gen == st.lifetime else { throw CancellationError() }
            if bestEffort {
                if case AgentClientError.http(let s, _, _, let ra) = error, [401, 403, 405, 426, 429, 501].contains(s) || (ra ?? 0) > 0 {
                    recordConnectionFailure(error, operation: source)
                }
                throw error
            }
            let liveHealthy = subscription?.isConnected == true && confirmedInCurrentForeground
            let singleTimeout: Bool = (error as? URLError)?.code == .timedOut || { if case AgentClientError.http(408, _, _, _) = error { return true }; return false }()
            if !(liveHealthy && singleTimeout), (!AgentTransportFailure.isSocketOrLinkFailure(error) || conf == st.connectionConfirmation) {
                recordConnectionFailure(error, operation: source)
            }
            throw error
        }
    }

    private func recordControlFailure(_ error: Error) {
        guard !AgentTransportFailure.isCancelled(error) else { return }
        if AgentTransportFailure.isTransient(error) { recordConnectionFailure(error); return }
        if connectionState == .ready { failures[.control] = error.localizedDescription }
    }

    private static func isRepairableSocketFailure(_ error: Error) -> Bool {
        if let u = error as? URLError { return [URLError.badURL, .timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains(u.code) }
        if case AgentClientError.http(408, _, _, _) = error { return true }
        return AgentTransportFailure.isSocketOrLinkFailure(error)
    }

    private func markUnavailable(_ error: Error, operation: StaticString) {
        if connectionState != .unavailable { onConnectionDiagnostic?(operation, .unavailable, error, nil) }
        connectionState = .unavailable
    }

    public func recordConnectionFailure(_ error: Error, operation: StaticString = #function) {
        if AgentTransportFailure.isCancelled(error) { return }
        if AgentTransportFailure.isConfigurationFailure(error) { markUnavailable(error, operation: operation); return }
        var delay: TimeInterval?, transient = AgentTransportFailure.isSocketOrLinkFailure(error), serverLimited = false
        if case AgentClientError.invalidResponse = error { transient = true }
        if case AgentClientError.http(let s, _, _, let ra) = error {
            if s == 401 {
                st.lifetime = UUID(); connectionState = .authenticationRequired; nextConnectionAttempt = nil
                onConnectionDiagnostic?(operation, .authenticationRequired, error, nil); onAuthenticationRequired?(); return
            }
            delay = ra; serverLimited = s == 429 || (ra ?? 0) > 0
            transient = serverLimited || s == 408 || ((500...599).contains(s) && s != 501)
            if [403, 405, 426, 501].contains(s) { markUnavailable(error, operation: operation); return }
        }
        if transient {
            if !serverLimited, let d = nextConnectionAttempt, now() < d { return }
            st.connectionFailures += 1; connectionState = .retrying
            let backoff = min(30, pow(2, Double(min(st.connectionFailures, 5)))) * Double.random(in: 0.5...1)
            nextConnectionAttempt = now().addingTimeInterval(max(delay ?? 0, backoff))
            if serverLimited, let d = nextConnectionAttempt { st.serverRetryNotBefore = max(st.serverRetryNotBefore ?? d, d) }
            onConnectionDiagnostic?(operation, .retrying, error, nextConnectionAttempt)
        }
    }

    private func connectionErrorDescription(_ error: Error) -> String {
        AgentTransportFailure.isTransient(error) ? String(localized: "暂时无法连接 Mac，正在重试。") : error.localizedDescription
    }

    public enum StoreError: Error, LocalizedError {
        case invalidJournal, invalidSubmission, contentPolicyBlocked(String), unsupportedServer, unsupportedRecordingReferences, unsupportedBinaryAttachmentUpload, recordingReferenceChanged, draftOccupied, invalidResponse, expiredReceipt, unknownOutcome
        public var errorDescription: String? {
            switch self {
            case .invalidJournal: String(localized: "任务记录无法读取或属于另一台 Mac，原文件已保留。")
            case .invalidSubmission: String(localized: "请输入不超过 16 KB 的文字。")
            case .contentPolicyBlocked(let m): m
            case .unsupportedServer: String(localized: "Mac 尚不支持持久任务投递，请检查运行版本。")
            case .unsupportedRecordingReferences: String(localized: "Mac 端尚不支持录音引用，请更新 Mac 上的 MoMo Agent 后重试。")
            case .unsupportedBinaryAttachmentUpload: String(localized: "Mac 端尚不支持高清原图独立上传，请更新 Mac 上的 MoMo Agent 后重试。")
            case .recordingReferenceChanged: String(localized: "引用的录音已变化或被删除")
            case .draftOccupied: String(localized: "请先处理当前聊天草稿，再重新选择录音。")
            case .invalidResponse: String(localized: "Mac 返回的任务身份不一致，需要核对原任务。")
            case .expiredReceipt: String(localized: "接收回执已超过安全重试时间，请在 Mac 核对原任务；不会自动重新执行。")
            case .unknownOutcome: String(localized: "Mac 尚不能确认任务结果；请核对原任务，不会自动重新执行。")
            }
        }
    }
}

public enum ChatMode: String, Codable, Sendable { case standard, creator }
