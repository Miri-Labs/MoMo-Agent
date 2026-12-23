#if os(iOS)
import UIKit
import Foundation
import MoMoAgentClient
import MoMoContracts

// MARK: - Presentation Row Models

enum NativeBubblePosition: String, Equatable, Sendable {
    case single, first, middle, last
}

enum NativeChatItem: Equatable, Sendable {
    case historyLoader(HistoryLoaderRow)
    case timestamp(TimestampRow)
    case systemNotice(SystemNoticeRow)
    case userTurn(UserTurnRow)
    case assistantProcess(ProcessPartRow)
    case assistantBubble(AssistantBubbleRow)
    case assistantAttachment(AssistantAttachmentRow)
    case typing(TypingRow)

    var id: String {
        switch self {
        case .historyLoader: "__history_loader__"
        case .timestamp(let r): r.id
        case .systemNotice(let r): r.id
        case .userTurn(let r): r.id
        case .assistantProcess(let r): r.id
        case .assistantBubble(let r): r.id
        case .assistantAttachment(let r): r.id
        case .typing: "__typing__"
        }
    }

    var anchorID: String? {
        switch self {
        case .userTurn(let r): r.messageID
        case .assistantBubble(let r): "\(r.messageID):reply"
        case .systemNotice(let r): r.messageID
        default: nil
        }
    }

    var sourceMessageIDs: [String] {
        switch self {
        case .userTurn(let r): [r.messageID]
        case .assistantBubble(let r): [r.messageID]
        case .assistantProcess(let r): r.messageIDs
        case .assistantAttachment(let r): r.messageIDs
        case .systemNotice(let r): [r.messageID]
        default: []
        }
    }

    struct HistoryLoaderRow: Equatable, Sendable {
        let loading: Bool
        let error: String?
    }

    struct TimestampRow: Equatable, Sendable {
        let id: String
        let text: String
        let isFirst: Bool
    }

    struct SystemNoticeRow: Equatable, Sendable {
        let id: String
        let messageID: String
        let text: String
    }

    struct AttachmentItem: Equatable, Sendable {
        struct HTMLPreview: Equatable, Sendable {
            let badge: String?
            let heading: String?
            let summary: String?
            let actions: [String]
            let isStory: Bool
        }
        let id: String
        let attachmentID: UUID?
        let name: String
        let title: String
        let previewDataURL: String?
        let kind: String
        let mediaType: String
        let cardKind: String
        let format: String
        let size: String
        let excerpt: String?
        let duration: String?
        let aspectRatio: Double?
        let htmlPreview: HTMLPreview?
        let isGenerating: Bool
    }

    struct UserTurnRow: Equatable, Sendable {
        let id: String
        let messageID: String
        let turnID: String
        let text: String
        let attachments: [AttachmentItem]
        let delivery: String?
        let showReceipt: Bool
        let deliveryError: String?
        let deliveryAction: String?
        var spinePosition: NativeBubblePosition
        var continuesToNext: Bool
    }

    struct ProcessStep: Equatable, Sendable {
        let id: String
        let isReasoning: Bool
        let text: String
        let redacted: Bool
        let toolName: String
        let toolLabel: String
        let toolState: String
        let toolPreview: String
        let toolOutcome: String
        let toolInputPretty: String
        let toolOutput: String?
        let isActive: Bool
    }

    struct ActionCardModel: Equatable, Sendable {
        let actionID: UUID
        let kind: String
        let state: String
        let statusText: String
        let title: String
        let timeText: String?
        let detailText: String?
    }

    struct ProcessPartRow: Equatable, Sendable {
        let id: String
        let turnID: String
        let messageIDs: [String]
        let summary: String
        let completed: Bool
        let busy: Bool
        let steps: [ProcessStep]
        let actionCards: [ActionCardModel]
    }

    struct AssistantBubbleRow: Equatable, Sendable {
        let id: String
        let messageID: String
        let turnID: String
        let markdown: String
        let streaming: Bool
        let reaction: String?
        let canFeedback: Bool
        let canRegenerate: Bool
        let chatFeedbackSupported: Bool
        let feedbackSyncEpoch: Int
        let choiceStates: [String: ChatChoiceState]
        var spinePosition: NativeBubblePosition
        var continuesToNext: Bool
    }

    struct AssistantAttachmentRow: Equatable, Sendable {
        let id: String
        let turnID: String
        let messageIDs: [String]
        let item: AttachmentItem
        var spinePosition: NativeBubblePosition
        var continuesToNext: Bool
    }

    struct TypingRow: Equatable, Sendable {
        let waiting: Bool
        let statusLabel: String?
        let isContextFailed: Bool
        let reserveSlot: Bool
    }
}

// MARK: - Choice Card Specification (1:1 parity with chat-core.js)

struct NativeChoiceSpec: Equatable, Sendable {
    enum Mode: String, Equatable, Sendable { case choice, binary }
    struct Option: Equatable, Sendable {
        let id: String
        let label: String
        let detail: String
        let reply: String
        let disposition: String
    }

    let id: String
    let mode: Mode
    let kind: String
    let cardID: String
    let topic: String
    let title: String
    let detail: String
    let multi: Bool
    let options: [Option]
    let reply: String
    let submitLabel: String
    let dismissLabel: String
    let doneSubmitBadge: String
    let doneDismissBadge: String

    func cardKey(index: Int) -> String {
        cardID.isEmpty ? "card-\(max(0, index))" : cardID
    }

    func stateKey(messageID: String, index: Int) -> String {
        let key = cardKey(index: index)
        let msg = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? key : "\(msg):\(key)"
    }

    func formatReply(selectedIndices: Set<Int>) -> String {
        if mode == .binary {
            return !reply.isEmpty ? reply : (!title.isEmpty ? title : submitLabel)
        }
        let picked = selectedIndices.sorted().compactMap { $0 >= 0 && $0 < options.count ? options[$0] : nil }
        guard !picked.isEmpty else { return "" }
        if picked.count == 1 { return picked[0].reply.isEmpty ? picked[0].label : picked[0].reply }
        return picked.enumerated().map { "\($0.offset + 1). \($0.element.reply.isEmpty ? $0.element.label : $0.element.reply)" }.joined(separator: "\n")
    }

    func buildDecision(
        messageID: String,
        cardIndex: Int,
        disposition: String,
        selectedIndices: Set<Int> = [],
        reason: String = "",
        sendReply: Bool = true,
        updateReason: Bool = false
    ) -> ChatChoiceDecisionRequest {
        let normDisp = disposition == "proceed" ? "proceed" : (disposition == "defer" ? "defer" : "decline")
        let key = cardKey(index: cardIndex)
        var selectedIDs: [String] = []
        var selectedLabels: [String] = []
        var unselectedLabels: [String] = []
        var replyText = ""
        if normDisp == "proceed" {
            if mode == .binary {
                selectedIDs = ["proceed"]
                selectedLabels = [submitLabel]
                replyText = formatReply(selectedIndices: [])
            } else {
                let sorted = selectedIndices.sorted().filter { $0 >= 0 && $0 < options.count }
                let pickedSet = Set(sorted)
                selectedIDs = sorted.map { options[$0].id }
                selectedLabels = sorted.map { options[$0].label }
                unselectedLabels = options.enumerated().filter { !pickedSet.contains($0.offset) }.map(\.element.label)
                replyText = formatReply(selectedIndices: pickedSet)
            }
        } else {
            selectedLabels = [dismissLabel]
            unselectedLabels = mode == .binary ? [] : options.map(\.label)
        }
        return ChatChoiceDecisionRequest(
            messageID: messageID,
            cardKey: key,
            cardID: cardID,
            cardKind: kind,
            cardTopic: topic,
            cardTitle: title,
            disposition: normDisp,
            selectedOptionIDs: selectedIDs,
            selectedLabels: selectedLabels,
            unselectedLabels: unselectedLabels,
            replyText: replyText,
            reason: reason.trimmingCharacters(in: .whitespacesAndNewlines),
            sendReply: normDisp == "proceed" && sendReply,
            updateReason: normDisp != "proceed" && updateReason
        )
    }

    static func parse(_ rawText: String) -> NativeChoiceSpec? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func str(_ keys: String...) -> String {
            for k in keys {
                if let v = parsed[k] as? String {
                    let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { return s }
                }
            }
            return ""
        }
        var options: [Option] = []
        if let rawOptions = parsed["options"] as? [Any] {
            for entry in rawOptions {
                if options.count >= 12 { break }
                if let label = (entry as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                    options.append(Option(id: "opt-\(options.count)", label: label, detail: "", reply: label, disposition: ""))
                } else if let dict = entry as? [String: Any] {
                    let label = ((dict["label"] ?? dict["title"] ?? dict["text"]) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty else { continue }
                    let oid = ((dict["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let detail = ((dict["detail"] ?? dict["subtitle"] ?? dict["meta"]) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let reply = ((dict["reply"] as? String) ?? label).trimmingCharacters(in: .whitespacesAndNewlines)
                    let disp = ((dict["disposition"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    options.append(Option(id: oid.isEmpty ? "opt-\(options.count)" : oid, label: label, detail: detail, reply: reply.isEmpty ? label : reply, disposition: disp))
                }
            }
        }
        let rawKind = str("kind").lowercased()
        let title = str("title", "question")
        let detail = str("detail", "summary")
        let isBinary = rawKind == "decision"
        if !isBinary && options.isEmpty { return nil }
        let explicitBinaryReply: String = {
            let direct = str("reply")
            if !direct.isEmpty { return direct }
            return options.first(where: { $0.disposition != "decline" })?.reply ?? ""
        }()
        if isBinary && explicitBinaryReply.isEmpty { return nil }
        let kind = isBinary ? "decision" : (rawKind == "action_confirm" ? "action_confirm" : "choice")
        let cardID = str("id", "card_id", "cardID")
        let topic = str("topic", "card_topic")
        let bundle = AppLanguage.resourceBundle
        let submitLabel = {
            let s = str("submit_label", "submitLabel")
            return s.isEmpty ? String(localized: isBinary ? "推进" : "确认执行", bundle: bundle) : s
        }()
        let dismissLabel = {
            let s = str("dismiss_label", "dismissLabel")
            return s.isEmpty ? String(localized: isBinary ? "不推进" : "先不用", bundle: bundle) : s
        }()
        let multi: Bool = {
            if isBinary { return false }
            if (parsed["multi"] as? Bool) == false || (parsed["multi_select"] as? Bool) == false || (parsed["single"] as? Bool) == true {
                return false
            }
            return true
        }()
        let fallbackID = "choice-\(abs((title + "|" + detail + "|" + options.map(\.label).joined(separator: ",")).hashValue))"
        return NativeChoiceSpec(
            id: cardID.isEmpty ? fallbackID : cardID,
            mode: isBinary ? .binary : .choice,
            kind: kind,
            cardID: cardID,
            topic: topic,
            title: title,
            detail: detail,
            multi: multi,
            options: isBinary ? [] : options,
            reply: isBinary ? explicitBinaryReply : "",
            submitLabel: submitLabel,
            dismissLabel: dismissLabel,
            doneSubmitBadge: String(localized: isBinary ? "已推进" : "已确认", bundle: bundle),
            doneDismissBadge: dismissLabel
        )
    }
}

// MARK: - Snapshot → Flat Native Items Builder

enum NativeChatModel {
    private static let systemWriteTools: Set<String> = [
        "create_calendar_event", "update_calendar_event", "delete_calendar_event",
        "create_reminder", "update_reminder", "complete_reminder", "delete_reminder",
        "create_note", "update_note", "delete_note",
        "schedule_alarm", "reschedule_alarm", "cancel_alarm"
    ]
    private static let validActionStates: Set<String> = [
        "executing", "succeeded", "failed", "needs_clarification",
        "needs_permission", "conflict", "outcome_unknown", "cancelled"
    ]

    static func baseToolName(_ name: String) -> String {
        for prefix in ["mcp_momo_pim_", "mcp_momo_context_", "mcp_momo_recordings_", "mcp_momo_computer_"] {
            if name.hasPrefix(prefix) { return String(name.dropFirst(prefix.count)) }
        }
        return name
    }

    static func buildItems(from snapshot: ChatRenderSnapshot) -> [NativeChatItem] {
        var items: [NativeChatItem] = []
        if snapshot.hasOlderMessages || snapshot.loadingOlderMessages || snapshot.olderMessagesError != nil {
            items.append(.historyLoader(.init(loading: snapshot.loadingOlderMessages, error: snapshot.olderMessagesError)))
        }

        let markers = snapshot.nativeTimestampMarkers()
        let receiptID = snapshot.deliveryReceiptMessageID

        // Group messages into turns (mirroring chat-core.js turns(messages))
        struct MutableTurn {
            let key: String
            let id: String
            let turnID: String
            let role: String
            var state: String
            var delivery: String?
            var deliveryError: String?
            var deliveryAction: String?
            var timestampMarker: String?
            var messageIDs: [String] = []
            var attachments: [NativeChatItem.AttachmentItem] = []
            var parts: [TurnPart] = []
        }
        enum TurnPart {
            case text(id: String, messageID: String, messageState: String, reaction: String?, text: String, streaming: Bool)
            case process(id: String, messageIDs: [String], blocks: [ChatRenderSnapshot.Message.Block])
        }

        var turns: [MutableTurn] = []
        for message in snapshot.messages {
            let key = message.role == "assistant" ? "assistant:\(message.turnID)" : "\(message.role):\(message.id)"
            let turnIndex: Int
            if message.role == "assistant", let last = turns.indices.last, turns[last].key == key {
                turnIndex = last
            } else {
                turns.append(MutableTurn(
                    key: key,
                    id: message.id,
                    turnID: message.turnID,
                    role: message.role,
                    state: message.state,
                    delivery: message.delivery,
                    deliveryError: message.deliveryError,
                    deliveryAction: message.deliveryAction,
                    timestampMarker: markers[message.id]
                ))
                turnIndex = turns.count - 1
            }
            turns[turnIndex].state = message.state
            turns[turnIndex].delivery = message.delivery
            turns[turnIndex].deliveryError = message.deliveryError
            turns[turnIndex].deliveryAction = message.deliveryAction
            if !turns[turnIndex].messageIDs.contains(message.id) {
                turns[turnIndex].messageIDs.append(message.id)
            }
            if turns[turnIndex].timestampMarker == nil, let m = markers[message.id] {
                turns[turnIndex].timestampMarker = m
            }

            for (idx, block) in message.blocks.enumerated() {
                if block.type == "text" {
                    guard let text = block.text, !text.isEmpty else { continue }
                    let streaming = message.state == "streaming" && idx == message.blocks.count - 1
                    if case .text(let pid, let mid, _, _, let prevText, _) = turns[turnIndex].parts.last, mid == message.id {
                        turns[turnIndex].parts[turns[turnIndex].parts.count - 1] = .text(
                            id: pid, messageID: mid, messageState: message.state,
                            reaction: message.reaction, text: prevText + text, streaming: streaming
                        )
                    } else {
                        turns[turnIndex].parts.append(.text(
                            id: block.id, messageID: message.id, messageState: message.state,
                            reaction: message.reaction, text: text, streaming: streaming
                        ))
                    }
                } else if block.type == "attachment", (message.role == "user" || message.role == "assistant") {
                    let attUUID = block.attachmentID.flatMap(UUID.init(uuidString:))
                    let already = attUUID != nil && turns[turnIndex].attachments.contains(where: { $0.attachmentID == attUUID })
                    if !already {
                        let rawName = block.name ?? ""
                        let resolvedCardKind = Self.resolveCardKind(block: block)
                        let htmlPreview: NativeChatItem.AttachmentItem.HTMLPreview? = block.htmlPreview.map {
                            .init(
                                badge: $0.badge,
                                heading: $0.heading,
                                summary: $0.summary,
                                actions: $0.actions ?? [],
                                isStory: $0.isStory == true
                            )
                        }
                        turns[turnIndex].attachments.append(.init(
                            id: block.id,
                            attachmentID: attUUID,
                            name: rawName,
                            title: (block.title?.isEmpty == false ? block.title! : rawName),
                            previewDataURL: block.preview,
                            kind: block.kind ?? "file",
                            mediaType: block.mediaType ?? "",
                            cardKind: resolvedCardKind,
                            format: block.format ?? "",
                            size: block.size ?? "",
                            excerpt: block.excerpt,
                            duration: block.duration,
                            aspectRatio: block.aspectRatio,
                            htmlPreview: htmlPreview,
                            isGenerating: block.isGenerating == true
                        ))
                    }
                } else {
                    if case .process(let pid, var mids, var blocks) = turns[turnIndex].parts.last {
                        if !mids.contains(message.id) { mids.append(message.id) }
                        blocks.append(block)
                        turns[turnIndex].parts[turns[turnIndex].parts.count - 1] = .process(id: pid, messageIDs: mids, blocks: blocks)
                    } else {
                        turns[turnIndex].parts.append(.process(id: "\(block.id):process", messageIDs: [message.id], blocks: [block]))
                    }
                }
            }
        }

        let lastAssistantTurnKey = turns.last(where: { $0.role == "assistant" })?.key
        var firstContentRow = true

        for turn in turns {
            if let ts = turn.timestampMarker {
                items.append(.timestamp(.init(id: "ts:\(turn.id)", text: ts, isFirst: firstContentRow)))
            }
            firstContentRow = false

            if turn.role == "system" {
                let text = turn.parts.compactMap { if case .text(_, _, _, _, let t, _) = $0 { return t }; return nil }.joined(separator: "\n")
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    items.append(.systemNotice(.init(id: "sys:\(turn.id)", messageID: turn.id, text: text)))
                }
                continue
            }

            if turn.role == "user" {
                let text = turn.parts.compactMap { if case .text(_, _, _, _, let t, _) = $0 { return t }; return nil }.joined(separator: "\n\n")
                guard !text.isEmpty || !turn.attachments.isEmpty else { continue }
                items.append(.userTurn(.init(
                    id: "user:\(turn.id)",
                    messageID: turn.id,
                    turnID: turn.turnID,
                    text: text,
                    attachments: turn.attachments,
                    delivery: turn.delivery,
                    showReceipt: receiptID == turn.id,
                    deliveryError: turn.deliveryError,
                    deliveryAction: turn.deliveryAction,
                    spinePosition: .single,
                    continuesToNext: false
                )))
                continue
            }

            // Assistant turn
            let isLatestAssistant = turn.key == lastAssistantTurnKey
            let turnBusy = snapshot.busy && isLatestAssistant && turn.state == "streaming"
            let turnCompleted = !turnBusy && turn.state != "streaming"

            for part in turn.parts {
                switch part {
                case .process(let pid, let mids, let blocks):
                    let built = buildProcessRow(id: "proc:\(pid)", turnID: turn.turnID, messageIDs: mids, blocks: blocks, busy: turnBusy, completed: turnCompleted)
                    if !built.steps.isEmpty || !built.actionCards.isEmpty {
                        items.append(.assistantProcess(built))
                    }
                case .text(let pid, let mid, let mState, let fallbackReaction, let text, let streaming):
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    let reaction = ChatMessageReaction.normalize(snapshot.messageFeedback[mid] ?? fallbackReaction)
                    let eligibleFeedback = snapshot.chatFeedbackSupported
                        && !mid.isEmpty
                        && mState == "complete"
                        && !mid.hasPrefix("outgoing-")
                        && !mid.hasPrefix("local-")
                        && !mid.hasSuffix(":streaming")
                    let canRegen = snapshot.canRegenerate && !snapshot.busy && mState != "streaming" && !mid.isEmpty
                    let msgChoiceStates = snapshot.choiceStates.filter { $0.key.hasPrefix("\(mid):") || $0.value.messageID == mid }
                    items.append(.assistantBubble(.init(
                        id: "asst:\(pid)",
                        messageID: mid,
                        turnID: turn.turnID,
                        markdown: text,
                        streaming: streaming,
                        reaction: reaction,
                        canFeedback: eligibleFeedback,
                        canRegenerate: canRegen,
                        chatFeedbackSupported: snapshot.chatFeedbackSupported,
                        feedbackSyncEpoch: snapshot.feedbackSyncEpoch,
                        choiceStates: msgChoiceStates,
                        spinePosition: .single,
                        continuesToNext: false
                    )))
                }
            }

            for att in turn.attachments {
                items.append(.assistantAttachment(.init(
                    id: "att:\(turn.turnID):\(att.id)",
                    turnID: turn.turnID,
                    messageIDs: turn.messageIDs,
                    item: att,
                    spinePosition: .single,
                    continuesToNext: false
                )))
            }
        }

        // Compute Muse spine grouping across adjacent bubble rows (1:1 parity with chat-core.js computeBubblePositions)
        applyMuseSpineGrouping(&items)

        // Waiting wave / active status footer
        let waiting = snapshot.waitingForReply ?? (snapshot.busy && snapshot.messages.last?.role == "user")
        let reserveReply = !snapshot.stopped && snapshot.messages.last?.role == "user" && snapshot.messages.last?.delivery != "failed"
        let statusLabel = contextOrActivityLabel(snapshot: snapshot, waiting: waiting)
        let isContextFailed = snapshot.contextState == "failed"
        if waiting || reserveReply || statusLabel != nil {
            items.append(.typing(.init(
                waiting: waiting,
                statusLabel: waiting ? nil : statusLabel,
                isContextFailed: isContextFailed,
                reserveSlot: reserveReply
            )))
        }

        return items
    }

    private static func applyMuseSpineGrouping(_ items: inout [NativeChatItem]) {
        enum Role { case user, assistant }
        var runStart: Int?
        var runRole: Role?

        func flush(_ endExclusive: Int) {
            guard let start = runStart else { return }
            let count = endExclusive - start
            for idx in start..<endExclusive {
                let offset = idx - start
                let pos: NativeBubblePosition = count == 1 ? .single : (offset == 0 ? .first : (offset == count - 1 ? .last : .middle))
                let hasNext = idx + 1 < endExclusive
                switch items[idx] {
                case .userTurn(var row):
                    row.spinePosition = pos
                    row.continuesToNext = hasNext
                    items[idx] = .userTurn(row)
                case .assistantBubble(var row):
                    row.spinePosition = pos
                    row.continuesToNext = hasNext
                    items[idx] = .assistantBubble(row)
                case .assistantAttachment(var row):
                    row.spinePosition = pos
                    row.continuesToNext = hasNext
                    items[idx] = .assistantAttachment(row)
                default: break
                }
            }
            runStart = nil
            runRole = nil
        }

        for idx in items.indices {
            switch items[idx] {
            case .userTurn(let row):
                if !row.attachments.isEmpty { flush(idx) }
                if runRole != .user {
                    flush(idx)
                    runStart = idx
                    runRole = .user
                }
                if row.delivery == "failed" || row.showReceipt {
                    flush(idx + 1)
                }
            case .assistantBubble, .assistantAttachment:
                if runRole != .assistant {
                    flush(idx)
                    runStart = idx
                    runRole = .assistant
                }
            default:
                flush(idx)
            }
        }
        flush(items.count)
    }

    private static func resolveCardKind(block: ChatRenderSnapshot.Message.Block) -> String {
        if block.isGenerating == true { return "generating" }
        if let explicit = block.cardKind?.lowercased(),
           ["image", "video", "html", "story", "markdown", "document", "recording"].contains(explicit) {
            return explicit
        }
        let kind = (block.kind ?? "").lowercased()
        let mime = (block.mediaType ?? "").lowercased()
        let fmt = (block.format ?? "").lowercased()
        let ext = ((block.name ?? "") as NSString).pathExtension.lowercased()
        if kind == "image" || mime.hasPrefix("image/") { return "image" }
        if mime.hasPrefix("video/") || ["mp4", "mov", "m4v", "webm"].contains(fmt) || ["mp4", "mov", "m4v", "webm"].contains(ext) {
            return "video"
        }
        if mime.contains("html") || fmt == "html" || fmt == "htm" || fmt == "story" || ext == "html" || ext == "htm" {
            return block.htmlPreview?.isStory == true ? "story" : "html"
        }
        if mime.contains("markdown") || fmt == "md" || fmt == "markdown" || ext == "md" || ext == "markdown" {
            return "markdown"
        }
        return "document"
    }

    private static func contextOrActivityLabel(snapshot: ChatRenderSnapshot, waiting: Bool) -> String? {
        let bundle = AppLanguage.resourceBundle
        if snapshot.contextState == "compacting" {
            return String(localized: "正在整理上下文", bundle: bundle)
        }
        if snapshot.contextState == "failed" {
            return String(localized: "上下文整理失败", bundle: bundle)
        }
        if !waiting, snapshot.busy, let last = snapshot.messages.last, last.role == "assistant", last.state == "streaming" {
            if let lastBlock = last.blocks.last {
                if lastBlock.type == "reasoning" { return String(localized: "正在思考", bundle: bundle) }
                if lastBlock.type == "tool", let t = lastBlock.tool, t.state == "running" {
                    return toolLabel(name: t.name, running: true)
                }
            }
        }
        return nil
    }

    private static func toolLabel(name: String, running: Bool) -> String {
        let base = baseToolName(name)
        let bundle = AppLanguage.resourceBundle
        switch base {
        case "get_context_status": return String(localized: running ? "核对资料范围" : "已核对资料范围", bundle: bundle)
        case "list_recordings": return String(localized: running ? "查找录音" : "已查找录音", bundle: bundle)
        case "search_transcripts": return String(localized: running ? "搜索录音内容" : "已搜索录音内容", bundle: bundle)
        case "read_transcript": return String(localized: running ? "读取录音原文" : "已读取录音原文", bundle: bundle)
        case "memory": return String(localized: running ? "更新记忆" : "已更新记忆", bundle: bundle)
        default:
            let readable = base.replacingOccurrences(of: "_", with: " ")
            return running ? "\(String(localized: "正在调用", bundle: bundle)) \(readable)" : readable
        }
    }

    private static func buildProcessRow(
        id: String,
        turnID: String,
        messageIDs: [String],
        blocks: [ChatRenderSnapshot.Message.Block],
        busy: Bool,
        completed: Bool
    ) -> NativeChatItem.ProcessPartRow {
        let bundle = AppLanguage.resourceBundle
        var steps: [NativeChatItem.ProcessStep] = []
        var actionCards: [NativeChatItem.ActionCardModel] = []
        var toolCount = 0
        var hasReasoning = false

        for (idx, block) in blocks.enumerated() {
            let isTailActive = busy && idx == blocks.count - 1
            if block.type == "reasoning" {
                hasReasoning = true
                let text = block.redacted == true ? String(localized: "推理过程已省略", bundle: bundle) : (block.text ?? "")
                steps.append(.init(
                    id: block.id, isReasoning: true, text: text, redacted: block.redacted == true,
                    toolName: "", toolLabel: String(localized: "思考过程", bundle: bundle),
                    toolState: isTailActive ? "running" : "complete",
                    toolPreview: "", toolOutcome: "", toolInputPretty: "", toolOutput: nil, isActive: isTailActive
                ))
            } else if block.type == "tool", let tool = block.tool {
                toolCount += 1
                let running = tool.state == "running" && busy
                let label = toolLabel(name: tool.name, running: running)
                let preview = extractToolPreview(input: tool.input)
                let outcome = extractToolOutcome(output: tool.output, state: tool.state)
                steps.append(.init(
                    id: block.id, isReasoning: false, text: "", redacted: false,
                    toolName: tool.name, toolLabel: label,
                    toolState: running ? "running" : tool.state,
                    toolPreview: preview, toolOutcome: outcome,
                    toolInputPretty: prettyJSON(tool.input), toolOutput: tool.output, isActive: running
                ))
                if let card = parseActionCard(tool: tool) {
                    actionCards.append(card)
                }
            }
        }

        let summary: String
        if busy {
            summary = steps.last?.isReasoning == true
                ? String(localized: "正在思考", bundle: bundle)
                : (steps.last?.toolLabel ?? String(localized: "处理中", bundle: bundle))
        } else if toolCount > 0 && hasReasoning {
            summary = String(localized: "思考并调用了 \(toolCount) 个工具", bundle: bundle)
        } else if toolCount > 0 {
            summary = String(localized: "已调用 \(toolCount) 个工具", bundle: bundle)
        } else {
            summary = String(localized: "已思考", bundle: bundle)
        }

        return .init(id: id, turnID: turnID, messageIDs: messageIDs, summary: summary, completed: completed, busy: busy, steps: steps, actionCards: actionCards)
    }

    private static func extractToolPreview(input: String) -> String {
        guard let data = input.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        for key in ["query", "title", "path", "text", "date", "action"] {
            if let s = dict[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return String(s.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            }
        }
        return ""
    }

    private static func extractToolOutcome(output: String?, state: String) -> String {
        let bundle = AppLanguage.resourceBundle
        if state == "failed" { return String(localized: "失败", bundle: bundle) }
        if state == "interrupted" { return String(localized: "已中断", bundle: bundle) }
        guard let output, !output.isEmpty else { return "" }
        if let data = output.data(using: .utf8), let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let msg = dict["summary"] as? String ?? dict["message"] as? String ?? dict["error"] as? String {
                return String(msg.prefix(120))
            }
        }
        return String(output.prefix(120))
    }

    private static func prettyJSON(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8) else { return raw }
        return str
    }

    private static func parseActionCard(tool: ChatRenderSnapshot.Message.Block.Tool) -> NativeChatItem.ActionCardModel? {
        let base = baseToolName(tool.name)
        guard systemWriteTools.contains(base),
              let output = tool.output,
              let data = output.data(using: .utf8),
              let receipt = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawID = receipt["actionID"] as? String,
              let actionID = UUID(uuidString: rawID),
              let state = receipt["state"] as? String,
              validActionStates.contains(state) else { return nil }

        let bundle = AppLanguage.resourceBundle
        let resource = receipt["resource"] as? [String: Any] ?? [:]
        let fields = resource["fields"] as? [String: Any] ?? [:]
        let inferredKind: String = base.contains("alarm") ? "alarm" : (base.contains("reminder") ? "reminder" : (base.contains("note") ? "note" : "event"))
        let kind = (resource["kind"] as? String) ?? inferredKind
        let title = (fields["title"] as? String ?? resource["title"] as? String ?? receipt["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let statusText: String = {
            if state == "succeeded" {
                switch base {
                case "schedule_alarm": return String(localized: "已设定", bundle: bundle)
                case "reschedule_alarm", "update_reminder", "update_calendar_event", "update_note": return String(localized: "已更新", bundle: bundle)
                case "cancel_alarm": return String(localized: "已取消", bundle: bundle)
                case "complete_reminder": return String(localized: "已完成", bundle: bundle)
                case "delete_reminder", "delete_calendar_event", "delete_note": return String(localized: "已删除", bundle: bundle)
                default: return String(localized: "已添加", bundle: bundle)
                }
            }
            switch state {
            case "executing": return String(localized: "正在处理", bundle: bundle)
            case "failed": return String(localized: "未完成", bundle: bundle)
            case "needs_clarification": return String(localized: "需要补充信息", bundle: bundle)
            case "needs_permission": return String(localized: "需要连接权限", bundle: bundle)
            case "conflict": return String(localized: "系统内容已变化", bundle: bundle)
            case "outcome_unknown": return String(localized: "结果待核对", bundle: bundle)
            case "cancelled": return String(localized: "已取消", bundle: bundle)
            default: return String(localized: "操作已确认", bundle: bundle)
            }
        }()

        var timeText: String?
        var detailText: String?
        if kind == "note" {
            detailText = (fields["folder"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "备忘录", bundle: bundle)
        } else if kind == "alarm", let weekly = fields["weeklySchedule"] as? [String: Any] {
            if let h = weekly["hour"] as? Int, let m = weekly["minute"] as? Int {
                timeText = String(format: "%02d:%02d", h, m)
            }
            let names = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"].map { String(localized: String.LocalizationValue($0), bundle: bundle) }
            let days = ((weekly["weekdays"] as? [Int]) ?? []).sorted().compactMap { ($0 >= 1 && $0 <= 7) ? names[$0 - 1] : nil }
            if !days.isEmpty { detailText = days.joined(separator: "、") }
        } else {
            let rawDate = (kind == "alarm" ? fields["fireAt"] : (kind == "reminder" ? (fields["dueAt"] ?? fields["dueDate"]) : fields["start"])) as? String
            if let rawDate {
                let dateOnly = rawDate.count == 10 && rawDate.contains("-")
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let parsed = iso.date(from: dateOnly ? "\(rawDate)T12:00:00Z" : rawDate)
                    ?? ISO8601DateFormatter().date(from: dateOnly ? "\(rawDate)T12:00:00Z" : rawDate)
                if let parsed {
                    let df = DateFormatter()
                    df.locale = Locale(identifier: AppLanguage.current.rawValue == "zh-Hans" ? "zh-CN" : AppLanguage.current.rawValue)
                    df.dateFormat = "M月d日 EEE"
                    detailText = df.string(from: parsed)
                    if !dateOnly {
                        let tf = DateFormatter()
                        tf.dateFormat = "HH:mm"
                        timeText = tf.string(from: parsed)
                    }
                }
            }
        }
        if let extra = receipt["message"] as? String, !extra.isEmpty, state != "succeeded" {
            detailText = detailText.map { "\($0) · \(extra)" } ?? extra
        }

        let fallbackTitle = kind == "alarm" ? String(localized: "闹钟", bundle: bundle)
            : (kind == "reminder" ? String(localized: "待办", bundle: bundle)
            : (kind == "note" ? String(localized: "备忘录", bundle: bundle) : String(localized: "日程", bundle: bundle)))
        return .init(
            actionID: actionID,
            kind: kind,
            state: state,
            statusText: statusText,
            title: title.isEmpty ? fallbackTitle : title,
            timeText: timeText,
            detailText: detailText
        )
    }
}

// MARK: - Native Chat Markdown & Math Renderer

enum NativeChatBlock: Equatable {
    case richText(NSAttributedString)
    case codeBlock(language: String, code: String)
    case table(headers: [NSAttributedString], rows: [[NSAttributedString]])
    case mathBlock(String)
    case choiceCard(spec: NativeChoiceSpec, cardIndex: Int)
}

enum NativeChatPalette {
    static func canvas(dark: Bool) -> UIColor {
        UIColor(white: dark ? 22 / 255.0 : 250 / 255.0, alpha: 1)
    }
    static func ink(dark: Bool) -> UIColor {
        dark ? UIColor(white: 245 / 255.0, alpha: 1) : UIColor(white: 28 / 255.0, alpha: 1)
    }
    static func muted(dark: Bool) -> UIColor {
        dark ? UIColor(white: 245 / 255.0, alpha: 0.56) : UIColor(white: 28 / 255.0, alpha: 0.58)
    }
    static func line(dark: Bool) -> UIColor {
        dark ? UIColor(white: 245 / 255.0, alpha: 0.08) : UIColor(white: 28 / 255.0, alpha: 0.09)
    }
    static func lineStrong(dark: Bool) -> UIColor {
        dark ? UIColor(white: 245 / 255.0, alpha: 0.16) : UIColor(white: 28 / 255.0, alpha: 0.16)
    }
    static func surface(dark: Bool) -> UIColor {
        dark ? UIColor(white: 245 / 255.0, alpha: 0.055) : UIColor(white: 28 / 255.0, alpha: 0.052)
    }
    static func elevated(dark: Bool) -> UIColor {
        dark ? UIColor(white: 31 / 255.0, alpha: 1) : .white
    }
    static func stageFrame(dark: Bool) -> UIColor {
        dark ? UIColor(red: 23 / 255, green: 23 / 255, blue: 26 / 255, alpha: 1) : UIColor(red: 247 / 255, green: 247 / 255, blue: 245 / 255, alpha: 1)
    }
    static func userBubbleBg(dark: Bool) -> UIColor {
        dark ? UIColor(red: 46 / 255, green: 46 / 255, blue: 51 / 255, alpha: 1) : UIColor(white: 28 / 255.0, alpha: 1)
    }
    static func userBubbleFg(dark: Bool) -> UIColor {
        dark ? UIColor(red: 247 / 255, green: 247 / 255, blue: 248 / 255, alpha: 1) : UIColor(white: 252 / 255.0, alpha: 1)
    }
    static func assistantBubbleBg(dark: Bool) -> UIColor {
        dark ? UIColor(red: 29 / 255, green: 29 / 255, blue: 32 / 255, alpha: 1) : UIColor(red: 242 / 255, green: 242 / 255, blue: 240 / 255, alpha: 1)
    }
    static func assistantBubbleRing(dark: Bool) -> UIColor {
        dark ? UIColor(white: 1, alpha: 0.068) : UIColor(white: 28 / 255.0, alpha: 0.065)
    }
    static func assistantCodeBg(dark: Bool) -> UIColor {
        dark ? UIColor(white: 19 / 255.0, alpha: 1) : UIColor(red: 252 / 255, green: 252 / 255, blue: 251 / 255, alpha: 1)
    }
    static func failure(dark: Bool) -> UIColor {
        dark ? UIColor(red: 1, green: 100 / 255, blue: 99 / 255, alpha: 1) : UIColor(red: 205 / 255, green: 40 / 255, blue: 52 / 255, alpha: 1)
    }
    static func reactionTint(_ reaction: String, dark: Bool) -> UIColor {
        switch reaction {
        case "heart": return dark ? UIColor(red: 226 / 255, green: 120 / 255, blue: 120 / 255, alpha: 1) : UIColor(red: 201 / 255, green: 88 / 255, blue: 88 / 255, alpha: 1)
        case "thumbs_down": return dark ? UIColor(red: 161 / 255, green: 161 / 255, blue: 168 / 255, alpha: 1) : UIColor(red: 107 / 255, green: 107 / 255, blue: 112 / 255, alpha: 1)
        case "spark": return dark ? UIColor(red: 223 / 255, green: 176 / 255, blue: 98 / 255, alpha: 1) : UIColor(red: 182 / 255, green: 132 / 255, blue: 54 / 255, alpha: 1)
        case "smile": return dark ? UIColor(red: 116 / 255, green: 176 / 255, blue: 148 / 255, alpha: 1) : UIColor(red: 74 / 255, green: 124 / 255, blue: 102 / 255, alpha: 1)
        default: return ink(dark: dark)
        }
    }
}

enum NativeChatMarkdown {
    private final class CacheBox: NSObject {
        let blocks: [NativeChatBlock]
        init(_ blocks: [NativeChatBlock]) { self.blocks = blocks }
    }
    private nonisolated(unsafe) static let cache: NSCache<NSString, CacheBox> = {
        let c = NSCache<NSString, CacheBox>()
        c.countLimit = 512
        return c
    }()

    private static let memoryRootNotes: Set<String> = [
        "BRIEFING.MD", "MEMORY.MD", "USER.MD", "MIND.MD", "PROACTIVE_PREFERENCES.MD", "LEARNINGS.MD"
    ]
    private static let sourceURLRegex = try! NSRegularExpression(
        pattern: #"^momoagent://source/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\?(?:version=[1-9][0-9]*&generation=(?:0|[1-9][0-9]*)|generation=(?:0|[1-9][0-9]*)&version=[1-9][0-9]*)$"#,
        options: [.caseInsensitive]
    )
    private static let bareSourceRegex = try! NSRegularExpression(
        pattern: #"momoagent://source/[^\s<>"'`，。；！？、（）【】\[\]()]+"#,
        options: [.caseInsensitive]
    )
    private static let tableSeparatorRegex = try! NSRegularExpression(
        pattern: #"^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$"#
    )
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let fracRegex = try! NSRegularExpression(pattern: #"\\frac\{([^{}]+)\}\{([^{}]+)\}"#)
    private static let sqrtRegex = try! NSRegularExpression(pattern: #"\\sqrt\{([^{}]+)\}"#)
    private static let mathTextRegex = try! NSRegularExpression(pattern: #"\\(?:text|mathrm|mathbf|mathit|operatorname)\{([^{}]+)\}"#)
    private static let codeKeywordRegex = try! NSRegularExpression(
        pattern: #"\b(?:func|let|var|if|else|guard|return|struct|class|enum|protocol|import|async|await|try|catch|throw|for|while|switch|case|def|from|as|with|yield|const|function|export|default|true|false|nil|null|None|True|False|self|Self|private|public|static|final)\b"#
    )
    private static let codeNumberRegex = try! NSRegularExpression(pattern: #"\b\d+(?:\.\d+)?\b"#)
    private static let codeStringRegex = try! NSRegularExpression(pattern: #"\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*'"#)
    private static let codeCommentRegex = try! NSRegularExpression(pattern: #"//[^\n]*|#[^\n]*"#)

    static func isRecordingSourceURL(_ value: String) -> Bool {
        let range = NSRange(value.startIndex..., in: value)
        return sourceURLRegex.firstMatch(in: value, range: range) != nil
    }

    static func isMemoryNotePath(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("\\"), !trimmed.contains("..") else { return false }
        if memoryRootNotes.contains(trimmed.uppercased()) { return true }
        guard trimmed.lowercased().hasSuffix(".md") else { return false }
        let segs = trimmed.split(separator: "/")
        return segs.count >= 2 && segs.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func blocks(for markdown: String, streaming: Bool, dark: Bool, scale: CGFloat) -> [NativeChatBlock] {
        let bucketScale = Int((scale * 100).rounded())
        var hasher = Hasher()
        hasher.combine(markdown)
        hasher.combine(streaming)
        hasher.combine(dark)
        hasher.combine(bucketScale)
        let key = "\(markdown.utf8.count):\(hasher.finalize())" as NSString
        if !streaming, let hit = cache.object(forKey: key) { return hit.blocks }
        let parsed = parse(markdown: markdown, streaming: streaming, dark: dark, scale: scale)
        if !streaming { cache.setObject(CacheBox(parsed), forKey: key) }
        return parsed
    }

    static func userAttributedText(_ text: String, dark: Bool, scale: CGFloat) -> NSAttributedString {
        let fontSize = 16 * scale
        let style = NSMutableParagraphStyle()
        style.lineSpacing = max(2, fontSize * 0.28)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: NativeChatPalette.userBubbleFg(dark: dark),
            .paragraphStyle: style
        ]
        return linkifyBareURLs(in: NSMutableAttributedString(string: text, attributes: attrs), linkColor: NativeChatPalette.userBubbleFg(dark: dark))
    }

    private static func parse(markdown: String, streaming: Bool, dark: Bool, scale: CGFloat) -> [NativeChatBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var result: [NativeChatBlock] = []
        var pendingText = NSMutableAttributedString()
        var choiceIndex = 0
        var i = 0

        func flushText() {
            if pendingText.length > 0 {
                // Trim trailing newline
                while pendingText.string.hasSuffix("\n") {
                    pendingText.deleteCharacters(in: NSRange(location: pendingText.length - 1, length: 1))
                }
                if pendingText.length > 0 {
                    result.append(.richText(pendingText))
                }
                pendingText = NSMutableAttributedString()
            }
        }

        func appendParagraph(_ attr: NSAttributedString) {
            if pendingText.length > 0 { pendingText.append(NSAttributedString(string: "\n")) }
            pendingText.append(attr)
        }

        let baseSize = 16 * scale
        let ink = NativeChatPalette.ink(dark: dark)
        let muted = NativeChatPalette.muted(dark: dark)

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Fenced code block / momo-choices
            if let fence = leadingFence(trimmed) {
                let lang = trimmed.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                var bodyLines: [String] = []
                var j = i + 1
                var closed = false
                while j < lines.count {
                    let cand = lines[j].trimmingCharacters(in: .whitespaces)
                    if cand.hasPrefix(fence), cand.allSatisfy({ $0 == fence.first }) {
                        closed = true
                        j += 1
                        break
                    }
                    bodyLines.append(lines[j])
                    j += 1
                }
                if !closed && streaming {
                    let raw = lines[i..<lines.count].joined(separator: "\n")
                    appendParagraph(plainSegment(raw, fontSize: baseSize, color: ink, paragraphSpacing: 0))
                    break
                }
                flushText()
                let code = bodyLines.joined(separator: "\n")
                if lang.lowercased() == "momo-choices", let spec = NativeChoiceSpec.parse(code) {
                    result.append(.choiceCard(spec: spec, cardIndex: choiceIndex))
                    choiceIndex += 1
                } else {
                    result.append(.codeBlock(language: lang.isEmpty ? "text" : lang, code: code))
                }
                i = j
                continue
            }

            // 2. Display math block $$...$$
            if trimmed.hasPrefix("$$") {
                if trimmed.count > 4, trimmed.hasSuffix("$$") {
                    flushText()
                    let inner = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    result.append(.mathBlock(formatLatex(inner)))
                    i += 1
                    continue
                }
                var mathLines: [String] = []
                let rest = String(trimmed.dropFirst(2))
                if !rest.isEmpty { mathLines.append(rest) }
                var j = i + 1
                var closed = false
                while j < lines.count {
                    let cur = lines[j].trimmingCharacters(in: .whitespaces)
                    if cur.hasSuffix("$$") {
                        let before = String(cur.dropLast(2))
                        if !before.isEmpty { mathLines.append(before) }
                        closed = true
                        j += 1
                        break
                    }
                    mathLines.append(lines[j])
                    j += 1
                }
                if closed {
                    flushText()
                    result.append(.mathBlock(formatLatex(mathLines.joined(separator: "\n"))))
                    i = j
                    continue
                }
            }

            // 3. GFM table
            if i + 1 < lines.count, line.contains("|"), isTableSeparator(lines[i + 1]) {
                let headerCells = splitTableRow(line)
                var bodyRows: [[String]] = []
                var j = i + 2
                while j < lines.count {
                    let rowLine = lines[j].trimmingCharacters(in: .whitespaces)
                    if rowLine.isEmpty || !rowLine.contains("|") { break }
                    bodyRows.append(splitTableRow(lines[j]))
                    j += 1
                }
                flushText()
                let tableFont = 14 * scale
                let headersAttr = headerCells.map { renderInline($0, fontSize: tableFont * 0.9, weight: .semibold, color: muted, dark: dark) }
                let rowsAttr = bodyRows.map { row in
                    (0..<headerCells.count).map { col in
                        renderInline(col < row.count ? row[col] : "", fontSize: tableFont, weight: .regular, color: ink, dark: dark)
                    }
                }
                result.append(.table(headers: headersAttr, rows: rowsAttr))
                i = j
                continue
            }

            // 4. Empty line
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 5. Horizontal rule
            if isHorizontalRule(trimmed) {
                let style = NSMutableParagraphStyle()
                style.paragraphSpacing = 8
                style.paragraphSpacingBefore = 6
                appendParagraph(NSAttributedString(string: "──────────", attributes: [
                    .font: UIFont.systemFont(ofSize: baseSize * 0.75),
                    .foregroundColor: NativeChatPalette.lineStrong(dark: dark),
                    .paragraphStyle: style
                ]))
                i += 1
                continue
            }

            // 6. Headings (# .. ######)
            if let (level, headingText) = parseHeading(trimmed) {
                let mult: CGFloat = switch level { case 1: 1.22; case 2: 1.11; case 3: 1.04; default: 0.98 }
                let style = NSMutableParagraphStyle()
                style.lineSpacing = baseSize * 0.2
                style.paragraphSpacingBefore = pendingText.length > 0 ? 12 : 0
                style.paragraphSpacing = 5
                let attr = renderInline(headingText, fontSize: baseSize * mult, weight: .semibold, color: ink, dark: dark, paragraphStyle: style)
                appendParagraph(attr)
                i += 1
                continue
            }

            // 7. Blockquote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                var j = i
                while j < lines.count {
                    let t = lines[j].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    var content = String(t.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    quoteLines.append(content)
                    j += 1
                }
                let style = NSMutableParagraphStyle()
                style.lineSpacing = baseSize * 0.28
                style.firstLineHeadIndent = 12
                style.headIndent = 12
                style.paragraphSpacing = 8
                let attr = NSMutableAttributedString(string: "▎ ", attributes: [
                    .font: UIFont.systemFont(ofSize: baseSize, weight: .semibold),
                    .foregroundColor: NativeChatPalette.lineStrong(dark: dark),
                    .paragraphStyle: style
                ])
                attr.append(renderInline(quoteLines.joined(separator: "\n"), fontSize: baseSize, weight: .regular, color: muted, dark: dark, paragraphStyle: style))
                appendParagraph(attr)
                i = j
                continue
            }

            // 8. List items (unordered, ordered, task)
            if let (marker, body, indent) = parseListItem(line) {
                let style = NSMutableParagraphStyle()
                style.lineSpacing = baseSize * 0.26
                let left = CGFloat(indent) * 14 + 4
                style.firstLineHeadIndent = left
                style.headIndent = left + 18
                style.paragraphSpacing = 4
                let attr = NSMutableAttributedString(string: "\(marker) ", attributes: [
                    .font: UIFont.systemFont(ofSize: baseSize, weight: .medium),
                    .foregroundColor: muted,
                    .paragraphStyle: style
                ])
                attr.append(renderInline(body, fontSize: baseSize, weight: .regular, color: ink, dark: dark, paragraphStyle: style))
                appendParagraph(attr)
                i += 1
                continue
            }

            // 9. Regular paragraph (merge consecutive plain lines)
            var paraLines = [line]
            var j = i + 1
            while j < lines.count {
                let next = lines[j]
                let nt = next.trimmingCharacters(in: .whitespaces)
                if nt.isEmpty || leadingFence(nt) != nil || nt.hasPrefix("$$") || nt.hasPrefix(">")
                    || parseHeading(nt) != nil || parseListItem(next) != nil || isHorizontalRule(nt)
                    || (j + 1 < lines.count && next.contains("|") && isTableSeparator(lines[j + 1])) {
                    break
                }
                paraLines.append(next)
                j += 1
            }
            let style = NSMutableParagraphStyle()
            style.lineSpacing = baseSize * 0.30
            style.paragraphSpacing = 8
            appendParagraph(renderInline(paraLines.joined(separator: "\n"), fontSize: baseSize, weight: .regular, color: ink, dark: dark, paragraphStyle: style))
            i = j
        }

        flushText()
        return result
    }

    private static func leadingFence(_ trimmed: String) -> String? {
        if trimmed.hasPrefix("```") {
            let n = trimmed.prefix(while: { $0 == "`" }).count
            return String(repeating: "`", count: n)
        }
        if trimmed.hasPrefix("~~~") {
            let n = trimmed.prefix(while: { $0 == "~" }).count
            return String(repeating: "~", count: n)
        }
        return nil
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let range = NSRange(line.startIndex..., in: line)
        return tableSeparatorRegex.firstMatch(in: line, range: range) != nil
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        return stripped.count >= 3 && (stripped.allSatisfy { $0 == "-" } || stripped.allSatisfy { $0 == "*" } || stripped.allSatisfy { $0 == "_" })
    }

    private static func parseHeading(_ trimmed: String) -> (Int, String)? {
        let hashes = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes), trimmed.count > hashes else { return nil }
        let after = trimmed.dropFirst(hashes)
        guard after.first == " " else { return nil }
        return (hashes, String(after.dropFirst()).trimmingCharacters(in: .whitespaces))
    }

    private static func parseListItem(_ line: String) -> (String, String, Int)? {
        let spaces = line.prefix(while: { $0 == " " || $0 == "\t" }).count
        let trimmed = String(line.dropFirst(spaces))
        let indent = min(3, spaces / 2)
        if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") { return ("☑", String(trimmed.dropFirst(6)), indent) }
        if trimmed.hasPrefix("- [ ] ") { return ("☐", String(trimmed.dropFirst(6)), indent) }
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            return ("•", String(trimmed.dropFirst(2)), indent)
        }
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx].isNumber { idx = trimmed.index(after: idx) }
        if idx > trimmed.startIndex, idx < trimmed.endIndex, trimmed[idx] == "." {
            let afterDot = trimmed.index(after: idx)
            if afterDot < trimmed.endIndex, trimmed[afterDot] == " " {
                return (String(trimmed[..<afterDot]), String(trimmed[trimmed.index(after: afterDot)...]), indent)
            }
        }
        return nil
    }

    private static func plainSegment(_ text: String, fontSize: CGFloat, color: UIColor, paragraphSpacing: CGFloat) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = fontSize * 0.28
        style.paragraphSpacing = paragraphSpacing
        return NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: fontSize),
            .foregroundColor: color,
            .paragraphStyle: style
        ])
    }

    static func renderInline(
        _ raw: String,
        fontSize: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        dark: Bool,
        paragraphStyle: NSParagraphStyle? = nil
    ) -> NSAttributedString {
        // Pre-normalize bare momoagent://source/ citations and inline $math$ before Foundation inline parsing
        let bundle = AppLanguage.resourceBundle
        var prepared = replaceBareSourceURLs(in: raw, label: String(localized: "查看录音", bundle: bundle))
        prepared = replaceInlineMath(in: prepared)

        let baseFont = UIFont.systemFont(ofSize: fontSize, weight: weight)
        let out: NSMutableAttributedString
        if let parsed = try? AttributedString(markdown: prepared, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            out = NSMutableAttributedString(attributedString: NSAttributedString(parsed))
        } else {
            out = NSMutableAttributedString(string: prepared)
        }

        let fullRange = NSRange(location: 0, length: out.length)
        let codeFont = UIFont.monospacedSystemFont(ofSize: fontSize * 0.86, weight: .regular)
        let codeBg = NativeChatPalette.surface(dark: dark)

        // Apply base styling while preserving inline bold/italic/code/strikethrough/link semantics
        var memoryCodeReplacements: [(NSRange, String)] = []
        out.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            var nextFont = baseFont
            var isCode = false
            if let existingFont = attrs[.font] as? UIFont {
                let traits = existingFont.fontDescriptor.symbolicTraits
                if traits.contains(.traitMonoSpace) {
                    isCode = true
                    nextFont = codeFont
                } else {
                    var combined: UIFontDescriptor.SymbolicTraits = []
                    if traits.contains(.traitBold) || weight == .semibold || weight == .bold { combined.insert(.traitBold) }
                    if traits.contains(.traitItalic) { combined.insert(.traitItalic) }
                    if !combined.isEmpty, let desc = baseFont.fontDescriptor.withSymbolicTraits(combined) {
                        nextFont = UIFont(descriptor: desc, size: fontSize)
                    }
                }
            }
            out.addAttribute(.font, value: nextFont, range: range)
            out.addAttribute(.foregroundColor, value: color, range: range)
            if let paragraphStyle { out.addAttribute(.paragraphStyle, value: paragraphStyle, range: range) }
            if isCode {
                let slice = (out.string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
                if attrs[.link] == nil, isMemoryNotePath(slice) {
                    memoryCodeReplacements.append((range, slice))
                } else {
                    out.addAttribute(.backgroundColor, value: codeBg, range: range)
                }
            }
            if let linkVal = attrs[.link] {
                let urlStr = (linkVal as? URL)?.absoluteString ?? (linkVal as? String) ?? ""
                if isAllowedLink(urlStr), let url = URL(string: urlStr) {
                    out.addAttribute(.link, value: url, range: range)
                    out.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
                    out.addAttribute(.underlineColor, value: NativeChatPalette.lineStrong(dark: dark), range: range)
                } else {
                    out.removeAttribute(.link, range: range)
                }
            }
        }

        // Convert inline memory note paths (`projects/foo.md`) into clickable momoagent://memory/ chips
        for (range, notePath) in memoryCodeReplacements.reversed() {
            let encoded = notePath.split(separator: "/").map {
                String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
            }.joined(separator: "/")
            if let url = URL(string: "momoagent://memory/\(encoded)") {
                var linkAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: fontSize * 0.88, weight: .medium),
                    .foregroundColor: color,
                    .backgroundColor: codeBg,
                    .link: url
                ]
                if let paragraphStyle { linkAttrs[.paragraphStyle] = paragraphStyle }
                out.replaceCharacters(in: range, with: NSAttributedString(string: " 📔 \(notePath) ", attributes: linkAttrs))
            }
        }

        // Compact recording source links whose label equals raw URL
        out.enumerateAttribute(.link, in: NSRange(location: 0, length: out.length), options: .reverse) { value, range, _ in
            guard let url = value as? URL, isRecordingSourceURL(url.absoluteString) else { return }
            let current = (out.string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            if current == url.absoluteString {
                let attrs = out.attributes(at: range.location, effectiveRange: nil)
                out.replaceCharacters(in: range, with: NSAttributedString(string: String(localized: "查看录音", bundle: bundle), attributes: attrs))
            }
        }

        return linkifyBareURLs(in: out, linkColor: color)
    }

    private static func isAllowedLink(_ urlStr: String) -> Bool {
        let lower = urlStr.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://")
            || lower.hasPrefix("momoagent://source/") || lower.hasPrefix("momoagent://memory/")
    }

    private static func replaceBareSourceURLs(in text: String, label: String) -> String {
        let ns = text as NSString
        let matches = bareSourceRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            // Skip if already inside Markdown link target `](...)` or inline code `` `...` ``
            if match.range.location >= 2 {
                let prefix = ns.substring(with: NSRange(location: match.range.location - 2, length: 2))
                if prefix == "](" { continue }
            }
            if match.range.location >= 1, ns.substring(with: NSRange(location: match.range.location - 1, length: 1)) == "`" {
                continue
            }
            var raw = ns.substring(with: match.range)
            var trailing = ""
            while let last = raw.last, ".,;:!?".contains(last) {
                trailing.insert(last, at: trailing.startIndex)
                raw.removeLast()
            }
            if isRecordingSourceURL(raw) {
                mutable.replaceCharacters(in: match.range, with: "[\(label)](\(raw))\(trailing)")
            }
        }
        return mutable as String
    }

    private static func replaceInlineMath(in text: String) -> String {
        guard text.contains("$") else { return text }
        var out = ""
        let chars = Array(text)
        var i = 0
        var inCode = false
        while i < chars.count {
            if chars[i] == "`" {
                inCode.toggle()
                out.append(chars[i])
                i += 1
                continue
            }
            if !inCode, chars[i] == "$", (i + 1 < chars.count && chars[i + 1] != "$"), (i == 0 || chars[i - 1] != "\\") {
                var j = i + 1
                while j < chars.count, chars[j] != "\n" {
                    if chars[j] == "$", chars[j - 1] != "\\" { break }
                    j += 1
                }
                if j < chars.count, chars[j] == "$", j > i + 1 {
                    let inner = String(chars[(i + 1)..<j])
                    if !inner.hasPrefix(" ") && !inner.hasSuffix(" ") {
                        out.append(formatLatex(inner))
                        i = j + 1
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func linkifyBareURLs(in attr: NSMutableAttributedString, linkColor: UIColor) -> NSAttributedString {
        guard let detector = linkDetector else { return attr }
        let full = NSRange(location: 0, length: attr.length)
        for match in detector.matches(in: attr.string, range: full) {
            guard let url = match.url, let scheme = url.scheme?.lowercased(), (scheme == "https" || scheme == "http") else { continue }
            if attr.attribute(.link, at: match.range.location, effectiveRange: nil) != nil { continue }
            attr.addAttributes([
                .link: url,
                .foregroundColor: linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ], range: match.range)
        }
        return attr
    }

    // MARK: - Lightweight LaTeX → Unicode Math

    static func formatLatex(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacements: [(String, String)] = [
            ("\\left", ""), ("\\right", ""), ("\\,", " "), ("\\;", " "), ("\\quad", "  "),
            ("\\times", "×"), ("\\cdot", "·"), ("\\div", "÷"), ("\\pm", "±"), ("\\mp", "∓"),
            ("\\leq", "≤"), ("\\le", "≤"), ("\\geq", "≥"), ("\\ge", "≥"), ("\\neq", "≠"), ("\\ne", "≠"),
            ("\\approx", "≈"), ("\\equiv", "≡"), ("\\sim", "∼"), ("\\infty", "∞"),
            ("\\sum", "∑"), ("\\prod", "∏"), ("\\int", "∫"), ("\\partial", "∂"), ("\\nabla", "∇"),
            ("\\rightarrow", "→"), ("\\to", "→"), ("\\leftarrow", "←"), ("\\Rightarrow", "⇒"), ("\\Leftrightarrow", "⇔"),
            ("\\in", "∈"), ("\\notin", "∉"), ("\\subseteq", "⊆"), ("\\subset", "⊂"), ("\\cup", "∪"), ("\\cap", "∩"),
            ("\\forall", "∀"), ("\\exists", "∃"), ("\\emptyset", "∅"), ("\\dots", "…"), ("\\cdots", "⋯"),
            ("\\alpha", "α"), ("\\beta", "β"), ("\\gamma", "γ"), ("\\delta", "δ"), ("\\epsilon", "ε"),
            ("\\theta", "θ"), ("\\lambda", "λ"), ("\\mu", "μ"), ("\\pi", "π"), ("\\sigma", "σ"),
            ("\\tau", "τ"), ("\\phi", "φ"), ("\\omega", "ω"), ("\\Delta", "Δ"), ("\\Sigma", "Σ"),
            ("\\Omega", "Ω"), ("\\Pi", "Π"), ("\\Lambda", "Λ")
        ]
        for (k, v) in replacements { s = s.replacingOccurrences(of: k, with: v) }
        // \frac{a}{b} -> (a)/(b)
        for _ in 0..<3 {
            let next = fracRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "($1)/($2)")
            if next == s { break }
            s = next
        }
        // \sqrt{x} -> √(x) and \text{x}/\mathrm{x}/\mathbf{x} -> x
        s = sqrtRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "√($1)")
        s = mathTextRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        // Simple superscripts ^2, ^n and subscripts _0.._9
        let supMap: [Character: Character] = ["0":"⁰","1":"¹","2":"²","3":"³","4":"⁴","5":"⁵","6":"⁶","7":"⁷","8":"⁸","9":"⁹","+":"⁺","-":"⁻","n":"ⁿ","i":"ⁱ"]
        let subMap: [Character: Character] = ["0":"₀","1":"₁","2":"₂","3":"₃","4":"₄","5":"₅","6":"₆","7":"₇","8":"₈","9":"₉","+":"₊","-":"₋","i":"ᵢ","j":"ⱼ","n":"ₙ"]
        s = mapScript(s, marker: "^", table: supMap)
        s = mapScript(s, marker: "_", table: subMap)
        return s
    }

    private static func mapScript(_ input: String, marker: Character, table: [Character: Character]) -> String {
        var out = ""
        let chars = Array(input)
        var i = 0
        while i < chars.count {
            if chars[i] == marker, i + 1 < chars.count {
                if chars[i + 1] == "{", let close = chars[(i + 2)...].firstIndex(of: "}") {
                    let inner = chars[(i + 2)..<close]
                    if !inner.isEmpty, inner.allSatisfy({ table[$0] != nil }) {
                        out.append(contentsOf: inner.compactMap { table[$0] })
                        i = close + 1
                        continue
                    }
                } else if let mapped = table[chars[i + 1]] {
                    out.append(mapped)
                    i += 2
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    // MARK: - Lightweight Code Syntax Highlighting

    static func highlightCode(_ code: String, dark: Bool, scale: CGFloat) -> NSAttributedString {
        let font = UIFont.monospacedSystemFont(ofSize: 13.5 * scale, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4 * scale
        let out = NSMutableAttributedString(string: code, attributes: [
            .font: font,
            .foregroundColor: NativeChatPalette.ink(dark: dark),
            .paragraphStyle: style
        ])
        let full = NSRange(location: 0, length: out.length)
        let kwColor = dark ? UIColor(red: 165 / 255, green: 130 / 255, blue: 1, alpha: 1) : UIColor(red: 117 / 255, green: 71 / 255, blue: 208 / 255, alpha: 1)
        let strColor = dark ? UIColor(red: 127 / 255, green: 220 / 255, blue: 161 / 255, alpha: 1) : UIColor(red: 0, green: 133 / 255, blue: 74 / 255, alpha: 1)
        let numColor = dark ? UIColor(red: 1, green: 148 / 255, blue: 100 / 255, alpha: 1) : UIColor(red: 193 / 255, green: 76 / 255, blue: 0, alpha: 1)
        let commentColor = NativeChatPalette.muted(dark: dark)

        let rules: [(NSRegularExpression, UIColor)] = [
            (codeKeywordRegex, kwColor),
            (codeNumberRegex, numColor),
            (codeStringRegex, strColor),
            (codeCommentRegex, commentColor)
        ]
        for (re, color) in rules {
            for m in re.matches(in: code, range: full) {
                out.addAttribute(.foregroundColor, value: color, range: m.range)
            }
        }
        return out
    }
}
#endif
