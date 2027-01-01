#if os(iOS)
import Foundation
import SwiftUI
import UIKit
import MoMoAgentClient
import MoMoContracts

private func L(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: AppLanguage.resourceBundle)
}

// MARK: - Dynamic Theme Colors (reuses MoMoPalette + adaptive UIKit colors)

enum NativeChatColors {
    private static func dynamic(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }
    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UIColor {
        UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
    }

    static let canvas = UIColor(MoMoPalette.canvas)
    static let ink = UIColor(MoMoPalette.ink)
    static let muted = UIColor(MoMoPalette.muted)
    static let line = UIColor(MoMoPalette.line)
    static let lineStrong = dynamic(light: UIColor(white: 28 / 255, alpha: 0.16), dark: UIColor(white: 245 / 255, alpha: 0.16))
    static let surface = UIColor(MoMoPalette.surface)
    static let elevated = UIColor(MoMoPalette.paper)
    static let stageFrame = dynamic(light: rgb(247, 247, 245), dark: rgb(23, 23, 26))
    static let failure = UIColor(MoMoPalette.failure)
    static let userBubbleBg = dynamic(light: UIColor(white: 28 / 255, alpha: 1), dark: rgb(46, 46, 51))
    static let userBubbleFg = dynamic(light: UIColor(white: 252 / 255, alpha: 1), dark: rgb(247, 247, 248))
    static let userBubbleRing = dynamic(light: UIColor(white: 1, alpha: 0.08), dark: UIColor(white: 1, alpha: 0.11))
    static let assistantBubbleBg = dynamic(light: rgb(242, 242, 240), dark: rgb(29, 29, 32))
    static let assistantBubbleRing = dynamic(light: UIColor(white: 28 / 255, alpha: 0.065), dark: UIColor(white: 1, alpha: 0.068))
    static let codeBg = dynamic(light: rgb(252, 252, 251), dark: UIColor(white: 19 / 255, alpha: 1))
    static let tapbackBg = dynamic(light: .white, dark: rgb(43, 43, 48))

    static func reactionTint(_ reaction: String) -> UIColor {
        switch reaction {
        case "heart": dynamic(light: rgb(201, 88, 88), dark: rgb(226, 120, 120))
        case "thumbs_down": dynamic(light: rgb(107, 107, 112), dark: rgb(161, 161, 168))
        case "spark": dynamic(light: rgb(182, 132, 54), dark: rgb(223, 176, 98))
        case "smile": dynamic(light: rgb(74, 124, 102), dark: rgb(116, 176, 148))
        default: ink
        }
    }
}

// MARK: - Flat Transcript Row Models

enum NativeBubblePosition: String, Equatable, Sendable { case single, first, middle, last }

enum NativeChatItem: Equatable, Sendable {
    case historyLoader(loading: Bool, error: String?)
    case timestamp(id: String, text: String, isFirst: Bool)
    case systemNotice(id: String, messageID: String, text: String)
    case userTurn(UserTurnRow)
    case assistantProcess(ProcessPartRow)
    case assistantBubble(AssistantBubbleRow)
    case assistantAttachment(AssistantAttachmentRow)
    case workRef(WorkRefRow)
    case choiceCard(ChoiceCardRow)
    case typing(TypingRow)

    var id: String {
        switch self {
        case .historyLoader: "__history_loader__"
        case .timestamp(let id, _, _), .systemNotice(let id, _, _): id
        case .userTurn(let r): r.id
        case .assistantProcess(let r): r.id
        case .assistantBubble(let r): r.id
        case .assistantAttachment(let r): r.id
        case .workRef(let r): r.id
        case .choiceCard(let r): r.id
        case .typing: "__typing__"
        }
    }

    var anchorID: String? {
        switch self {
        case .userTurn(let r): r.messageID
        case .assistantBubble(let r): "\(r.messageID):reply"
        case .systemNotice(_, let mid, _): mid
        default: nil
        }
    }

    var sourceMessageIDs: [String] {
        switch self {
        case .userTurn(let r): r.canonicalMessageID == r.messageID ? [r.messageID] : [r.messageID, r.canonicalMessageID]
        case .assistantBubble(let r): r.canonicalMessageID == r.messageID ? [r.messageID] : [r.messageID, r.canonicalMessageID]
        case .assistantAttachment(let r): r.messageIDs
        case .workRef(let r): [r.messageID]
        case .choiceCard(let r): [r.messageID]
        case .assistantProcess(let r): r.messageIDs
        case .systemNotice(_, let mid, _): [mid]
        default: []
        }
    }

    struct AttachmentItem: Equatable, Sendable {
        let block: ChatRenderSnapshot.Message.Block
        let attachmentID: UUID?
        let cardKind: String

        var id: String { block.id }
        var name: String { block.name ?? "" }
        var title: String { block.title?.isEmpty == false ? block.title! : name }
        var previewDataURL: String? { block.preview }
        var kind: String { block.kind ?? "file" }
        var mediaType: String { block.mediaType ?? "" }
        var format: String { block.format ?? "" }
        var size: String { block.size ?? "" }
        var excerpt: String? { block.excerpt }
        var duration: String? { block.duration }
        var aspectRatio: Double? { block.aspectRatio }
        var htmlPreview: ChatRenderSnapshot.Message.Block.HTMLPreview? { block.htmlPreview }
        var isGenerating: Bool { block.isGenerating == true }
        var uploadState: String? { block.uploadState }
        var uploadProgress: Double? { block.uploadProgress }
        var uploadError: String? { block.uploadError }
    }

    struct UserTurnRow: Equatable, Sendable {
        let id, messageID, canonicalMessageID, turnID, text: String
        let attachments: [AttachmentItem]
        let replyTo: ChatReplyReference?
        let delivery: String?
        let showReceipt: Bool
        let deliveryError, deliveryAction: String?
        let canReply: Bool
        var spinePosition: NativeBubblePosition = .single
        var continuesToNext = false
    }

    struct ProcessStep: Equatable, Sendable {
        let id: String
        let isReasoning: Bool
        let label, detail: String
        let failed, isActive: Bool
    }

    struct ActionCardModel: Equatable, Sendable {
        let actionID: UUID
        let kind, state, statusText, title: String
        let timeText, detailText: String?
    }

    struct ProcessPartRow: Equatable, Sendable {
        let id: String
        let messageIDs: [String]
        let summary: String
        let completed: Bool
        let steps: [ProcessStep]
        let actionCards: [ActionCardModel]
    }

    struct AssistantBubbleRow: Equatable, Sendable {
        let id, messageID, canonicalMessageID, markdown: String
        let streaming: Bool
        let reaction: String?
        let canFeedback, canRegenerate, canReply: Bool
        var spinePosition: NativeBubblePosition = .single
        var continuesToNext = false
    }

    struct AssistantAttachmentRow: Equatable, Sendable {
        let id: String
        let messageIDs: [String]
        let item: AttachmentItem
        var spinePosition: NativeBubblePosition = .single
        var continuesToNext = false
    }

    struct WorkRefRow: Equatable, Sendable {
        let id, messageID: String
        let workRef: ChatWorkReference
    }

    struct ChoiceCardRow: Equatable, Sendable {
        let id, messageID: String
        let cardIndex: Int
        let spec: NativeChoiceSpec
        let serverState: ChatChoiceState?
        let supportsFeedback: Bool
        var continuesToNext = false
    }

    struct TypingRow: Equatable, Sendable {
        let waiting: Bool
        let statusLabel: String?
        let isContextFailed: Bool
    }
}

// MARK: - Choice Card Specification (1:1 parity with chat-core.js)

struct NativeChoiceSpec: Equatable, Sendable {
    enum Mode: String, Equatable, Sendable { case choice, binary }
    struct Option: Equatable, Sendable { let id, label, detail, reply, disposition: String }

    let mode: Mode
    let kind, cardID, topic, title, detail: String
    let multi: Bool
    let options: [Option]
    let reply, submitLabel, dismissLabel, doneSubmitBadge, doneDismissBadge: String

    func cardKey(index: Int) -> String { cardID.isEmpty ? "card-\(max(0, index))" : cardID }

    func stateKey(messageID: String, index: Int) -> String {
        let msg = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? cardKey(index: index) : "\(msg):\(cardKey(index: index))"
    }

    func formatReply(selectedIndices: Set<Int>) -> String {
        if mode == .binary { return !reply.isEmpty ? reply : (!title.isEmpty ? title : submitLabel) }
        let picked = selectedIndices.sorted().compactMap { options.indices.contains($0) ? options[$0] : nil }
        guard !picked.isEmpty else { return "" }
        if picked.count == 1 { return picked[0].reply.isEmpty ? picked[0].label : picked[0].reply }
        return picked.enumerated()
            .map { "\($0.offset + 1). \($0.element.reply.isEmpty ? $0.element.label : $0.element.reply)" }
            .joined(separator: "\n")
    }

    func buildDecision(
        messageID: String, cardIndex: Int, disposition: String,
        selectedIndices: Set<Int> = [], reason: String = "", sendReply: Bool = true, updateReason: Bool = false
    ) -> ChatChoiceDecisionRequest {
        let norm = disposition == "proceed" ? "proceed" : (disposition == "defer" ? "defer" : "decline")
        let sorted = selectedIndices.sorted().filter { options.indices.contains($0) }
        let pickedSet = Set(sorted)
        let proceed = norm == "proceed"
        return ChatChoiceDecisionRequest(
            messageID: messageID, cardKey: cardKey(index: cardIndex), cardID: cardID,
            cardKind: kind, cardTopic: topic, cardTitle: title, disposition: norm,
            selectedOptionIDs: proceed ? (mode == .binary ? ["proceed"] : sorted.map { options[$0].id }) : [],
            selectedLabels: proceed ? (mode == .binary ? [submitLabel] : sorted.map { options[$0].label }) : [dismissLabel],
            unselectedLabels: mode == .binary ? [] : (proceed ? options.enumerated().filter { !pickedSet.contains($0.offset) }.map(\.element.label) : options.map(\.label)),
            replyText: proceed ? formatReply(selectedIndices: pickedSet) : "",
            reason: reason.trimmingCharacters(in: .whitespacesAndNewlines),
            sendReply: proceed && sendReply, updateReason: !proceed && updateReason
        )
    }

    static func parse(_ rawText: String) -> NativeChoiceSpec? {
        guard let data = rawText.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func str(_ dict: [String: Any], _ keys: String...) -> String {
            for k in keys {
                if let s = (dict[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
            }
            return ""
        }
        var options: [Option] = []
        for entry in (parsed["options"] as? [Any] ?? []) where options.count < 12 {
            if let label = (entry as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                options.append(.init(id: "opt-\(options.count)", label: label, detail: "", reply: label, disposition: ""))
            } else if let d = entry as? [String: Any] {
                let label = str(d, "label", "title", "text")
                guard !label.isEmpty else { continue }
                let oid = str(d, "id"), reply = str(d, "reply")
                options.append(.init(
                    id: oid.isEmpty ? "opt-\(options.count)" : oid, label: label,
                    detail: str(d, "detail", "subtitle", "meta"),
                    reply: reply.isEmpty ? label : reply, disposition: str(d, "disposition").lowercased()
                ))
            }
        }
        let rawKind = str(parsed, "kind").lowercased(), isBinary = rawKind == "decision"
        if !isBinary && options.isEmpty { return nil }
        let directReply = str(parsed, "reply")
        let binReply = directReply.isEmpty ? (options.first(where: { $0.disposition != "decline" })?.reply ?? "") : directReply
        if isBinary && binReply.isEmpty { return nil }
        let submit = str(parsed, "submit_label", "submitLabel"), dismiss = str(parsed, "dismiss_label", "dismissLabel")
        let resolvedDismiss = dismiss.isEmpty ? L(isBinary ? "不推进" : "先不用") : dismiss
        return NativeChoiceSpec(
            mode: isBinary ? .binary : .choice,
            kind: isBinary ? "decision" : (rawKind == "action_confirm" ? "action_confirm" : "choice"),
            cardID: str(parsed, "id", "card_id", "cardID"), topic: str(parsed, "topic", "card_topic"),
            title: str(parsed, "title", "question"), detail: str(parsed, "detail", "summary"),
            multi: !isBinary && (parsed["multi"] as? Bool) != false && (parsed["multi_select"] as? Bool) != false && (parsed["single"] as? Bool) != true,
            options: isBinary ? [] : options, reply: isBinary ? binReply : "",
            submitLabel: submit.isEmpty ? L(isBinary ? "推进" : "确认执行") : submit,
            dismissLabel: resolvedDismiss, doneSubmitBadge: L(isBinary ? "已推进" : "已确认"), doneDismissBadge: resolvedDismiss
        )
    }
}

// MARK: - Single-Pass Snapshot → Flat Items Builder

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
    private static let toolPrefixes = ["mcp_momo_pim_", "mcp_momo_context_", "mcp_momo_recordings_", "mcp_momo_computer_"]
    private static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoPlain = Date.ISO8601FormatStyle()

    static func baseToolName(_ name: String) -> String {
        for p in toolPrefixes where name.hasPrefix(p) { return String(name.dropFirst(p.count)) }
        return name
    }

    static func buildItems(from snapshot: ChatRenderSnapshot, hiddenMessageIDs: Set<String> = []) -> [NativeChatItem] {
        var items: [NativeChatItem] = []
        if snapshot.hasOlderMessages || snapshot.loadingOlderMessages || snapshot.olderMessagesError != nil {
            items.append(.historyLoader(loading: snapshot.loadingOlderMessages, error: snapshot.olderMessagesError))
        }
        let markers = snapshot.nativeTimestampMarkers(), receiptID = snapshot.deliveryReceiptMessageID
        let lastAssistantTurnID = snapshot.messages.last(where: { $0.role == "assistant" })?.turnID

        var firstContent = true
        var idx = 0
        while idx < snapshot.messages.count {
            let msg = snapshot.messages[idx]
            if let ts = markers[msg.id] {
                items.append(.timestamp(id: "ts:\(msg.id)", text: ts, isFirst: firstContent))
            }
            firstContent = false

            if msg.role == "system" {
                let text = msg.blocks.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n")
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    items.append(.systemNotice(id: "sys:\(msg.id)", messageID: msg.id, text: text))
                }
                idx += 1
                continue
            }

            if msg.role == "user" {
                let text = msg.blocks.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n\n")
                let atts = extractAttachments(from: [msg])
                if !text.isEmpty || !atts.isEmpty {
                    let canonical = msg.resolvedCanonicalMessageID
                    items.append(.userTurn(.init(
                        id: "user:\(msg.id)", messageID: msg.id, canonicalMessageID: canonical, turnID: msg.turnID,
                        text: text, attachments: atts, replyTo: msg.replyTo, delivery: msg.delivery,
                        showReceipt: receiptID == msg.id, deliveryError: msg.deliveryError, deliveryAction: msg.deliveryAction,
                        canReply: msg.canReply
                    )))
                }
                idx += 1
                continue
            }

            // Collect contiguous assistant messages sharing the same turnID
            var turnEnd = idx + 1
            while turnEnd < snapshot.messages.count,
                  snapshot.messages[turnEnd].role == "assistant",
                  snapshot.messages[turnEnd].turnID == msg.turnID {
                turnEnd += 1
            }
            let turnSlice = snapshot.messages[idx..<turnEnd]
            let lastState = turnSlice.last?.state ?? msg.state
            let turnBusy = snapshot.busy && msg.turnID == lastAssistantTurnID && lastState == "streaming"
            let turnCompleted = !turnBusy && lastState != "streaming"

            var procID: String?
            var procMids: [String] = []
            var procBlocks: [ChatRenderSnapshot.Message.Block] = []
            func flushProcess() {
                guard let pid = procID, !procBlocks.isEmpty else { return }
                let row = buildProcessRow(id: "proc:\(pid)", messageIDs: procMids, blocks: procBlocks, busy: turnBusy, completed: turnCompleted)
                if !row.steps.isEmpty || !row.actionCards.isEmpty { items.append(.assistantProcess(row)) }
                procID = nil; procMids = []; procBlocks = []
            }

            var seenAttachmentIDs: Set<String> = []
            for m in turnSlice {
                let canonicalID = m.resolvedCanonicalMessageID
                if hiddenMessageIDs.contains(m.id) || (!canonicalID.isEmpty && hiddenMessageIDs.contains(canonicalID)) {
                    flushProcess()
                    items.append(.systemNotice(id: "hidden:\(m.id)", messageID: m.id, text: L("已报告并隐藏此内容")))
                    continue
                }
                var textParts: [(id: String, text: String, streaming: Bool)] = []
                for (bi, blk) in m.blocks.enumerated() {
                    if blk.type == "text", let t = blk.text, !t.isEmpty {
                        let streaming = m.state == "streaming" && bi == m.blocks.count - 1
                        if let last = textParts.indices.last {
                            textParts[last].text += t; textParts[last].streaming = streaming
                        } else {
                            textParts.append((blk.id, t, streaming))
                        }
                    } else if blk.type != "attachment" {
                        flushTextParts(textParts, message: m, snapshot: snapshot, into: &items)
                        textParts = []
                        if procID == nil { procID = "\(blk.id):process" }
                        if !procMids.contains(m.id) { procMids.append(m.id) }
                        procBlocks.append(blk)
                    }
                }
                if !textParts.isEmpty {
                    flushProcess()
                    flushTextParts(textParts, message: m, snapshot: snapshot, into: &items)
                }
                // Emit attachments right after their owning segmented bubble so earlier file/HTML cards
                // never get hoisted below later bubbles or trailing momo-choices cards.
                let msgAttachments = extractAttachments(from: [m])
                if !msgAttachments.isEmpty {
                    flushProcess()
                    for att in msgAttachments where seenAttachmentIDs.insert(att.id).inserted {
                        items.append(.assistantAttachment(.init(id: "att:\(msg.turnID):\(att.id)", messageIDs: [m.id], item: att)))
                    }
                }
                if let ref = m.workRef, ref.isValid, m.state != "streaming" {
                    flushProcess()
                    items.append(.workRef(.init(id: "workref:\(m.id):\(ref.id)", messageID: m.id, workRef: ref)))
                }
            }
            flushProcess()
            idx = turnEnd
        }

        applyMuseSpineGrouping(&items)

        let waiting = snapshot.waitingForReply ?? (snapshot.busy && snapshot.messages.last?.role == "user")
        let reserve = !snapshot.stopped && snapshot.messages.last?.role == "user" && snapshot.messages.last?.delivery != "failed"
        let status = activityLabel(snapshot: snapshot, waiting: waiting)
        if waiting || reserve || status != nil {
            items.append(.typing(.init(waiting: waiting, statusLabel: waiting ? nil : status, isContextFailed: snapshot.contextState == "failed")))
        }
        return items
    }

    private static func flushTextParts(
        _ parts: [(id: String, text: String, streaming: Bool)],
        message m: ChatRenderSnapshot.Message,
        snapshot: ChatRenderSnapshot,
        into items: inout [NativeChatItem]
    ) {
        let canFeedback = snapshot.chatFeedbackSupported && !m.id.isEmpty && m.state == "complete"
            && !m.id.hasPrefix("outgoing-") && !m.id.hasPrefix("local-") && !m.id.hasSuffix(":streaming")
        let canRegen = snapshot.canRegenerate && !snapshot.busy && m.state != "streaming" && !m.id.isEmpty
        let reaction = ChatMessageReaction.normalize(snapshot.messageFeedback[m.id] ?? m.reaction)
        let canonical = m.resolvedCanonicalMessageID

        for part in parts {
            guard !part.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if !part.streaming, part.text.contains("momo-choices") {
                let (stripped, choices) = NativeChatMarkdown.extractChoiceCards(from: part.text)
                if !stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let allowReply = m.canReply && ChatReplyReference.hasReplyableExcerpt(stripped)
                    items.append(.assistantBubble(.init(
                        id: "asst:\(part.id)", messageID: m.id, canonicalMessageID: canonical, markdown: stripped, streaming: false,
                        reaction: reaction, canFeedback: canFeedback, canRegenerate: canRegen, canReply: allowReply
                    )))
                }
                for (ci, spec) in choices.enumerated() {
                    let key = spec.stateKey(messageID: m.id, index: ci)
                    let server = snapshot.choiceStates[key] ?? snapshot.choiceStates.values.first(where: { $0.messageID == m.id && $0.cardKey == spec.cardKey(index: ci) })
                    items.append(.choiceCard(.init(
                        id: "choice:\(m.id):\(spec.cardKey(index: ci)):\(ci)",
                        messageID: m.id, cardIndex: ci, spec: spec, serverState: server, supportsFeedback: snapshot.chatFeedbackSupported
                    )))
                }
            } else {
                let allowReply = m.canReply && !part.streaming && ChatReplyReference.hasReplyableExcerpt(part.text)
                items.append(.assistantBubble(.init(
                    id: "asst:\(part.id)", messageID: m.id, canonicalMessageID: canonical, markdown: part.text, streaming: part.streaming,
                    reaction: reaction, canFeedback: canFeedback, canRegenerate: canRegen, canReply: allowReply
                )))
            }
        }
    }

    private static func extractAttachments(from messages: [ChatRenderSnapshot.Message]) -> [NativeChatItem.AttachmentItem] {
        var result: [NativeChatItem.AttachmentItem] = []
        var seen: Set<UUID> = []
        for m in messages {
            for blk in m.blocks where blk.type == "attachment" {
                let uid = blk.attachmentID.flatMap(UUID.init(uuidString:))
                if let uid, !seen.insert(uid).inserted { continue }
                result.append(.init(block: blk, attachmentID: uid, cardKind: resolveCardKind(blk)))
            }
        }
        return result
    }

    private static func resolveCardKind(_ block: ChatRenderSnapshot.Message.Block) -> String {
        if block.isGenerating == true { return "generating" }
        if let explicit = block.cardKind?.lowercased(),
           ["image", "video", "html", "story", "markdown", "document", "recording"].contains(explicit) { return explicit }
        let kind = (block.kind ?? "").lowercased(), mime = (block.mediaType ?? "").lowercased()
        let fmt = (block.format ?? "").lowercased(), ext = ((block.name ?? "") as NSString).pathExtension.lowercased()
        if kind == "image" || mime.hasPrefix("image/") { return "image" }
        if mime.hasPrefix("video/") || ["mp4", "mov", "m4v", "webm"].contains(fmt) || ["mp4", "mov", "m4v", "webm"].contains(ext) { return "video" }
        if mime.contains("html") || ["html", "htm", "story"].contains(fmt) || ["html", "htm"].contains(ext) {
            return block.htmlPreview?.isStory == true ? "story" : "html"
        }
        if mime.contains("markdown") || ["md", "markdown"].contains(fmt) || ["md", "markdown"].contains(ext) { return "markdown" }
        return "document"
    }

    private static func applyMuseSpineGrouping(_ items: inout [NativeChatItem]) {
        var runStart: Int?
        var runIsUser: Bool?
        func flush(_ end: Int) {
            guard let start = runStart else { return }
            let count = end - start
            for i in start..<end {
                let pos: NativeBubblePosition = count == 1 ? .single : (i == start ? .first : (i == end - 1 ? .last : .middle))
                switch items[i] {
                case .userTurn(var r): r.spinePosition = pos; r.continuesToNext = i + 1 < end; items[i] = .userTurn(r)
                case .assistantBubble(var r): r.spinePosition = pos; r.continuesToNext = i + 1 < end; items[i] = .assistantBubble(r)
                case .assistantAttachment(var r): r.spinePosition = pos; r.continuesToNext = i + 1 < end; items[i] = .assistantAttachment(r)
                default: break
                }
            }
            runStart = nil; runIsUser = nil
        }
        for i in items.indices {
            switch items[i] {
            case .userTurn(let r):
                if !r.attachments.isEmpty || r.replyTo != nil || runIsUser != true { flush(i); runStart = i; runIsUser = true }
                if r.delivery == "failed" || r.showReceipt { flush(i + 1) }
            case .assistantBubble, .assistantAttachment:
                if runIsUser != false { flush(i); runStart = i; runIsUser = false }
            default:
                flush(i)
            }
        }
        flush(items.count)
        // Tighten the gap between an assistant bubble, attachment, or choice card and its trailing
        // work-ref disclosure so the disclosure stays visually grouped with MoMo's turn rather than
        // floating toward the next message.
        for i in items.indices where i + 1 < items.count {
            guard case .workRef = items[i + 1] else { continue }
            switch items[i] {
            case .assistantBubble(var r): r.continuesToNext = true; items[i] = .assistantBubble(r)
            case .assistantAttachment(var r): r.continuesToNext = true; items[i] = .assistantAttachment(r)
            case .choiceCard(var r): r.continuesToNext = true; items[i] = .choiceCard(r)
            default: break
            }
        }
    }

    private static func activityLabel(snapshot: ChatRenderSnapshot, waiting: Bool) -> String? {
        if snapshot.contextState == "compacting" { return L("正在整理上下文") }
        if snapshot.contextState == "failed" { return L("上下文整理失败") }
        guard !waiting, snapshot.busy, let last = snapshot.messages.last,
              last.role == "assistant", last.state == "streaming", let blk = last.blocks.last else { return nil }
        if blk.type == "reasoning" { return L("正在思考") }
        if blk.type == "tool", let t = blk.tool, t.state == "running" { return toolLabel(t.name, running: true) }
        return nil
    }

    private static func toolLabel(_ name: String, running: Bool) -> String {
        let base = baseToolName(name)
        let known: [String: (String.LocalizationValue, String.LocalizationValue)] = [
            "get_context_status": ("核对资料范围", "已核对资料范围"),
            "list_recordings": ("查找录音", "已查找录音"),
            "search_transcripts": ("搜索录音内容", "已搜索录音内容"),
            "read_transcript": ("读取录音原文", "已读取录音原文"),
            "memory": ("更新记忆", "已更新记忆")
        ]
        if let pair = known[base] { return L(running ? pair.0 : pair.1) }
        let readable = base.replacingOccurrences(of: "_", with: " ")
        return running ? "\(L("正在调用")) \(readable)" : readable
    }

    private static func buildProcessRow(
        id: String, messageIDs: [String], blocks: [ChatRenderSnapshot.Message.Block], busy: Bool, completed: Bool
    ) -> NativeChatItem.ProcessPartRow {
        var steps: [NativeChatItem.ProcessStep] = [], cards: [NativeChatItem.ActionCardModel] = []
        var toolCount = 0, hasReasoning = false
        for (i, blk) in blocks.enumerated() {
            let tailActive = busy && i == blocks.count - 1
            if blk.type == "reasoning" {
                hasReasoning = true
                steps.append(.init(
                    id: blk.id, isReasoning: true, label: L("思考过程"),
                    detail: blk.redacted == true ? L("推理过程已省略") : (blk.text ?? ""),
                    failed: false, isActive: tailActive
                ))
            } else if blk.type == "tool", let t = blk.tool {
                toolCount += 1
                let running = t.state == "running" && busy
                let baseLabel = toolLabel(t.name, running: running), preview = jsonPreview(t.input)
                steps.append(.init(
                    id: blk.id, isReasoning: false,
                    label: preview.isEmpty ? baseLabel : "\(baseLabel) · \(preview)",
                    detail: [toolOutcome(t.output, state: t.state), prettyJSON(t.input)].filter { !$0.isEmpty }.joined(separator: "\n"),
                    failed: t.state == "failed", isActive: running
                ))
                if let card = parseActionCard(t) { cards.append(card) }
            }
        }
        let summary: String = if busy {
            steps.last?.isReasoning == true ? L("正在思考") : (steps.last?.label ?? L("处理中"))
        } else if toolCount > 0 && hasReasoning { L("思考并调用了 \(toolCount) 个工具") }
        else if toolCount > 0 { L("已调用 \(toolCount) 个工具") }
        else { L("已思考") }
        return .init(id: id, messageIDs: messageIDs, summary: summary, completed: completed, steps: steps, actionCards: cards)
    }

    private static func jsonPreview(_ input: String) -> String {
        guard let d = input.data(using: .utf8), let dict = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return "" }
        for k in ["query", "title", "path", "text", "date", "action"] {
            if let s = (dict[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return String(s.prefix(80)) }
        }
        return ""
    }

    private static func toolOutcome(_ output: String?, state: String) -> String {
        if state == "failed" { return L("失败") }
        if state == "interrupted" { return L("已中断") }
        guard let output, !output.isEmpty else { return "" }
        if let d = output.data(using: .utf8), let dict = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let msg = dict["summary"] as? String ?? dict["message"] as? String ?? dict["error"] as? String { return String(msg.prefix(120)) }
        return String(output.prefix(120))
    }

    private static func prettyJSON(_ raw: String) -> String {
        guard let d = raw.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8) else { return raw }
        return str
    }

    private static func parseActionCard(_ tool: ChatRenderSnapshot.Message.Block.Tool) -> NativeChatItem.ActionCardModel? {
        let base = baseToolName(tool.name)
        guard systemWriteTools.contains(base), let data = tool.output?.data(using: .utf8),
              let receipt = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let actionID = (receipt["actionID"] as? String).flatMap(UUID.init(uuidString:)),
              let state = receipt["state"] as? String, validActionStates.contains(state) else { return nil }

        let resource = receipt["resource"] as? [String: Any] ?? [:], fields = resource["fields"] as? [String: Any] ?? [:]
        let kind = (resource["kind"] as? String) ?? (base.contains("alarm") ? "alarm" : (base.contains("reminder") ? "reminder" : (base.contains("note") ? "note" : "event")))
        let title = (fields["title"] as? String ?? resource["title"] as? String ?? receipt["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let okLabels: [String: String.LocalizationValue] = [
            "schedule_alarm": "已设定", "cancel_alarm": "已取消", "complete_reminder": "已完成",
            "reschedule_alarm": "已更新", "update_reminder": "已更新", "update_calendar_event": "已更新", "update_note": "已更新",
            "delete_reminder": "已删除", "delete_calendar_event": "已删除", "delete_note": "已删除"
        ]
        let errLabels: [String: String.LocalizationValue] = [
            "executing": "正在处理", "failed": "未完成", "needs_clarification": "需要补充信息",
            "needs_permission": "需要连接权限", "conflict": "系统内容已变化", "outcome_unknown": "结果待核对", "cancelled": "已取消"
        ]
        let statusText = state == "succeeded" ? L(okLabels[base] ?? "已添加") : L(errLabels[state] ?? "操作已确认")

        var timeText: String?, detailText: String?
        if kind == "note" {
            detailText = (fields["folder"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? L("备忘录")
        } else if kind == "alarm", let weekly = fields["weeklySchedule"] as? [String: Any] {
            if let h = weekly["hour"] as? Int, let m = weekly["minute"] as? Int { timeText = String(format: "%02d:%02d", h, m) }
            let names: [String.LocalizationValue] = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
            let days = ((weekly["weekdays"] as? [Int]) ?? []).sorted().compactMap { (1...7).contains($0) ? L(names[$0 - 1]) : nil }
            if !days.isEmpty { detailText = days.joined(separator: AppLanguage.current.listSeparator) }
        } else if let rawDate = (kind == "alarm" ? fields["fireAt"] : (kind == "reminder" ? (fields["dueAt"] ?? fields["dueDate"]) : fields["start"])) as? String {
            let dateOnly = rawDate.count == 10 && rawDate.contains("-")
            let isoStr = dateOnly ? "\(rawDate)T12:00:00Z" : rawDate
            if let parsed = (try? isoFractional.parse(isoStr)) ?? (try? isoPlain.parse(isoStr)) {
                let df = DateFormatter()
                df.locale = AppLanguage.current.locale
                df.setLocalizedDateFormatFromTemplate("MMMdEEE")
                detailText = df.string(from: parsed)
                if !dateOnly { df.dateFormat = "HH:mm"; timeText = df.string(from: parsed) }
            }
        }
        if let extra = receipt["message"] as? String, !extra.isEmpty, state != "succeeded" {
            detailText = detailText.map { "\($0) · \(extra)" } ?? extra
        }
        let fallbacks: [String: String.LocalizationValue] = ["alarm": "闹钟", "reminder": "待办", "note": "备忘录"]
        return .init(actionID: actionID, kind: kind, state: state, statusText: statusText,
                     title: title.isEmpty ? L(fallbacks[kind] ?? "日程") : title, timeText: timeText, detailText: detailText)
    }
}

// MARK: - Foundation-Powered Markdown, Math & Table Renderer

enum NativeChatBlock: Equatable {
    case richText(NSAttributedString)
    case codeBlock(language: String, code: String)
    case table(headers: [NSAttributedString], rows: [[NSAttributedString]])
    case mathBlock(String)
    case choiceCard(spec: NativeChoiceSpec, cardIndex: Int)
}

enum NativeChatMarkdown {
    private final class CacheBox: NSObject { let blocks: [NativeChatBlock]; init(_ b: [NativeChatBlock]) { blocks = b } }
    private nonisolated(unsafe) static let cache: NSCache<NSString, CacheBox> = { let c = NSCache<NSString, CacheBox>(); c.countLimit = 512; return c }()
    private static let memoryRootNotes: Set<String> = ["BRIEFING.MD", "MEMORY.MD", "USER.MD", "MIND.MD", "PROACTIVE_PREFERENCES.MD", "LEARNINGS.MD"]
    private static let sourceURLRe = try! NSRegularExpression(pattern: #"^momoagent://source/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\?(?:version=[1-9][0-9]*&generation=(?:0|[1-9][0-9]*)|generation=(?:0|[1-9][0-9]*)&version=[1-9][0-9]*)$"#, options: .caseInsensitive)
    private static let bareSourceRe = try! NSRegularExpression(pattern: #"momoagent://source/[^\s<>"'`，。；！？、（）【】\[\]()]+"#, options: .caseInsensitive)
    private static let tableSepRe = try! NSRegularExpression(pattern: #"^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$"#)
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let fracRe = try! NSRegularExpression(pattern: #"\\frac\{([^{}]+)\}\{([^{}]+)\}"#)
    private static let sqrtRe = try! NSRegularExpression(pattern: #"\\sqrt\{([^{}]+)\}"#)
    private static let mathTextRe = try! NSRegularExpression(pattern: #"\\(?:text|mathrm|mathbf|mathit|operatorname)\{([^{}]+)\}"#)

    static func isRecordingSourceURL(_ v: String) -> Bool { sourceURLRe.firstMatch(in: v, range: NSRange(v.startIndex..., in: v)) != nil }
    static func isMemoryNotePath(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.hasPrefix("/"), !t.contains("\\"), !t.contains("..") else { return false }
        if memoryRootNotes.contains(t.uppercased()) { return true }
        guard t.lowercased().hasSuffix(".md") else { return false }
        let segs = t.split(separator: "/")
        return segs.count >= 2 && segs.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func extractChoiceCards(from markdown: String) -> (stripped: String, choices: [NativeChoiceSpec]) {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var kept: [String] = [], choices: [NativeChoiceSpec] = [], i = 0
        while i < lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if let fence = leadingFence(t), t.dropFirst(fence.count).trimmingCharacters(in: .whitespaces).lowercased() == "momo-choices" {
                var j = i + 1, body: [String] = [], closed = false
                while j < lines.count {
                    let c = lines[j].trimmingCharacters(in: .whitespaces)
                    if c.hasPrefix(fence), c.allSatisfy({ $0 == fence.first }) { closed = true; j += 1; break }
                    body.append(lines[j]); j += 1
                }
                if closed, let spec = NativeChoiceSpec.parse(body.joined(separator: "\n")) { choices.append(spec); i = j; continue }
            }
            kept.append(lines[i]); i += 1
        }
        return (kept.joined(separator: "\n"), choices)
    }

    static func blocks(for markdown: String, streaming: Bool, dark: Bool = false, scale: CGFloat) -> [NativeChatBlock] {
        var h = Hasher(); h.combine(markdown); h.combine(streaming); h.combine(Int((scale * 100).rounded()))
        let key = "\(markdown.utf8.count):\(h.finalize())" as NSString
        if !streaming, let hit = cache.object(forKey: key) { return hit.blocks }
        let parsed = parse(markdown: markdown, streaming: streaming, scale: scale)
        if !streaming { cache.setObject(CacheBox(parsed), forKey: key) }
        return parsed
    }

    static func userAttributedText(_ text: String, scale: CGFloat) -> NSAttributedString {
        let size = 16 * scale
        let attr = NSMutableAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: size), .foregroundColor: NativeChatColors.userBubbleFg,
            .paragraphStyle: pStyle(line: max(2, size * 0.28))
        ])
        return linkifyBareURLs(in: attr, linkColor: NativeChatColors.userBubbleFg)
    }

    private static func parse(markdown: String, streaming: Bool, scale: CGFloat) -> [NativeChatBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var out: [NativeChatBlock] = [], prose: [String] = [], choiceIdx = 0, i = 0
        let base = 16 * scale
        func flushProse() {
            let chunk = prose.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            prose.removeAll()
            if !chunk.isEmpty { out.append(.richText(renderMarkdownChunk(chunk, baseSize: base))) }
        }
        while i < lines.count {
            let line = lines[i], t = line.trimmingCharacters(in: .whitespaces)
            if let fence = leadingFence(t) {
                let lang = t.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                var body: [String] = [], j = i + 1, closed = false
                while j < lines.count {
                    let c = lines[j].trimmingCharacters(in: .whitespaces)
                    if c.hasPrefix(fence), c.allSatisfy({ $0 == fence.first }) { closed = true; j += 1; break }
                    body.append(lines[j]); j += 1
                }
                if !closed && streaming {
                    flushProse()
                    out.append(.richText(NSAttributedString(string: lines[i...].joined(separator: "\n"), attributes: [
                        .font: UIFont.systemFont(ofSize: base), .foregroundColor: NativeChatColors.ink, .paragraphStyle: pStyle(line: base * 0.28)
                    ])))
                    break
                }
                flushProse()
                let code = body.joined(separator: "\n")
                if lang.lowercased() == "momo-choices", let spec = NativeChoiceSpec.parse(code) {
                    out.append(.choiceCard(spec: spec, cardIndex: choiceIdx)); choiceIdx += 1
                } else { out.append(.codeBlock(language: lang.isEmpty ? "text" : lang, code: code)) }
                i = j; continue
            }
            if t.hasPrefix("$$") {
                if t.count > 4, t.hasSuffix("$$") { flushProse(); out.append(.mathBlock(formatLatex(String(t.dropFirst(2).dropLast(2))))); i += 1; continue }
                var mLines = t.count > 2 ? [String(t.dropFirst(2))] : [], j = i + 1, closed = false
                while j < lines.count {
                    let cur = lines[j].trimmingCharacters(in: .whitespaces)
                    if cur.hasSuffix("$$") { let b = String(cur.dropLast(2)); if !b.isEmpty { mLines.append(b) }; closed = true; j += 1; break }
                    mLines.append(lines[j]); j += 1
                }
                if closed { flushProse(); out.append(.mathBlock(formatLatex(mLines.joined(separator: "\n")))); i = j; continue }
            }
            if i + 1 < lines.count, line.contains("|"), tableSepRe.firstMatch(in: lines[i + 1], range: NSRange(lines[i + 1].startIndex..., in: lines[i + 1])) != nil {
                let hdrs = splitTableRow(line); var rows: [[String]] = [], j = i + 2
                while j < lines.count, lines[j].contains("|"), !lines[j].trimmingCharacters(in: .whitespaces).isEmpty { rows.append(splitTableRow(lines[j])); j += 1 }
                flushProse(); let tf = 14 * scale
                out.append(.table(
                    headers: hdrs.map { renderInline($0, fontSize: tf * 0.9, weight: .semibold, color: NativeChatColors.muted) },
                    rows: rows.map { r in (0..<hdrs.count).map { renderInline($0 < r.count ? r[$0] : "", fontSize: tf, weight: .regular, color: NativeChatColors.ink) } }
                ))
                i = j; continue
            }
            prose.append(line); i += 1
        }
        flushProse()
        return out
    }

    private static func renderMarkdownChunk(_ raw: String, baseSize: CGFloat) -> NSAttributedString {
        let prepared = replaceInlineMath(in: replaceBareSourceURLs(in: raw, label: L("查看录音")))
        guard let doc = try? AttributedString(markdown: prepared, options: .init(interpretedSyntax: .full)) else {
            return renderInline(raw, fontSize: baseSize, weight: .regular, color: NativeChatColors.ink)
        }
        let result = NSMutableAttributedString(); var seenListItems: Set<Int> = []
        let runs = Array(doc.runs[\.presentationIntent])
        for (idx, (intent, range)) in runs.enumerated() {
            var heading: Int?, listDepth = 0, ordered = false, foundList = false, quote = false, isHR = false
            var listItem: PresentationIntent.IntentType?
            for c in (intent?.components ?? []) {
                switch c.kind {
                case .header(let l): heading = l
                case .listItem: if listItem == nil { listItem = c }
                case .orderedList, .unorderedList: listDepth += 1; if !foundList { ordered = c.kind == .orderedList; foundList = true }
                case .blockQuote: quote = true
                case .thematicBreak: isHR = true
                default: break
                }
            }
            if idx > 0 { result.append(NSAttributedString(string: "\n")) }
            let isLast = idx == runs.count - 1
            if isHR {
                result.append(NSAttributedString(string: "──────────", attributes: [.font: UIFont.systemFont(ofSize: baseSize * 0.75), .foregroundColor: NativeChatColors.lineStrong, .paragraphStyle: pStyle(line: 0, after: isLast ? 0 : 8, before: 6)]))
                continue
            }
            let mult: CGFloat = switch heading { case 1: 1.22; case 2: 1.11; case 3: 1.04; case .some: 0.98; case nil: 1.0 }
            let left = quote ? 12 : (listDepth > 0 ? CGFloat(min(3, listDepth - 1)) * 14 + 4 : 0)
            let st = pStyle(line: baseSize * (heading != nil ? 0.2 : 0.28), after: isLast ? 0 : (heading != nil ? 5 : (listDepth > 0 ? 4 : 8)), before: (heading != nil && idx > 0) ? 12 : 0, indent: left, head: listDepth > 0 ? left + 18 : left)
            if quote {
                result.append(NSAttributedString(string: "▎ ", attributes: [.font: UIFont.systemFont(ofSize: baseSize, weight: .semibold), .foregroundColor: NativeChatColors.lineStrong, .paragraphStyle: st]))
            } else if let item = listItem, seenListItems.insert(item.identity).inserted, case .listItem(let ord) = item.kind {
                result.append(NSAttributedString(string: ordered ? "\(ord). " : "• ", attributes: [.font: UIFont.systemFont(ofSize: baseSize, weight: .medium), .foregroundColor: NativeChatColors.muted, .paragraphStyle: st]))
            }
            result.append(styleAttributed(NSMutableAttributedString(attributedString: NSAttributedString(AttributedString(doc[range]))), fontSize: baseSize * mult, weight: heading != nil ? .semibold : .regular, color: quote ? NativeChatColors.muted : NativeChatColors.ink, paragraphStyle: st))
        }
        return result
    }

    private static func renderInline(_ raw: String, fontSize: CGFloat, weight: UIFont.Weight, color: UIColor) -> NSAttributedString {
        let prepared = replaceInlineMath(in: replaceBareSourceURLs(in: raw, label: L("查看录音")))
        let parsed = (try? AttributedString(markdown: prepared, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))).map { NSMutableAttributedString(attributedString: NSAttributedString($0)) } ?? NSMutableAttributedString(string: prepared)
        return styleAttributed(parsed, fontSize: fontSize, weight: weight, color: color, paragraphStyle: nil)
    }

    private static func styleAttributed(_ out: NSMutableAttributedString, fontSize: CGFloat, weight: UIFont.Weight, color: UIColor, paragraphStyle: NSParagraphStyle?) -> NSAttributedString {
        let baseFont = UIFont.systemFont(ofSize: fontSize, weight: weight), codeFont = UIFont.monospacedSystemFont(ofSize: fontSize * 0.86, weight: .regular)
        var memNotes: [(NSRange, String)] = []
        out.enumerateAttributes(in: NSRange(location: 0, length: out.length), options: []) { attrs, range, _ in
            var f = baseFont, isCode = false
            if let existing = attrs[.font] as? UIFont {
                let traits = existing.fontDescriptor.symbolicTraits
                if traits.contains(.traitMonoSpace) { isCode = true; f = codeFont }
                else {
                    var c: UIFontDescriptor.SymbolicTraits = []
                    if traits.contains(.traitBold) || weight == .semibold || weight == .bold { c.insert(.traitBold) }
                    if traits.contains(.traitItalic) { c.insert(.traitItalic) }
                    if !c.isEmpty, let desc = baseFont.fontDescriptor.withSymbolicTraits(c) { f = UIFont(descriptor: desc, size: fontSize) }
                }
            }
            out.addAttributes([.font: f, .foregroundColor: color], range: range)
            if let paragraphStyle { out.addAttribute(.paragraphStyle, value: paragraphStyle, range: range) }
            if isCode {
                let slice = (out.string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
                if attrs[.link] == nil, isMemoryNotePath(slice) { memNotes.append((range, slice)) }
                else { out.addAttribute(.backgroundColor, value: NativeChatColors.surface, range: range) }
            }
            if let linkVal = attrs[.link] {
                let s = (linkVal as? URL)?.absoluteString ?? (linkVal as? String) ?? "", lower = s.lowercased()
                let ok = lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("momoagent://source/") || lower.hasPrefix("momoagent://memory/")
                if ok, let url = URL(string: s) { out.addAttributes([.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: NativeChatColors.lineStrong], range: range) }
                else { out.removeAttribute(.link, range: range) }
            }
        }
        for (range, path) in memNotes.reversed() {
            let enc = path.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
            if let url = URL(string: "momoagent://memory/\(enc)") {
                var a: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: fontSize * 0.88, weight: .medium), .foregroundColor: color, .backgroundColor: NativeChatColors.surface, .link: url]
                if let paragraphStyle { a[.paragraphStyle] = paragraphStyle }
                out.replaceCharacters(in: range, with: NSAttributedString(string: " 📔 \(path) ", attributes: a))
            }
        }
        out.enumerateAttribute(.link, in: NSRange(location: 0, length: out.length), options: .reverse) { val, range, _ in
            guard let url = val as? URL, isRecordingSourceURL(url.absoluteString),
                  (out.string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines) == url.absoluteString else { return }
            out.replaceCharacters(in: range, with: NSAttributedString(string: L("查看录音"), attributes: out.attributes(at: range.location, effectiveRange: nil)))
        }
        return linkifyBareURLs(in: out, linkColor: color)
    }

    private static func pStyle(line: CGFloat, after: CGFloat = 0, before: CGFloat = 0, indent: CGFloat = 0, head: CGFloat = 0) -> NSMutableParagraphStyle {
        let s = NSMutableParagraphStyle()
        s.lineSpacing = line; s.paragraphSpacing = after; s.paragraphSpacingBefore = before
        s.firstLineHeadIndent = indent; s.headIndent = head > 0 ? head : indent
        return s
    }

    private static func leadingFence(_ s: String) -> String? {
        for ch in [Character("`"), "~"] where s.hasPrefix(String(repeating: ch, count: 3)) { return String(repeating: ch, count: s.prefix(while: { $0 == ch }).count) }
        return nil
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }; if s.hasSuffix("|") { s.removeLast() }
        return s.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func replaceBareSourceURLs(in text: String, label: String) -> String {
        let ns = text as NSString, matches = bareSourceRe.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let m = NSMutableString(string: text)
        for hit in matches.reversed() {
            if hit.range.location >= 2, ns.substring(with: NSRange(location: hit.range.location - 2, length: 2)) == "](" { continue }
            if hit.range.location >= 1, ns.substring(with: NSRange(location: hit.range.location - 1, length: 1)) == "`" { continue }
            var raw = ns.substring(with: hit.range), tail = ""
            while let last = raw.last, ".,;:!?".contains(last) { tail.insert(last, at: tail.startIndex); raw.removeLast() }
            if isRecordingSourceURL(raw) { m.replaceCharacters(in: hit.range, with: "[\(label)](\(raw))\(tail)") }
        }
        return m as String
    }

    private static func replaceInlineMath(in text: String) -> String {
        guard text.contains("$") else { return text }
        let chars = Array(text); var out = "", i = 0, inCode = false
        while i < chars.count {
            if chars[i] == "`" { inCode.toggle(); out.append("`"); i += 1; continue }
            if !inCode, chars[i] == "$", i + 1 < chars.count, chars[i + 1] != "$", i == 0 || chars[i - 1] != "\\" {
                var j = i + 1
                while j < chars.count, chars[j] != "\n", !(chars[j] == "$" && chars[j - 1] != "\\") { j += 1 }
                if j < chars.count, chars[j] == "$", j > i + 1 {
                    let inner = String(chars[(i + 1)..<j])
                    if !inner.hasPrefix(" ") && !inner.hasSuffix(" ") { out.append(formatLatex(inner)); i = j + 1; continue }
                }
            }
            out.append(chars[i]); i += 1
        }
        return out
    }

    private static func linkifyBareURLs(in attr: NSMutableAttributedString, linkColor: UIColor) -> NSAttributedString {
        guard let detector = linkDetector else { return attr }
        for m in detector.matches(in: attr.string, range: NSRange(location: 0, length: attr.length)) {
            guard let url = m.url, let sc = url.scheme?.lowercased(), sc == "https" || sc == "http",
                  attr.attribute(.link, at: m.range.location, effectiveRange: nil) == nil else { continue }
            attr.addAttributes([.link: url, .foregroundColor: linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue], range: m.range)
        }
        return attr
    }

    static func formatLatex(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for (k, v) in [
            ("\\left", ""), ("\\right", ""), ("\\,", " "), ("\\;", " "), ("\\quad", "  "),
            ("\\times", "×"), ("\\cdot", "·"), ("\\div", "÷"), ("\\pm", "±"), ("\\leq", "≤"), ("\\le", "≤"),
            ("\\geq", "≥"), ("\\ge", "≥"), ("\\neq", "≠"), ("\\ne", "≠"), ("\\approx", "≈"), ("\\infty", "∞"),
            ("\\sum", "∑"), ("\\prod", "∏"), ("\\int", "∫"), ("\\partial", "∂"), ("\\rightarrow", "→"), ("\\to", "→"),
            ("\\leftarrow", "←"), ("\\Rightarrow", "⇒"), ("\\Leftrightarrow", "⇔"), ("\\in", "∈"), ("\\subseteq", "⊆"),
            ("\\subset", "⊂"), ("\\cup", "∪"), ("\\cap", "∩"), ("\\forall", "∀"), ("\\exists", "∃"), ("\\dots", "…"),
            ("\\alpha", "α"), ("\\beta", "β"), ("\\gamma", "γ"), ("\\delta", "δ"), ("\\theta", "θ"), ("\\lambda", "λ"),
            ("\\mu", "μ"), ("\\pi", "π"), ("\\sigma", "σ"), ("\\omega", "ω"), ("\\Delta", "Δ"), ("\\Sigma", "Σ"), ("\\Omega", "Ω")
        ] { s = s.replacingOccurrences(of: k, with: v) }
        s = fracRe.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "($1)/($2)")
        s = sqrtRe.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "√($1)")
        s = mathTextRe.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        let sup: [Character: Character] = ["0":"⁰","1":"¹","2":"²","3":"³","4":"⁴","5":"⁵","6":"⁶","7":"⁷","8":"⁸","9":"⁹","+":"⁺","-":"⁻","n":"ⁿ","i":"ⁱ"]
        let sub: [Character: Character] = ["0":"₀","1":"₁","2":"₂","3":"₃","4":"₄","5":"₅","6":"₆","7":"₇","8":"₈","9":"₉","+":"₊","-":"₋","i":"ᵢ","j":"ⱼ","n":"ₙ"]
        func mapScript(_ input: String, _ marker: Character, _ t: [Character: Character]) -> String {
            let c = Array(input); var out = "", i = 0
            while i < c.count {
                if c[i] == marker, i + 1 < c.count {
                    if c[i + 1] == "{", let close = c[(i + 2)...].firstIndex(of: "}") {
                        let inner = c[(i + 2)..<close]
                        if !inner.isEmpty, inner.allSatisfy({ t[$0] != nil }) { out.append(contentsOf: inner.compactMap { t[$0] }); i = close + 1; continue }
                    } else if let m = t[c[i + 1]] { out.append(m); i += 2; continue }
                }
                out.append(c[i]); i += 1
            }
            return out
        }
        return mapScript(mapScript(s, "^", sup), "_", sub)
    }
}
#endif
