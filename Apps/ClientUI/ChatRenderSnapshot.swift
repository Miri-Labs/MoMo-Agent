import Foundation
import ImageIO
import MoMoAgentClient
import MoMoContracts

/// The only translation between agent facts and the standalone renderer's wire format.
struct ChatRenderSnapshot: Encodable, Equatable, Sendable {
    struct Focus: Encodable, Equatable, Sendable {
        let requestID: String
        let messageID: String
    }
    var focus: Focus? = nil
    struct Message: Encodable, Equatable, Sendable {
        struct Block: Encodable, Equatable, Sendable {
            struct Tool: Encodable, Equatable, Sendable {
                let id: String
                let name: String
                let input: String
                let output: String?
                let state: String
            }
            struct HTMLPreview: Encodable, Equatable, Sendable {
                let badge: String?
                let heading: String?
                let summary: String?
                let actions: [String]?
                let isStory: Bool?
                let inlineHTML: String?
            }
            let id: String
            let type: String
            var text: String?
            var redacted: Bool?
            var tool: Tool?
            var name: String?
            var preview: String?
            var kind: String?
            var format: String?
            var size: String?
            var attachmentID: String?
            var mediaType: String?
            var cardKind: String?
            var title: String?
            var excerpt: String?
            var duration: String?
            var aspectRatio: Double?
            var htmlPreview: HTMLPreview?
            var isGenerating: Bool?
            var uploadState: String? = nil
            var uploadProgress: Double? = nil
            var uploadError: String? = nil

            static func attachmentBlock(
                id: String,
                item: AgentAttachment,
                uploadState: String? = nil,
                uploadProgress: Double? = nil,
                uploadError: String? = nil
            ) -> Self {
                let previewAsset = AttachmentPreviewDataURLCache.resolve(for: item)
                let htmlMeta: HTMLPreview? = if item.isHTMLDocument, let stage = item.htmlStageMeta {
                    HTMLPreview(
                        badge: stage.badge,
                        heading: stage.heading,
                        summary: stage.summary,
                        actions: stage.actions.isEmpty ? nil : stage.actions,
                        isStory: item.isImmersiveStory ? true : nil,
                        inlineHTML: item.inlineHTMLPreviewSnippet
                    )
                } else {
                    nil
                }
                return .init(
                    id: id,
                    type: "attachment",
                    name: item.name,
                    preview: previewAsset.dataURL,
                    kind: item.kind.rawValue,
                    format: item.displayCardFormatLabel,
                    size: item.displaySize,
                    attachmentID: item.id.uuidString,
                    mediaType: item.mediaType,
                    cardKind: item.cardKind,
                    title: item.displayTitleWithoutExtension,
                    excerpt: item.boundedSummaryExcerpt,
                    duration: item.displayDuration,
                    aspectRatio: previewAsset.aspectRatio,
                    htmlPreview: htmlMeta,
                    uploadState: uploadState,
                    uploadProgress: uploadProgress,
                    uploadError: uploadError
                )
            }
        }
        let id: String
        let turnID: String
        let role: String
        let state: String
        let blocks: [Block]
        var canonicalMessageID: String? = nil
        var replyTo: ChatReplyReference? = nil
        var workRef: ChatWorkReference? = nil
        var sentAtMs: Double? = nil
        var delivery: String? = nil
        var deliveryError: String? = nil
        var deliveryAction: String? = nil
        var reaction: String? = nil

        var resolvedCanonicalMessageID: String {
            ChatReplyReference.canonicalMessageID(canonicalMessageID ?? id)
        }

        /// Single source of truth across iOS UIKit and macOS WebKit for whether a message
        /// can be quote-replied (settled user/assistant message with non-empty visible excerpt).
        var canReply: Bool {
            guard role == "assistant" || role == "user" else { return false }
            guard state != "streaming", delivery != "failed" else { return false }
            let cid = resolvedCanonicalMessageID
            guard !cid.isEmpty, !cid.hasSuffix(":streaming") else { return false }
            let prose = blocks.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n")
            return ChatReplyReference.hasReplyableExcerpt(prose)
        }
    }
    let sessionID: String
    let locale: String
    let messages: [Message]
    let busy: Bool
    let stopped: Bool
    let canRegenerate: Bool
    let contextState: String
    var waitingForReply: Bool? = nil
    var firstUnreadMessageID: String?
    var chatEntryReady = true
    var hasOlderMessages = false
    var loadingOlderMessages = false
    var olderMessagesError: String? = nil
    var messageFeedback: [String: String] = [:]
    var choiceStates: [String: ChatChoiceState] = [:]
    var chatFeedbackSupported = true
    var feedbackSyncEpoch = 0
    let readingPosition: ChatReadingPosition?

    func isSameSessionRenderEquivalent(to other: ChatRenderSnapshot) -> Bool {
        guard sessionID == other.sessionID else { return false }
        return focus == other.focus
            && locale == other.locale
            && busy == other.busy
            && stopped == other.stopped
            && canRegenerate == other.canRegenerate
            && contextState == other.contextState
            && waitingForReply == other.waitingForReply
            && firstUnreadMessageID == other.firstUnreadMessageID
            && chatEntryReady == other.chatEntryReady
            && hasOlderMessages == other.hasOlderMessages
            && loadingOlderMessages == other.loadingOlderMessages
            && olderMessagesError == other.olderMessagesError
            && messageFeedback == other.messageFeedback
            && choiceStates == other.choiceStates
            && chatFeedbackSupported == other.chatFeedbackSupported
            && feedbackSyncEpoch == other.feedbackSyncEpoch
            && messages == other.messages
    }

    // Match the Web renderer even when a system event follows the last outgoing message.
    var deliveryReceiptMessageID: String? {
        guard let index = messages.lastIndex(where: { $0.role == "user" }),
              let delivery = messages[index].delivery, ["delivered", "read"].contains(delivery),
              !messages.suffix(from: index + 1).contains(where: { $0.role == "assistant" }) else { return nil }
        return messages[index].id
    }

    private static let minimumPlausibleEpochSeconds = 946_684_800.0 // 2000-01-01T00:00:00Z
    private static let timestampMarkerIntervalMs = 1_800_000.0 // 30 minutes (Dots thread marker threshold)

    private static func epochMilliseconds(_ date: Date?) -> Double? {
        guard let seconds = date?.timeIntervalSince1970 else { return nil }
        return epochMilliseconds(seconds: seconds)
    }

    private static func epochMilliseconds(seconds: Double?) -> Double? {
        guard let seconds, seconds.isFinite, seconds >= minimumPlausibleEpochSeconds else { return nil }
        return (seconds * 1000).rounded()
    }

    func nativeTimestampMarkers(now: Date = Date()) -> [String: String] {
        nativeTimestampMarkers(for: messages[...], now: now)
    }

    func nativeTimestampMarkers(for slice: ArraySlice<Message>, now: Date = Date()) -> [String: String] {
        let calendar = Calendar.current
        let localeIdentifier = locale == "zh-Hans" ? "zh-CN" : locale
        let formatterLocale = Locale(identifier: localeIdentifier)
        var result: [String: String] = [:]
        var previousMarkerMs: Double?
        var previousTurnKey: String?
        for message in slice {
            if message.role == "system" {
                previousTurnKey = "system:\(message.id)"
                continue
            }
            let turnKey = message.role == "assistant" ? "assistant:\(message.turnID)" : "user:\(message.id)"
            if message.role == "assistant", previousTurnKey == turnKey { continue }
            previousTurnKey = turnKey
            guard let sentAtMs = message.sentAtMs, sentAtMs.isFinite else { continue }
            let date = Date(timeIntervalSince1970: sentAtMs / 1000)
            let isFirst = previousMarkerMs == nil
            let shouldShow: Bool
            if let prevMs = previousMarkerMs {
                let prevDate = Date(timeIntervalSince1970: prevMs / 1000)
                shouldShow = !calendar.isDate(prevDate, inSameDayAs: date) || sentAtMs - prevMs >= Self.timestampMarkerIntervalMs
            } else {
                shouldShow = true
            }
            if shouldShow {
                let timeText = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(formatterLocale))
                let dayStart = calendar.startOfDay(for: date)
                let nowStart = calendar.startOfDay(for: now)
                let dayOffset = calendar.dateComponents([.day], from: nowStart, to: dayStart).day
                if dayOffset == 0 {
                    result[message.id] = switch locale {
                    case "en": "Today, \(timeText)"
                    case "ja": "今日 \(timeText)"
                    case "ko": "오늘 \(timeText)"
                    default: "今天 \(timeText)"
                    }
                } else if dayOffset == -1 {
                    result[message.id] = switch locale {
                    case "en": "Yesterday, \(timeText)"
                    case "ja": "昨日 \(timeText)"
                    case "ko": "어제 \(timeText)"
                    default: "昨天 \(timeText)"
                    }
                } else {
                    var style = Date.FormatStyle().locale(formatterLocale).month(.abbreviated).day().hour().minute()
                    if calendar.component(.year, from: date) != calendar.component(.year, from: now) {
                        style = style.year()
                    }
                    result[message.id] = date.formatted(style)
                }
            }
            if isFirst || shouldShow { previousMarkerMs = sentAtMs }
        }
        return result
    }

    @MainActor init(store: RemoteTaskStore, readingPosition: ChatReadingPosition? = nil, notificationTarget: AgentNotificationTarget? = nil) {
        if let pending = store.pendingMessageFocus {
            focus = Focus(requestID: pending.requestID, messageID: pending.messageID)
        } else if let target = notificationTarget, target.matches(store.connection), let messageID = target.messageID {
            focus = Focus(requestID: target.deliveryID.uuidString, messageID: messageID)
        }
        sessionID = store.connection.assistantID.uuidString
        locale = AppLanguage.current.rawValue
        busy = store.hasActiveTask
        stopped = false; contextState = "idle"; canRegenerate = false
        waitingForReply = store.waitingForReply
        self.readingPosition = readingPosition
        firstUnreadMessageID = store.firstUnreadMessageID
        chatEntryReady = store.chatEntryReady
        let confirmedOperations = Set(store.messages.compactMap(\.operationID))
        let confirmedRuns = Set(store.messages.compactMap(\.runID))
        let tasksByID = Dictionary(store.tasks.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var tasksByRunID: [String: RemoteTask] = [:]
        for task in store.tasks {
            if let runID = task.run?.runID { tasksByRunID[runID] = task }
        }
        let sharedRunsByID = Dictionary(store.sharedRuns.map { ($0.runID, $0) }, uniquingKeysWith: { _, last in last })
        func receipt(runID: String?, operationID: UUID?, messageState: String? = nil, serverConfirmed: Bool = false) -> String? {
            let local = (operationID.flatMap { tasksByID[$0] } ?? runID.flatMap { tasksByRunID[$0] })?.run
            let remote = (runID ?? local?.runID).flatMap { sharedRunsByID[$0] }
            return AgentMessageReceipt.resolve(runs: [local, remote].compactMap { $0 },
                messageState: messageState, serverConfirmed: serverConfirmed)?.rawValue
        }
        func liveStreamingMessage(turnID: String, reply: RemoteReply, committedAssistantCount: Int = 0, sentAtMs: Double? = nil) -> Message? {
            var blocks: [Message.Block] = (reply.tools ?? []).map { tool in
                let identifier = tool.callID ?? String(tool.id)
                return .init(id: "\(turnID):tool:\(identifier)", type: "tool",
                    tool: .init(id: identifier, name: tool.name, input: "{}", output: nil, state: tool.state))
            }
            if committedAssistantCount < reply.messages.count {
                for index in committedAssistantCount..<reply.messages.count {
                    blocks.append(.init(id: "\(turnID):interim:\(index)", type: "text", text: reply.messages[index]))
                }
            }
            if !reply.partial.isEmpty {
                blocks.append(.init(id: "\(turnID):partial", type: "text", text: reply.partial))
            }
            guard !blocks.isEmpty else { return nil }
            return Message(id: "\(turnID):streaming", turnID: turnID, role: "assistant", state: "streaming", blocks: blocks, sentAtMs: sentAtMs)
        }
        struct LocalTimelineRow {
            let date: Date
            let isOutbox: Bool
            let isFailedOutbox: Bool
            let afterMessageSeq: Int?
            let taskCreatedAtMs: Double?
            let message: Message
        }
        let sharedSessionID = store.conversation?.sessionID
        let timeline: [LocalTimelineRow] = store.tasks.filter { task in
            !confirmedOperations.contains(task.id) && !(task.run.map { confirmedRuns.contains($0.runID) } ?? false)
        }.flatMap { task -> [LocalTimelineRow] in
            let turn = task.id.uuidString
            let isOutbox = sharedSessionID != nil && task.sessionID == sharedSessionID
            let isFailedOutbox = isOutbox && task.deliveryFailed
            let taskCreatedAtMs = Self.epochMilliseconds(task.createdAt)
            var rows: [(Date, Message)] = []
            if task.backgroundMessageIDs == nil && !(task.steeringRecovered == true && task.deliveryFailure == .recordingReferenceChanged) {
                let deliveryAction: String? = switch task.deliveryFailure {
                case .macUpgradeRequired: String(localized: "更新后重试", bundle: AppLanguage.resourceBundle)
                case .recordingReferenceChanged: String(localized: "重新选择录音", bundle: AppLanguage.resourceBundle)
                case .uploadCancelled, nil: nil
                }
                var hasFailedVideoUpload = false
                var failedVideoPercent = 0
                var blocks: [Message.Block] = (task.attachments ?? []).map { item in
                    var state: String? = nil
                    var progress: Double? = nil
                    var uploadErr: String? = nil
                    if task.run == nil, item.isVideoDocument, item.data != nil, item.assetSHA256 == nil {
                        if let live = store.attachmentUploadStates[item.id] {
                            state = live.phase.rawValue
                            progress = (live.fraction * 100).rounded() / 100
                            uploadErr = live.errorMessage
                        } else if task.deliveryFailed || task.lastError != nil {
                            state = AttachmentUploadProgress.Phase.failed.rawValue
                            progress = 0
                            uploadErr = task.lastError
                        } else {
                            state = AttachmentUploadProgress.Phase.uploading.rawValue
                            progress = 0
                        }
                        if state == AttachmentUploadProgress.Phase.failed.rawValue {
                            hasFailedVideoUpload = true
                            failedVideoPercent = max(failedVideoPercent, Int(((progress ?? 0) * 100).rounded()))
                        }
                    }
                    return .attachmentBlock(
                        id: turn + ":attachment:\(item.id.uuidString)",
                        item: item,
                        uploadState: state,
                        uploadProgress: progress,
                        uploadError: uploadErr
                    )
                }
                if !task.input.isEmpty || blocks.isEmpty {
                    blocks.append(.init(id: turn + ":input", type: "text", text: task.input))
                }
                let effectiveFailed = task.deliveryFailed || hasFailedVideoUpload
                let effectiveDeliveryError: String? = if task.deliveryFailure == .uploadCancelled {
                    failedVideoPercent > 0
                        ? String(localized: "已取消（已传 \(failedVideoPercent)%）", bundle: AppLanguage.resourceBundle)
                        : String(localized: "已取消上传", bundle: AppLanguage.resourceBundle)
                } else if hasFailedVideoUpload {
                    failedVideoPercent > 0
                        ? String(localized: "上传中断（已传 \(failedVideoPercent)%）", bundle: AppLanguage.resourceBundle)
                        : (task.lastError ?? String(localized: "上传中断", bundle: AppLanguage.resourceBundle))
                } else {
                    task.lastError
                }
                rows.append((task.createdAt, Message(id: turn + ":user", turnID: turn, role: "user", state: "complete",
                blocks: blocks,
                canonicalMessageID: "user-" + task.id.uuidString.lowercased(),
                replyTo: task.replyTo,
                sentAtMs: taskCreatedAtMs,
                delivery: effectiveFailed ? "failed" : receipt(runID: task.run?.runID, operationID: task.id),
                deliveryError: effectiveDeliveryError,
                deliveryAction: deliveryAction)))
            }
            for (index, text) in (task.reply?.messages ?? []).enumerated() {
                let date = task.replyReceivedAt.flatMap { index < $0.count ? $0[index] : nil } ?? task.createdAt
                rows.append((date, Message(id: turn + ":reply-\(index)", turnID: turn, role: "assistant", state: "complete",
                    blocks: [.init(id: turn + ":reply-\(index)", type: "text", text: text)],
                    sentAtMs: Self.epochMilliseconds(date))))
            }
            if !task.isFinished, let reply = task.reply,
               let live = liveStreamingMessage(turnID: turn, reply: reply, committedAssistantCount: reply.messages.count,
                                               sentAtMs: Self.epochMilliseconds(task.firstTextReceivedAt ?? task.createdAt)) {
                rows.append((task.firstTextReceivedAt ?? task.createdAt, live))
            }
            if let text = task.run?.output, !text.isEmpty {
                let outputDate = task.finishedAt ?? task.createdAt
                rows.append((outputDate, Message(id: turn + ":assistant", turnID: turn, role: "assistant", state: "complete",
                    blocks: [.init(id: turn + ":output", type: "text", text: text)],
                    sentAtMs: Self.epochMilliseconds(outputDate))))
            }
            if let run = task.run, run.isTerminal, run.status != "completed" {
                let text = run.status == "failed" ? String(localized: "这次没能完成。") + (run.error.map { "\n" + $0 } ?? "") : String(localized: "已停止。")
                rows.append((task.finishedAt ?? task.createdAt, Message(id: turn + ":status", turnID: turn + ":status", role: "system", state: "complete",
                    blocks: [.init(id: turn + ":status", type: "text", text: text)])))
            }
            return rows.map {
                LocalTimelineRow(
                    date: $0.0,
                    isOutbox: isOutbox,
                    isFailedOutbox: isFailedOutbox,
                    afterMessageSeq: task.afterMessageSeq,
                    taskCreatedAtMs: taskCreatedAtMs,
                    message: $0.1
                )
            }
        }
        let displayed = store.displayMessages
        hasOlderMessages = store.hasOlderMessages
        loadingOlderMessages = store.isLoadingOlderMessages
        olderMessagesError = store.olderMessagesError
        messageFeedback = store.messageFeedback
        choiceStates = store.choiceStates
        chatFeedbackSupported = store.conversation == nil ? true : store.supportsChatFeedback
        feedbackSyncEpoch = store.feedbackSyncEpoch
        var receiptHasher = Hasher()
        receiptHasher.combine(displayed.count)
        for row in displayed where row.role == "user" {
            receiptHasher.combine(row.id)
            receiptHasher.combine(receipt(runID: row.runID, operationID: row.operationID, messageState: row.deliveryState, serverConfirmed: true))
            if let opID = row.operationID, let localTask = tasksByID[opID] {
                receiptHasher.combine(localTask.createdAt)
                receiptHasher.combine(localTask.attachments?.count ?? 0)
                receiptHasher.combine(localTask.replyTo?.messageID)
                receiptHasher.combine(localTask.replyTo?.excerpt)
            }
        }
        let cacheKey = CommittedHistoryCache.Key(
            storeID: ObjectIdentifier(store),
            displayRevision: store.displayMessagesRevision,
            userSignature: receiptHasher.finalize()
        )
        let baseHistory: CommittedHistoryCache.Entry
        if let hit = CommittedHistoryCache.entry, hit.key == cacheKey {
            baseHistory = hit
        } else {
            var lastIdxByRun: [String: Int] = [:]
            var asstCountByRun: [String: Int] = [:]
            for (index, row) in displayed.enumerated() {
                if let runID = row.runID {
                    lastIdxByRun[runID] = index
                    if row.role == "assistant" { asstCountByRun[runID, default: 0] += 1 }
                }
            }
            var committed: [Message] = []
            var rowAnchors: [CommittedHistoryCache.RowAnchor] = []
            committed.reserveCapacity(displayed.count)
            rowAnchors.reserveCapacity(displayed.count)
            var lastEffectiveSentAtMs: Double? = nil
            for row in displayed {
                let outgoing = row.role == "user" ? row.operationID?.uuidString : nil
                let attachments = row.attachments ?? (row.operationID.flatMap { tasksByID[$0]?.attachments }) ?? []
                var blocks: [Message.Block] = attachments.map { item in
                    .attachmentBlock(id: row.id + ":attachment:\(item.id.uuidString)", item: item)
                }
                if !row.content.isEmpty || blocks.isEmpty {
                    blocks.append(.init(id: row.id + ":text", type: "text", text: row.content))
                }
                // Keep the local outgoing timestamp on server echo so timestamp headers never jump.
                let rowSentAtMs: Double? = if row.role == "system" {
                    nil
                } else if row.role == "user", let opID = row.operationID, let localCreatedAt = tasksByID[opID]?.createdAt {
                    Self.epochMilliseconds(localCreatedAt)
                } else {
                    Self.epochMilliseconds(seconds: row.createdAt)
                }
                let effectiveSentAtMs = rowSentAtMs ?? Self.epochMilliseconds(seconds: row.createdAt) ?? lastEffectiveSentAtMs
                if let effectiveSentAtMs { lastEffectiveSentAtMs = effectiveSentAtMs }
                let resolvedReplyTo: ChatReplyReference? = row.role == "user"
                    ? (row.replyTo ?? row.operationID.flatMap { opID in
                        guard let task = tasksByID[opID], row.content == task.input else { return nil }
                        return task.replyTo
                    })
                    : nil
                committed.append(Message(id: outgoing.map { $0 + ":user" } ?? row.id, turnID: outgoing ?? (row.role == "system" ? row.id : row.runID ?? row.id),
                    role: row.role, state: "complete", blocks: blocks,
                    canonicalMessageID: row.id,
                    replyTo: resolvedReplyTo,
                    workRef: row.role == "assistant" ? row.workRef : nil,
                    sentAtMs: rowSentAtMs,
                    delivery: row.role == "user" ? receipt(runID: row.runID, operationID: row.operationID,
                        messageState: row.deliveryState, serverConfirmed: true) : nil))
                rowAnchors.append(.init(
                    seq: row.sourceSession == nil ? row.seq : nil,
                    isCurrentSession: row.sourceSession == nil,
                    sentAtMs: effectiveSentAtMs
                ))
            }
            baseHistory = CommittedHistoryCache.Entry(
                key: cacheKey,
                committedRows: committed,
                rowAnchors: rowAnchors,
                lastDisplayIndexByRun: lastIdxByRun,
                assistantCountByRun: asstCountByRun
            )
            CommittedHistoryCache.entry = baseHistory
        }

        let lastDisplayIndexByRun = baseHistory.lastDisplayIndexByRun
        let assistantCountByRun = baseHistory.assistantCountByRun
        var liveInsertions: [(afterIndex: Int, message: Message)] = []
        var renderedLiveRuns: Set<String> = []
        for (runID, index) in lastDisplayIndexByRun where displayed.indices.contains(index) {
            let run = sharedRunsByID[runID] ?? tasksByRunID[runID]?.run
            if run?.isTerminal != true,
               let reply = store.sharedRunReplies[runID] ?? tasksByRunID[runID]?.reply {
                let row = displayed[index]
                let turnID = tasksByRunID[runID]?.id.uuidString ?? runID
                let liveSentAtMs = Self.epochMilliseconds(tasksByRunID[runID]?.firstTextReceivedAt)
                    ?? Self.epochMilliseconds(seconds: run?.createdAt)
                    ?? Self.epochMilliseconds(seconds: row.createdAt)
                if let live = liveStreamingMessage(turnID: turnID, reply: reply,
                                                   committedAssistantCount: assistantCountByRun[runID] ?? 0,
                                                   sentAtMs: liveSentAtMs) {
                    liveInsertions.append((index, live))
                }
                renderedLiveRuns.insert(runID)
            }
        }
        var remoteRows = baseHistory.committedRows
        var remoteAnchors = baseHistory.rowAnchors
        if !liveInsertions.isEmpty {
            liveInsertions.sort { $0.afterIndex > $1.afterIndex }
            for insertion in liveInsertions {
                let baseAnchor = remoteAnchors[insertion.afterIndex]
                remoteRows.insert(insertion.message, at: insertion.afterIndex + 1)
                remoteAnchors.insert(.init(
                    seq: baseAnchor.seq,
                    isCurrentSession: baseAnchor.isCurrentSession,
                    sentAtMs: insertion.message.sentAtMs ?? baseAnchor.sentAtMs
                ), at: insertion.afterIndex + 1)
            }
        }
        for run in store.sharedRuns where !run.isTerminal && !renderedLiveRuns.contains(run.runID) && tasksByRunID[run.runID] == nil {
            if let reply = store.sharedRunReplies[run.runID],
               let live = liveStreamingMessage(turnID: run.runID, reply: reply,
                                               sentAtMs: Self.epochMilliseconds(seconds: run.createdAt)) {
                remoteRows.append(live)
                remoteAnchors.append(.init(seq: nil, isCurrentSession: true, sentAtMs: live.sentAtMs))
            }
        }
        let sortedLocal = timeline.enumerated().sorted {
            $0.element.date == $1.element.date ? $0.offset < $1.offset : $0.element.date < $1.element.date
        }.map(\.element)
        var legacyLocalRows: [Message] = []
        var insertedFailedBuckets: [Int: [Message]] = [:]
        var tailOutboxRows: [Message] = []
        func failedInsertionIndex(for entry: LocalTimelineRow) -> Int {
            if let anchorSeq = entry.afterMessageSeq {
                if let lastBeforeOrAt = remoteAnchors.lastIndex(where: { anchor in
                    !anchor.isCurrentSession || (anchor.seq != nil && anchor.seq! <= anchorSeq)
                }) {
                    return lastBeforeOrAt + 1
                }
                return 0
            }
            if let createdMs = entry.taskCreatedAtMs,
               let firstNewer = remoteAnchors.firstIndex(where: { anchor in
                   anchor.isCurrentSession && (anchor.sentAtMs.map { $0 > createdMs } ?? false)
               }) {
                return firstNewer
            }
            return remoteRows.count
        }
        for entry in sortedLocal {
            if !entry.isOutbox {
                legacyLocalRows.append(entry.message)
            } else if entry.isFailedOutbox {
                let index = failedInsertionIndex(for: entry)
                if index < remoteRows.count {
                    insertedFailedBuckets[index, default: []].append(entry.message)
                } else {
                    tailOutboxRows.append(entry.message)
                }
            } else {
                tailOutboxRows.append(entry.message)
            }
        }
        // Server sequence is authoritative for pending/confirmed messages; failed deliveries stay
        // anchored at their original timeline slot instead of sinking below later messages.
        var mergedRemoteRows: [Message]
        if insertedFailedBuckets.isEmpty {
            mergedRemoteRows = remoteRows
        } else {
            mergedRemoteRows = []
            mergedRemoteRows.reserveCapacity(remoteRows.count + insertedFailedBuckets.values.reduce(0) { $0 + $1.count })
            for index in 0..<remoteRows.count {
                if let bucket = insertedFailedBuckets[index] {
                    mergedRemoteRows.append(contentsOf: bucket)
                }
                mergedRemoteRows.append(remoteRows[index])
            }
        }
        if !messageFeedback.isEmpty {
            for index in mergedRemoteRows.indices where mergedRemoteRows[index].role == "assistant" {
                if let reaction = messageFeedback[mergedRemoteRows[index].id] {
                    mergedRemoteRows[index].reaction = reaction
                }
            }
        }
        messages = legacyLocalRows + mergedRemoteRows + tailOutboxRows
        if messages.last(where: { $0.role == "user" })?.delivery != "read" { waitingForReply = false }
    }
    init(sessionID: UUID?, messages: [AgentChatMessage], busy: Bool, stopped: Bool = false,
         readingPosition: ChatReadingPosition? = nil, contextState: AgentContextState = .idle, canRegenerate: Bool = true) {
        self.sessionID = sessionID?.uuidString ?? "new"
        self.locale = AppLanguage.current.rawValue
        self.canRegenerate = canRegenerate
        self.busy = busy
        self.stopped = stopped
        self.contextState = stopped ? AgentContextState.idle.rawValue : contextState.rawValue
        self.readingPosition = readingPosition?.sessionID == sessionID ? readingPosition : nil
        self.messages = messages.map { message in
            Message(id: message.id, turnID: message.turnID, role: message.role, state: message.state.rawValue,
                blocks: message.blocks.map { block in
                    switch block.content {
                    case .text(let text): return .init(id: block.id, type: "text", text: text)
                    case .attachment(let item):
                        return .attachmentBlock(id: block.id, item: item)
                    case .reasoning(let text, let redacted):
                        return .init(id: block.id, type: "reasoning", text: text, redacted: redacted)
                    case .tool(let tool):
                        return .init(id: block.id, type: "tool", tool: .init(id: tool.id, name: tool.name,
                            input: tool.input, output: tool.output, state: tool.state.rawValue))
                    }
                },
                canonicalMessageID: message.id,
                sentAtMs: Self.epochMilliseconds(message.sentAt))
        }
    }
}

@MainActor private enum CommittedHistoryCache {
    struct Key: Equatable {
        let storeID: ObjectIdentifier
        let displayRevision: UInt64
        let userSignature: Int
    }
    struct RowAnchor {
        let seq: Int?
        let isCurrentSession: Bool
        let sentAtMs: Double?
    }
    struct Entry {
        let key: Key
        let committedRows: [ChatRenderSnapshot.Message]
        let rowAnchors: [RowAnchor]
        let lastDisplayIndexByRun: [String: Int]
        let assistantCountByRun: [String: Int]
    }
    static var entry: Entry?
}

private enum AttachmentPreviewDataURLCache {
    struct ResolvedPreview: Sendable {
        let dataURL: String?
        let aspectRatio: Double?
    }
    private struct Key: Hashable {
        let id: UUID
        let byteCount: Int
        let sampleHash: Int
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [Key: ResolvedPreview] = [:]
    nonisolated(unsafe) private static var order: [Key] = []
    private static let capacity = 128

    static func resolve(for item: AgentAttachment) -> ResolvedPreview {
        let sourceBytes: Data? = item.preview ?? (item.kind == .image ? item.data : nil)
        guard let bytes = sourceBytes, !bytes.isEmpty else {
            return ResolvedPreview(dataURL: nil, aspectRatio: nil)
        }
        var hasher = Hasher()
        hasher.combine(bytes.prefix(64))
        hasher.combine(bytes.suffix(64))
        let key = Key(id: item.id, byteCount: bytes.count, sampleHash: hasher.finalize())
        if let cached = lock.withLock({ entries[key] }) {
            return cached
        }
        let ratio = imageAspectRatio(from: bytes)
        let previewData: Data?
        if let existingPreview = item.preview, !existingPreview.isEmpty {
            previewData = existingPreview
        } else if item.kind == .image, let raw = item.data {
            if raw.count <= 64_000 {
                previewData = raw
            } else if let cgSource = CGImageSourceCreateWithData(raw as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let thumb = try? ClientAttachmentImporter.makePreviewThumbnail(from: cgSource) {
                previewData = thumb
            } else {
                previewData = nil
            }
        } else {
            previewData = nil
        }
        let encoded: String? = previewData.map { data in
            let mime = imageMimeType(for: data)
            return "data:\(mime);base64," + data.base64EncodedString()
        }
        let resolved = ResolvedPreview(dataURL: encoded, aspectRatio: ratio)
        return lock.withLock {
            if entries.count >= capacity, !order.isEmpty {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
            entries[key] = resolved
            order.append(key)
            return resolved
        }
    }

    private static func imageMimeType(for data: Data) -> String {
        if data.count >= 8, data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return "image/png"
        }
        if data.count >= 12,
           data.starts(with: [0x52, 0x49, 0x46, 0x46]),
           data[8] == 0x57, data[9] == 0x45, data[10] == 0x42, data[11] == 0x50 {
            return "image/webp"
        }
        if data.count >= 6, data.starts(with: [0x47, 0x49, 0x46, 0x38]) {
            return "image/gif"
        }
        return "image/jpeg"
    }

    private static func imageAspectRatio(from data: Data) -> Double? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Double,
              let h = props[kCGImagePropertyPixelHeight] as? Double,
              w > 0, h > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapped = (5...8).contains(orientation)
        let ratio = swapped ? (h / w) : (w / h)
        return ratio.isFinite && ratio > 0 ? (ratio * 1000).rounded() / 1000 : nil
    }
}

extension ChatReplyReference {
    var senderDisplayName: String {
        role == .user
            ? String(localized: "你", bundle: AppLanguage.resourceBundle)
            : "MoMo"
    }

    var composerBannerTitle: String {
        role == .user
            ? String(localized: "回复自己", bundle: AppLanguage.resourceBundle)
            : String(localized: "回复 MoMo", bundle: AppLanguage.resourceBundle)
    }
}
