import Foundation

private extension KeyedDecodingContainer {
    func opt<T: Decodable>(_ key: Key, _ fallback: T) throws -> T { try decodeIfPresent(T.self, forKey: key) ?? fallback }
}

public enum ConversationDomainResource: String, CaseIterable, Sendable {
    case illustrations, memories, scheduledTasks = "scheduled_tasks", space, summaries, today, transcripts, voiceprints, chatFeedback = "chat_feedback", works
}

public struct SharedConversation: Codable, Sendable, Equatable {
    public let conversationID: String, sessionID: String, assistantID: UUID, instanceID: UUID
    public var readThrough: Int? = nil
    public let capabilities: Capabilities
    public struct Capabilities: Codable, Sendable, Equatable {
        public let sharedConversation: Bool, serverOwnedCompletion: Bool, durableSteering: Bool, independentChatWhileWaiting: Bool, systemPush: Bool
        public var messageIdempotency: AgentCapabilities.Features.Idempotency? = nil
        public var messageStreaming: Bool? = nil, conversationEvents: Bool? = nil, domainEvents: Bool? = nil
        public var recordingReferences: Bool? = nil, binaryAttachmentUpload: Bool? = nil, resumableAttachmentUpload: Bool? = nil
        public var chatFeedback: Bool? = nil, snapshotDelta: Bool? = nil, messageReplies: Bool? = nil
        enum CodingKeys: String, CodingKey {
            case sharedConversation = "shared_conversation", serverOwnedCompletion = "server_owned_completion"
            case durableSteering = "durable_steering", independentChatWhileWaiting = "independent_chat_while_waiting"
            case systemPush = "system_push", messageIdempotency = "message_idempotency", messageStreaming = "message_streaming"
            case conversationEvents = "conversation_events", domainEvents = "domain_events", recordingReferences = "recording_references"
            case binaryAttachmentUpload = "binary_attachment_upload", resumableAttachmentUpload = "resumable_attachment_upload"
            case chatFeedback = "chat_feedback", snapshotDelta = "snapshot_delta", messageReplies = "message_replies"
        }
    }
    enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id", sessionID = "session_id", assistantID = "assistant_id", instanceID = "instance_id", readThrough = "read_through", capabilities
    }
}

public struct ChatReplyReference: Codable, Sendable, Equatable {
    public enum Role: String, Codable, Sendable, Equatable {
        case user, assistant
        public init(rawRole: String) { self = rawRole == "user" ? .user : .assistant }
    }
    private static let markdownLinkRegex = try? NSRegularExpression(pattern: #"\[([^\[\]\n]+)\]\((?:https?://|momoagent://)[^)\s]+\)"#)
    private static let sourceURLRegex = try? NSRegularExpression(pattern: #"momoagent://source/[^\s<>"'`，。；！？、（）【】\[\]()]+"#, options: .caseInsensitive)

    public let messageID: String, role: Role, excerpt: String
    enum CodingKeys: String, CodingKey { case messageID = "message_id", role, excerpt }

    public init(messageID: String, role: Role, excerpt: String) {
        self.messageID = Self.canonicalMessageID(messageID); self.role = role; self.excerpt = Self.compactExcerpt(excerpt)
    }
    public init(messageID: String, role: String, excerpt: String) { self.init(messageID: messageID, role: Role(rawRole: role), excerpt: excerpt) }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        messageID = Self.canonicalMessageID(try c.decode(String.self, forKey: .messageID))
        role = Role(rawRole: try c.opt(.role, "assistant"))
        let raw = try c.opt(.excerpt, "")
        let cleanFast = raw.count <= 200 && !["momo-choices", "momo\\-choices", "](", "momoagent://", "\n", "\r"].contains(where: raw.contains)
        excerpt = cleanFast ? raw.trimmingCharacters(in: .whitespaces) : Self.compactExcerpt(raw)
    }

    public var isValid: Bool { !messageID.isEmpty && messageID.utf8.count <= 256 && !messageID.contains { $0.isNewline || $0 == "\0" } && !excerpt.isEmpty }
    public static func hasReplyableExcerpt(_ raw: String) -> Bool { !compactExcerpt(raw, maxCharacters: 32).isEmpty }

    public static func canonicalMessageID(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasSuffix(":user"), let u = UUID(uuidString: String(t.dropLast(5))) { return "user-" + u.uuidString.lowercased() }
        return t
    }

    public static func matchesMessageID(_ candidate: String, target: String) -> Bool {
        !candidate.isEmpty && !target.isEmpty && (candidate == target || canonicalMessageID(candidate) == canonicalMessageID(target))
    }

    private static func stripContainerPrefixes(_ line: String) -> String {
        var r = line[...]
        while true {
            r = r.drop { $0 == " " || $0 == "\t" }
            if r.first == ">" { r = r.dropFirst(); if r.first == " " || r.first == "\t" { r = r.dropFirst() }; continue }
            if let f = r.first, f == "-" || f == "*" || f == "+", let n = r.dropFirst().first, n == " " || n == "\t" { r = r.dropFirst(2); continue }
            let d = r.prefix { $0.isASCII && $0.isNumber }
            if !d.isEmpty && d.count <= 9 {
                let after = r.dropFirst(d.count)
                if let sep = after.first, sep == "." || sep == ")", let sp = after.dropFirst().first, sp == " " || sp == "\t" {
                    r = after.dropFirst(2); continue
                }
            }
            break
        }
        return String(r)
    }

    private static func decodeFenceLanguage(_ info: Substring) -> String {
        guard let tok = info.trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace).first else { return "" }
        var out = ""; var esc = false
        for ch in tok { if esc { out.append(ch); esc = false } else if ch == "\\" { esc = true } else { out.append(ch) } }
        if esc { out.append("\\") }
        return out.lowercased()
    }

    private static func momoChoicesFence(_ line: String) -> (Character, Int)? {
        let tr = stripContainerPrefixes(line).trimmingCharacters(in: .whitespaces)
        guard tr.hasPrefix("```") || tr.hasPrefix("~~~"), let fc = tr.first else { return nil }
        let fl = tr.prefix { $0 == fc }.count
        let lang = decodeFenceLanguage(tr.dropFirst(fl))
        return (lang == "momo-choices" || lang == "language-momo-choices") ? (fc, fl) : nil
    }

    public static func containsMomoChoicesBlock(_ raw: String) -> Bool {
        guard raw.contains("momo") && raw.contains("choices") else { return false }
        return raw.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .contains { momoChoicesFence(String($0)) != nil }
    }

    public static func stripMomoChoicesBlocks(_ raw: String) -> String {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        guard text.lowercased().contains("momo") && text.lowercased().contains("choices") else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var kept: [String] = [], i = 0
        while i < lines.count {
            if let (fc, fl) = momoChoicesFence(lines[i]) {
                i += 1
                while i < lines.count {
                    let end = stripContainerPrefixes(lines[i]).trimmingCharacters(in: .whitespaces); i += 1
                    if end.count >= fl, end.allSatisfy({ $0 == fc }) { break }
                }
                continue
            }
            kept.append(lines[i]); i += 1
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func compactExcerpt(_ raw: String, maxCharacters: Int = 200) -> String {
        var text = stripMomoChoicesBlocks(raw)
        if let re = markdownLinkRegex, text.contains("](") { text = re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "$1") }
        if let re = sourceURLRegex, text.range(of: "momoagent://source/", options: .caseInsensitive) != nil {
            text = re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
        }
        let compact = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return compact.count > maxCharacters ? String(compact.prefix(max(1, maxCharacters - 1))).trimmingCharacters(in: .whitespaces) + "…" : compact
    }
}

public struct ChatWorkReference: Codable, Sendable, Equatable {
    public let id: String
    public let ticketID: String
    public let title: String
    public let status: String
    public let stepCount: Int
    public let durationSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case ticketID = "ticket_id"
        case title
        case status
        case stepCount = "step_count"
        case durationSeconds = "duration_s"
    }

    public init(
        id: String,
        ticketID: String = "",
        title: String,
        status: String = "completed",
        stepCount: Int = 0,
        durationSeconds: Int? = nil
    ) {
        self.id = id
        self.ticketID = ticketID
        self.title = title
        self.status = status
        self.stepCount = stepCount
        self.durationSeconds = durationSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ticketID = try c.opt(.ticketID, "")
        title = try c.opt(.title, "")
        status = try c.opt(.status, "completed")
        stepCount = try c.opt(.stepCount, 0)
        durationSeconds = try c.decodeIfPresent(Int.self, forKey: .durationSeconds)
    }

    public var isValid: Bool {
        !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct ConversationMessage: Codable, Sendable, Equatable, Identifiable {
    public let id: String, seq: Int, role: String, content: String, createdAt: Double, operationID: UUID?, runID: String?
    public var sourceKey: String? = nil
    public var notificationKind: String? = nil
    public var sourceSession: String? = nil, deliveryState: String? = nil, attachments: [AgentAttachment]? = nil, replyTo: ChatReplyReference? = nil, workRef: ChatWorkReference? = nil
    enum CodingKeys: String, CodingKey {
        case id, seq, role, content, createdAt = "created_at", operationID = "operation_id", runID = "run_id"
        case sourceSession = "source_session", sourceKey = "source_key", notificationKind = "notification_kind", deliveryState = "delivery_state", attachments, replyTo = "reply_to", workRef = "work_ref"
    }
    public init(
        id: String,
        seq: Int,
        role: String,
        content: String,
        createdAt: Double,
        operationID: UUID?,
        runID: String?,
        sourceKey: String? = nil,
        notificationKind: String? = nil,
        sourceSession: String? = nil,
        deliveryState: String? = nil,
        attachments: [AgentAttachment]? = nil,
        replyTo: ChatReplyReference? = nil,
        workRef: ChatWorkReference? = nil
    ) {
        self.id = id; self.seq = seq; self.role = role; self.content = content; self.createdAt = createdAt
        self.operationID = operationID; self.runID = runID; self.sourceKey = sourceKey
        self.notificationKind = notificationKind; self.sourceSession = sourceSession
        self.deliveryState = deliveryState; self.attachments = attachments; self.replyTo = replyTo; self.workRef = workRef
    }
}

public struct ChatChoiceState: Codable, Sendable, Equatable {
    public let messageID: String, cardKey: String, cardID: String, cardKind: String, cardTopic: String, cardTitle: String
    public let disposition: String, status: String, selectedOptionIDs: [String], selectedLabels: [String], unselectedLabels: [String]
    public let reason: String, replyMessageID: String?, operationID: String?, updatedAt: Double?
    enum CodingKeys: String, CodingKey {
        case messageID = "message_id", cardKey = "card_key", cardID = "card_id", cardKind = "card_kind", cardTopic = "card_topic", cardTitle = "card_title"
        case disposition, status, reason, selectedOptionIDs = "selected_option_ids", selectedLabels = "selected_labels"
        case unselectedLabels = "unselected_labels", replyMessageID = "reply_message_id", operationID = "operation_id", updatedAt = "updated_at"
    }
    public init(messageID: String, cardKey: String, cardID: String = "", cardKind: String = "choice", cardTopic: String = "", cardTitle: String = "",
                disposition: String, status: String, selectedOptionIDs: [String] = [], selectedLabels: [String] = [], unselectedLabels: [String] = [],
                reason: String = "", replyMessageID: String? = nil, operationID: String? = nil, updatedAt: Double? = nil) {
        self.messageID = messageID; self.cardKey = cardKey; self.cardID = cardID; self.cardKind = cardKind; self.cardTopic = cardTopic; self.cardTitle = cardTitle
        self.disposition = disposition; self.status = status; self.selectedOptionIDs = selectedOptionIDs; self.selectedLabels = selectedLabels
        self.unselectedLabels = unselectedLabels; self.reason = reason; self.replyMessageID = replyMessageID; self.operationID = operationID; self.updatedAt = updatedAt
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        messageID = try c.opt(.messageID, ""); cardKey = try c.opt(.cardKey, ""); cardID = try c.opt(.cardID, "")
        cardKind = try c.opt(.cardKind, "choice"); cardTopic = try c.opt(.cardTopic, ""); cardTitle = try c.opt(.cardTitle, "")
        disposition = try c.opt(.disposition, ""); status = try c.opt(.status, "")
        selectedOptionIDs = try c.opt(.selectedOptionIDs, []); selectedLabels = try c.opt(.selectedLabels, []); unselectedLabels = try c.opt(.unselectedLabels, [])
        reason = try c.opt(.reason, ""); replyMessageID = try c.decodeIfPresent(String.self, forKey: .replyMessageID)
        operationID = try c.decodeIfPresent(String.self, forKey: .operationID); updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt)
    }
}

public struct ChatChoiceDecisionRequest: Sendable, Equatable {
    public let messageID: String, cardKey: String, cardID: String, cardKind: String, cardTopic: String, cardTitle: String
    public let disposition: String, selectedOptionIDs: [String], selectedLabels: [String], unselectedLabels: [String]
    public let replyText: String, reason: String, sendReply: Bool, updateReason: Bool
    public init(messageID: String, cardKey: String, cardID: String = "", cardKind: String = "choice", cardTopic: String = "", cardTitle: String = "",
                disposition: String, selectedOptionIDs: [String] = [], selectedLabels: [String] = [], unselectedLabels: [String] = [],
                replyText: String = "", reason: String = "", sendReply: Bool = false, updateReason: Bool = false) {
        self.messageID = messageID; self.cardKey = cardKey; self.cardID = cardID; self.cardKind = cardKind; self.cardTopic = cardTopic; self.cardTitle = cardTitle
        self.disposition = disposition; self.selectedOptionIDs = selectedOptionIDs; self.selectedLabels = selectedLabels; self.unselectedLabels = unselectedLabels
        self.replyText = replyText; self.reason = reason; self.sendReply = sendReply; self.updateReason = updateReason
    }
}

public enum ChatMessageReaction: String, CaseIterable, Sendable, Codable {
    case thumbsUp = "thumbs_up", heart, thumbsDown = "thumbs_down", spark, smile
    public static func normalize(_ raw: String?) -> String? {
        raw.flatMap { Self(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines))?.rawValue }
    }
}

public struct MessageFeedbackResponse: Codable, Sendable, Equatable {
    public let ok: Bool, idempotent: Bool, changed: Bool, messageID: String, reaction: String?, updatedAt: Double?
    enum CodingKeys: String, CodingKey { case ok, idempotent, changed, reaction, messageID = "message_id", updatedAt = "updated_at" }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.opt(.ok, true); idempotent = try c.opt(.idempotent, false); changed = try c.opt(.changed, false)
        messageID = try c.opt(.messageID, ""); reaction = try c.decodeIfPresent(String.self, forKey: .reaction); updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt)
    }
}

public struct ChoiceRespondResponse: Codable, Sendable, Equatable {
    public let ok: Bool, idempotent: Bool, changed: Bool, alreadyDecided: Bool, choiceState: ChatChoiceState?, run: AgentRun?
    enum CodingKeys: String, CodingKey { case ok, idempotent, changed, run, alreadyDecided = "already_decided", choiceState = "choice_state" }
    public init(ok: Bool = true, idempotent: Bool = false, changed: Bool = false, alreadyDecided: Bool = false, choiceState: ChatChoiceState? = nil, run: AgentRun? = nil) {
        self.ok = ok; self.idempotent = idempotent; self.changed = changed; self.alreadyDecided = alreadyDecided; self.choiceState = choiceState; self.run = run
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.opt(.ok, true); idempotent = try c.opt(.idempotent, false); changed = try c.opt(.changed, false)
        alreadyDecided = try c.opt(.alreadyDecided, false); choiceState = try c.decodeIfPresent(ChatChoiceState.self, forKey: .choiceState)
        run = try c.decodeIfPresent(AgentRun.self, forKey: .run)
    }
}

public struct ConversationFeedbackSnapshot: Codable, Sendable, Equatable {
    public let messageFeedback: [String: String], clearedMessageIDs: [String], choiceStates: [String: ChatChoiceState], serverTs: Double?, hasMore: Bool
    enum CodingKeys: String, CodingKey { case messageFeedback = "message_feedback", clearedMessageIDs = "cleared_message_ids", choiceStates = "choice_states", serverTs = "server_ts", hasMore = "has_more" }
    public init(messageFeedback: [String: String] = [:], clearedMessageIDs: [String] = [], choiceStates: [String: ChatChoiceState] = [:], serverTs: Double? = nil, hasMore: Bool = false) {
        self.messageFeedback = messageFeedback; self.clearedMessageIDs = clearedMessageIDs; self.choiceStates = choiceStates; self.serverTs = serverTs; self.hasMore = hasMore
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        messageFeedback = try c.opt(.messageFeedback, [:]); clearedMessageIDs = try c.opt(.clearedMessageIDs, [])
        choiceStates = try c.opt(.choiceStates, [:]); serverTs = try c.decodeIfPresent(Double.self, forKey: .serverTs); hasMore = try c.opt(.hasMore, false)
    }
}

public struct LearnedPreferenceProposal: Codable, Sendable, Equatable, Identifiable {
    public let id: String, ruleText: String, targetFile: String, category: String, sourceTag: String, evidenceQuote: String, status: String, createdAt: Double?, decidedAt: Double?
    enum CodingKeys: String, CodingKey { case id, category, status, ruleText = "rule_text", targetFile = "target_file", sourceTag = "source_tag", evidenceQuote = "evidence_quote", createdAt = "created_at", decidedAt = "decided_at" }
    public init(id: String, ruleText: String, targetFile: String = "", category: String = "", sourceTag: String = "", evidenceQuote: String = "", status: String = "pending", createdAt: Double? = nil, decidedAt: Double? = nil) {
        self.id = id; self.ruleText = ruleText; self.targetFile = targetFile; self.category = category; self.sourceTag = sourceTag; self.evidenceQuote = evidenceQuote; self.status = status; self.createdAt = createdAt; self.decidedAt = decidedAt
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.opt(.id, ""); ruleText = try c.opt(.ruleText, ""); targetFile = try c.opt(.targetFile, ""); category = try c.opt(.category, "")
        sourceTag = try c.opt(.sourceTag, ""); evidenceQuote = try c.opt(.evidenceQuote, ""); status = try c.opt(.status, "pending")
        createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt); decidedAt = try c.decodeIfPresent(Double.self, forKey: .decidedAt)
    }
}

public struct LearnedPreferenceItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String, targetFile: String, category: String, evidenceQuote: String, hitCount: Int, distinctDays: Int, lastEvidencedAt: Double?, createdAt: Double?, updatedAt: Double?
    public var ruleText: String, status: String, sourceTag: String, userEdited: Bool
    enum CodingKeys: String, CodingKey {
        case id, category, status, ruleText = "rule_text", targetFile = "target_file", sourceTag = "source_tag", evidenceQuote = "evidence_quote"
        case hitCount = "hit_count", distinctDays = "distinct_days", lastEvidencedAt = "last_evidenced_at", userEdited = "user_edited", createdAt = "created_at", updatedAt = "updated_at"
    }
    public init(id: String, ruleText: String, targetFile: String = "", category: String = "decision", status: String = "active", sourceTag: String = "",
                evidenceQuote: String = "", hitCount: Int = 1, distinctDays: Int = 1, lastEvidencedAt: Double? = nil, userEdited: Bool = false, createdAt: Double? = nil, updatedAt: Double? = nil) {
        self.id = id; self.ruleText = ruleText; self.targetFile = targetFile; self.category = category; self.status = status; self.sourceTag = sourceTag
        self.evidenceQuote = evidenceQuote; self.hitCount = hitCount; self.distinctDays = distinctDays; self.lastEvidencedAt = lastEvidencedAt
        self.userEdited = userEdited; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.opt(.id, ""); ruleText = try c.opt(.ruleText, ""); targetFile = try c.opt(.targetFile, ""); category = try c.opt(.category, "decision")
        status = try c.opt(.status, "active"); sourceTag = try c.opt(.sourceTag, ""); evidenceQuote = try c.opt(.evidenceQuote, "")
        hitCount = try c.opt(.hitCount, 1); distinctDays = try c.opt(.distinctDays, 1); lastEvidencedAt = try c.decodeIfPresent(Double.self, forKey: .lastEvidencedAt)
        userEdited = try c.opt(.userEdited, false); createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt); updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt)
    }
}

public struct LearnedPreferencesCounts: Codable, Sendable, Equatable {
    public let pending: Int, active: Int, observing: Int
    public init(pending: Int = 0, active: Int = 0, observing: Int = 0) { self.pending = pending; self.active = active; self.observing = observing }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pending = try c.opt(.pending, 0); active = try c.opt(.active, 0); observing = try c.opt(.observing, 0)
    }
}

public struct LearnedPreferencesResponse: Codable, Sendable, Equatable {
    public let pendingProposals: [LearnedPreferenceProposal], items: [LearnedPreferenceItem], counts: LearnedPreferencesCounts
    enum CodingKeys: String, CodingKey { case items, counts, pendingProposals = "pending_proposals" }
    public init(pendingProposals: [LearnedPreferenceProposal] = [], items: [LearnedPreferenceItem] = [], counts: LearnedPreferencesCounts = .init()) {
        self.pendingProposals = pendingProposals; self.items = items; self.counts = counts
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pendingProposals = try c.opt(.pendingProposals, []); items = try c.opt(.items, []); counts = try c.opt(.counts, .init())
    }
}

public struct LearnedPreferenceDecideResponse: Codable, Sendable, Equatable {
    public let ok: Bool, changed: Bool, proposal: LearnedPreferenceProposal?, item: LearnedPreferenceItem?
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.opt(.ok, true); changed = try c.opt(.changed, false); proposal = try c.decodeIfPresent(LearnedPreferenceProposal.self, forKey: .proposal); item = try c.decodeIfPresent(LearnedPreferenceItem.self, forKey: .item)
    }
}

public struct LearnedPreferenceEditResponse: Codable, Sendable, Equatable {
    public let ok: Bool, changed: Bool, item: LearnedPreferenceItem?
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.opt(.ok, true); changed = try c.opt(.changed, false); item = try c.decodeIfPresent(LearnedPreferenceItem.self, forKey: .item)
    }
}

public struct LearnedPreferenceRevokeResponse: Codable, Sendable, Equatable {
    public let ok: Bool, changed: Bool, restored: Bool, item: LearnedPreferenceItem?
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.opt(.ok, true); changed = try c.opt(.changed, false); restored = try c.opt(.restored, false); item = try c.decodeIfPresent(LearnedPreferenceItem.self, forKey: .item)
    }
}

public struct ConversationPage: Codable, Sendable {
    public let data: [ConversationMessage], nextCursor: Int, hasMore: Bool
    public var messageFeedback: [String: String]? = nil, choiceStates: [String: ChatChoiceState]? = nil
    enum CodingKeys: String, CodingKey { case data, nextCursor = "next_cursor", hasMore = "has_more", messageFeedback = "message_feedback", choiceStates = "choice_states" }
}

public struct ConversationWork: Codable, Sendable, Identifiable, Equatable {
    public let id: String, state: String, reportState: String
    public var kind: String? = nil, workID: String? = nil, title: String? = nil, originRunID: String? = nil, executionGeneration: Int? = nil
    public var nativeState: String? = nil, cancellable: Bool? = nil, cancelRequested: Bool? = nil, cancelState: String? = nil
    public var waitReason: String? = nil, blockingWorkID: String? = nil, reportRetryAvailable: Bool? = nil
    public var createdAt: Double? = nil, updatedAt: Double? = nil, sourceRecordedAt: Double? = nil, originKind: String? = nil, originLabel: String? = nil, summary: String? = nil
    public var messageID: String? = nil, stepCount: Int? = nil, durationSeconds: Int? = nil, hasAttachments: Bool? = nil, worktreeHasFiles: Bool? = nil
    public var attentionKind: String? = nil, choiceCardKey: String? = nil, choiceTitle: String? = nil, recommendedLabel: String? = nil, recommendedReply: String? = nil
    public var isPending: Bool { reportState != "reported" }
    public var isFailureAttention: Bool {
        attentionKind == "failure" || attentionKind == "interrupted" || attentionKind == "incomplete"
            || state == "failed" || state == "interrupted" || state == "incomplete"
    }
    public init(id: String, state: String, reportState: String, title: String? = nil) {
        self.id = id
        self.state = state
        self.reportState = reportState
        self.title = title
    }
    enum CodingKeys: String, CodingKey {
        case id, state, reportState = "report_state", kind, title, workID = "work_id", originRunID = "origin_run_id"
        case executionGeneration = "execution_generation", nativeState = "native_state", cancellable, cancelRequested = "cancel_requested"
        case cancelState = "cancel_state", waitReason = "wait_reason", blockingWorkID = "blocking_work_id", reportRetryAvailable = "report_retry_available"
        case createdAt = "created_at", updatedAt = "updated_at", sourceRecordedAt = "source_recorded_at", originKind = "origin_kind", originLabel = "origin_label", summary
        case messageID = "message_id", stepCount = "step_count", durationSeconds = "duration_s", hasAttachments = "has_attachments", worktreeHasFiles = "worktree_has_files"
        case attentionKind = "attention_kind", choiceCardKey = "choice_card_key", choiceTitle = "choice_title", recommendedLabel = "recommended_label", recommendedReply = "recommended_reply"
    }
}

public struct ConversationWorkOverview: Codable, Sendable, Equatable {
    public let attention: [ConversationWork], active: [ConversationWork], recent: [ConversationWork], skipped: [ConversationWork]
    public init(attention: [ConversationWork] = [], active: [ConversationWork] = [], recent: [ConversationWork] = [], skipped: [ConversationWork] = []) {
        self.attention = attention; self.active = active; self.recent = recent; self.skipped = skipped
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        attention = try c.opt(.attention, []); active = try c.opt(.active, []); recent = try c.opt(.recent, []); skipped = try c.opt(.skipped, [])
    }
}

public struct WorkMessageResponse: Codable, Sendable, Equatable {
    public let id: String
    public let ticketID: String
    public let mode: String
    public let accepted: Bool
    public let duplicate: Bool

    enum CodingKeys: String, CodingKey {
        case id, mode, accepted, duplicate
        case ticketID = "ticket_id"
    }

    public init(id: String, ticketID: String = "", mode: String = "attached", accepted: Bool = true, duplicate: Bool = false) {
        self.id = id; self.ticketID = ticketID; self.mode = mode; self.accepted = accepted; self.duplicate = duplicate
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.opt(.id, "")
        ticketID = try c.opt(.ticketID, "")
        mode = try c.opt(.mode, "attached")
        accepted = try c.opt(.accepted, true)
        duplicate = try c.opt(.duplicate, false)
    }
}

public struct ConversationWorkDetail: Codable, Sendable, Equatable, Identifiable {
    public struct TodoItem: Codable, Sendable, Equatable, Identifiable {
        public let id: String, content: String, status: String
        public init(id: String, content: String, status: String) {
            self.id = id; self.content = content; self.status = status
        }
    }

    public struct ThreadMessage: Codable, Sendable, Equatable, Identifiable {
        public let id: String
        public let role: String
        public let text: String
        public let turn: Int
        public let timestamp: Double?

        public init(id: String, role: String, text: String, turn: Int = 1, timestamp: Double? = nil) {
            self.id = id; self.role = role; self.text = text; self.turn = turn; self.timestamp = timestamp
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            role = try c.opt(.role, "assistant")
            text = try c.opt(.text, "")
            turn = try c.opt(.turn, 1)
            timestamp = try c.decodeIfPresent(Double.self, forKey: .timestamp)
        }
    }

    public struct ActivityItem: Codable, Sendable, Equatable, Identifiable {
        public let id: String
        public let kind: String
        public let title: String
        public let detail: String?
        public let status: String
        public let timestamp: Double?
        public let icon: String?
        public let verb: String?
        public let target: String?
        public let targetMono: Bool
        public let meta: String?
        public let command: String?
        public let output: String?
        public let startedAt: Double?
        public let endedAt: Double?
        public let turn: Int?

        enum CodingKeys: String, CodingKey {
            case id, kind, title, detail, status, timestamp, icon, verb, target, meta, command, output, turn
            case targetMono = "target_mono"
            case startedAt = "started_at"
            case endedAt = "ended_at"
        }

        public init(
            id: String,
            kind: String,
            title: String,
            detail: String? = nil,
            status: String = "completed",
            timestamp: Double? = nil,
            icon: String? = nil,
            verb: String? = nil,
            target: String? = nil,
            targetMono: Bool = false,
            meta: String? = nil,
            command: String? = nil,
            output: String? = nil,
            startedAt: Double? = nil,
            endedAt: Double? = nil,
            turn: Int? = nil
        ) {
            self.id = id; self.kind = kind; self.title = title; self.detail = detail
            self.status = status; self.timestamp = timestamp; self.icon = icon; self.verb = verb
            self.target = target; self.targetMono = targetMono; self.meta = meta
            self.command = command; self.output = output
            self.startedAt = startedAt; self.endedAt = endedAt; self.turn = turn
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            kind = try c.opt(.kind, "tool")
            title = try c.opt(.title, "")
            detail = try c.decodeIfPresent(String.self, forKey: .detail)
            status = try c.opt(.status, "completed")
            timestamp = try c.decodeIfPresent(Double.self, forKey: .timestamp)
            icon = try c.decodeIfPresent(String.self, forKey: .icon)
            verb = try c.decodeIfPresent(String.self, forKey: .verb)
            target = try c.decodeIfPresent(String.self, forKey: .target)
            targetMono = try c.opt(.targetMono, false)
            meta = try c.decodeIfPresent(String.self, forKey: .meta)
            command = try c.decodeIfPresent(String.self, forKey: .command)
            output = try c.decodeIfPresent(String.self, forKey: .output)
            startedAt = try c.decodeIfPresent(Double.self, forKey: .startedAt)
            endedAt = try c.decodeIfPresent(Double.self, forKey: .endedAt)
            turn = try c.decodeIfPresent(Int.self, forKey: .turn)
        }
    }

    public let id: String, ticketID: String?, title: String, status: String, statusLabel: String, originKind: String, originLabel: String
    public let createdAt: Double?, updatedAt: Double?, endedAt: Double?, sourceID: String?, sourceTitle: String?, sourceRecordedAt: Double?
    public let triggerPreview: String?, scope: String?, matchedRules: [String], summary: String?, fullReport: String?, attentionQuestion: String?, workspacePath: String?
    public let messageID: String?, worktreeFiles: [String], canResume: Bool, executionGeneration: Int
    public let cancellable: Bool, turnCount: Int, stepCount: Int, todos: [TodoItem], activities: [ActivityItem], threadMessages: [ThreadMessage], attachments: [AgentAttachment]
    public var isActive: Bool { ["queued", "running", "waiting_for_input", "finalizing"].contains(status) }
    enum CodingKeys: String, CodingKey {
        case id, title, status, scope, summary, cancellable, todos, activities, attachments, ticketID = "ticket_id", statusLabel = "status_label"
        case originKind = "origin_kind", originLabel = "origin_label", createdAt = "created_at", updatedAt = "updated_at", endedAt = "ended_at"
        case sourceID = "source_id", sourceTitle = "source_title", sourceRecordedAt = "source_recorded_at", triggerPreview = "trigger_preview"
        case matchedRules = "matched_rules", fullReport = "full_report", attentionQuestion = "attention_question", workspacePath = "workspace_path", turnCount = "turn_count", stepCount = "step_count"
        case messageID = "message_id", worktreeFiles = "worktree_files", canResume = "can_resume"
        case executionGeneration = "execution_generation", threadMessages = "thread_messages"
    }
    public init(
        id: String,
        ticketID: String? = nil,
        title: String,
        status: String,
        statusLabel: String = "",
        originKind: String = "chat",
        originLabel: String = "对话派发",
        createdAt: Double? = nil,
        updatedAt: Double? = nil,
        endedAt: Double? = nil,
        sourceID: String? = nil,
        sourceTitle: String? = nil,
        sourceRecordedAt: Double? = nil,
        triggerPreview: String? = nil,
        scope: String? = nil,
        matchedRules: [String] = [],
        summary: String? = nil,
        fullReport: String? = nil,
        attentionQuestion: String? = nil,
        workspacePath: String? = nil,
        messageID: String? = nil,
        worktreeFiles: [String] = [],
        canResume: Bool = false,
        executionGeneration: Int = 1,
        cancellable: Bool = false,
        turnCount: Int = 0,
        stepCount: Int = 0,
        todos: [TodoItem] = [],
        activities: [ActivityItem] = [],
        threadMessages: [ThreadMessage] = [],
        attachments: [AgentAttachment] = []
    ) {
        self.id = id; self.ticketID = ticketID; self.title = title; self.status = status; self.statusLabel = statusLabel
        self.originKind = originKind; self.originLabel = originLabel; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.endedAt = endedAt; self.sourceID = sourceID; self.sourceTitle = sourceTitle; self.sourceRecordedAt = sourceRecordedAt
        self.triggerPreview = triggerPreview; self.scope = scope; self.matchedRules = matchedRules; self.summary = summary
        self.fullReport = fullReport; self.attentionQuestion = attentionQuestion; self.workspacePath = workspacePath
        self.messageID = messageID; self.worktreeFiles = worktreeFiles; self.canResume = canResume
        self.executionGeneration = executionGeneration; self.cancellable = cancellable
        self.turnCount = turnCount; self.stepCount = stepCount; self.todos = todos
        self.activities = activities; self.threadMessages = threadMessages; self.attachments = attachments
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); ticketID = try c.decodeIfPresent(String.self, forKey: .ticketID)
        title = try c.decode(String.self, forKey: .title); status = try c.decode(String.self, forKey: .status)
        statusLabel = try c.decode(String.self, forKey: .statusLabel); originKind = try c.decode(String.self, forKey: .originKind)
        originLabel = try c.decode(String.self, forKey: .originLabel); createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt); endedAt = try c.decodeIfPresent(Double.self, forKey: .endedAt)
        sourceID = try c.decodeIfPresent(String.self, forKey: .sourceID); sourceTitle = try c.decodeIfPresent(String.self, forKey: .sourceTitle)
        sourceRecordedAt = try c.decodeIfPresent(Double.self, forKey: .sourceRecordedAt); triggerPreview = try c.decodeIfPresent(String.self, forKey: .triggerPreview)
        scope = try c.decodeIfPresent(String.self, forKey: .scope); matchedRules = try c.opt(.matchedRules, [])
        summary = try c.decodeIfPresent(String.self, forKey: .summary); fullReport = try c.decodeIfPresent(String.self, forKey: .fullReport)
        attentionQuestion = try c.decodeIfPresent(String.self, forKey: .attentionQuestion)
        workspacePath = try c.decodeIfPresent(String.self, forKey: .workspacePath)
        messageID = try c.decodeIfPresent(String.self, forKey: .messageID)
        worktreeFiles = try c.opt(.worktreeFiles, [])
        canResume = try c.opt(.canResume, ["failed", "interrupted", "incomplete"].contains(status))
        executionGeneration = try c.opt(.executionGeneration, 1)
        cancellable = try c.decode(Bool.self, forKey: .cancellable)
        turnCount = try c.opt(.turnCount, 0); stepCount = try c.opt(.stepCount, 0)
        todos = try c.opt(.todos, []); activities = try c.opt(.activities, [])
        threadMessages = try c.opt(.threadMessages, []); attachments = try c.opt(.attachments, [])
    }
}

public struct ProviderServiceNotice: Codable, Sendable, Equatable, Identifiable {
    public let id: String, kind: String, provider: String, providerLabel: String, title: String, message: String, createdAt: Double
    public var shortError: String? = nil, updatedAt: Double? = nil
    enum CodingKeys: String, CodingKey { case id, kind, provider, title, message, providerLabel = "provider_label", shortError = "short_error", createdAt = "created_at", updatedAt = "updated_at" }
    public init(id: String, kind: String, provider: String, providerLabel: String, title: String, message: String, shortError: String? = nil, createdAt: Double, updatedAt: Double? = nil) {
        self.id = id; self.kind = kind; self.provider = provider; self.providerLabel = providerLabel; self.title = title; self.message = message
        self.shortError = shortError; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

public struct ConversationRuns: Decodable, Sendable {
    public let data: [AgentRun], backgroundWork: [ConversationWork]?, attentionWork: [ConversationWork]?, nextCursor: Int?, hasMore: Bool?
    public var messageStates: [String: String]? = nil, providerNotice: ProviderServiceNotice? = nil
    enum CodingKeys: String, CodingKey { case data, backgroundWork = "background_work", attentionWork = "attention_work", nextCursor = "next_cursor", hasMore = "has_more", messageStates = "message_states", providerNotice = "provider_notice" }
}

public struct AgentControl: Codable, Sendable, Equatable, Identifiable {
    public let promptID: String, kind: String, prompt: String?, command: String?, choices: [String]?
    public var question: String? = nil
    public var id: String { promptID }
    enum CodingKeys: String, CodingKey { case promptID = "prompt_id", kind, prompt, command, choices, question }
}

public struct LegacyConsumption: Codable, Sendable {
    let runID: String, messageIDs: [Int]
    enum CodingKeys: String, CodingKey { case runID = "run_id", messageIDs = "message_ids" }
}

extension AgentClient {
    public func conversation(timeout: TimeInterval? = nil) async throws -> SharedConversation {
        try await decode(SharedConversation.self, path: ["momo", "v1", "conversation"], timeout: timeout)
    }
    public func conversationMessages(after cursor: Int) async throws -> ConversationPage {
        try await decode(ConversationPage.self, path: ["momo", "v1", "conversation", "messages"],
                         query: [.init(name: "after", value: String(cursor)), .init(name: "limit", value: "100")])
    }
    public func conversationMessages(before cursor: Int, limit: Int = 50) async throws -> ConversationPage {
        try await decode(ConversationPage.self, path: ["momo", "v1", "conversation", "messages"],
                         query: [.init(name: "before", value: String(cursor)), .init(name: "limit", value: String(max(1, min(100, limit))))])
    }
    public func conversationRuns() async throws -> [AgentRun] { try await conversationRunSnapshot().data }
    public func conversationRunSnapshot(after cursor: Int = 0) async throws -> ConversationRuns {
        try await decode(ConversationRuns.self, path: ["momo", "v1", "conversation", "runs"],
                         query: [.init(name: "after", value: String(cursor)), .init(name: "limit", value: "100")])
    }

    public func submitMessage(input: String, operationID: UUID, targetRunID: String? = nil, generation: Int? = nil,
                              workID: String? = nil, attachments: [AgentAttachment]? = nil, replyTo: ChatReplyReference? = nil) async throws -> AgentRun {
        let body = try messageBody(input: input, operationID: operationID, targetRunID: targetRunID, generation: generation, workID: workID, attachments: attachments, replyTo: replyTo)
        let timeout: TimeInterval = body.count > 32 * 1024 ? min(90, max(45, 30 + TimeInterval(body.count) / 4096.0)) : 30
        return try await decode(AgentRun.self, path: ["momo", "v1", "conversation", "messages"], method: "POST", body: body, operationID: operationID, timeout: timeout)
    }

    func messageBody(input: String, operationID: UUID, targetRunID: String?, generation: Int?, workID: String?,
                     attachments: [AgentAttachment]? = nil, replyTo: ChatReplyReference? = nil) throws -> Data {
        var value: [String: Any] = ["operation_id": operationID.uuidString.lowercased(), "content": input, "intent": targetRunID == nil ? "new" : "steer"]
        if let targetRunID, let generation { value["target_run_id"] = targetRunID; value["execution_generation"] = generation; value["work_id"] = workID }
        if let replyTo, replyTo.isValid { value["reply_to"] = ["message_id": replyTo.messageID, "role": replyTo.role.rawValue, "excerpt": replyTo.excerpt] }
        if let attachments, !attachments.isEmpty {
            value["attachments"] = try attachments.map { item -> [String: Any] in
                var d: [String: Any] = ["id": item.id.uuidString.lowercased(), "name": item.name, "kind": item.kind.rawValue, "media_type": item.mediaType, "byte_count": item.byteCount]
                if let sha = item.assetSHA256 { d["asset_sha256"] = sha } else if let data = item.data { d["data"] = data.base64EncodedString() }
                if let text = item.text { d["text"] = text }
                if let p = item.presentation { d["presentation"] = p }
                if let preview = item.preview { d["preview"] = preview.base64EncodedString() }
                if let rec = item.recording { d["recording"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rec)) }
                return d
            }
        }
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    public func cancelWork(id: String, operationID: UUID, generation: Int, targetRunID: String? = nil) async throws {
        var payload: [String: Any] = ["operation_id": operationID.uuidString.lowercased(), "execution_generation": generation]
        if let targetRunID { payload["target_run_id"] = targetRunID }
        _ = try await request(path: ["momo", "v1", "conversation", "work", id, "cancel"], method: "POST", body: try JSONSerialization.data(withJSONObject: payload))
    }
    public func retryReport(id: String, operationID: UUID) async throws {
        _ = try await request(path: ["momo", "v1", "conversation", "work", id, "report-retry"], method: "POST",
                              body: try JSONSerialization.data(withJSONObject: ["operation_id": operationID.uuidString.lowercased()]))
    }
    public func respond(runID: String, control: AgentControl, generation: Int, answer: String) async throws {
        let isApproval = control.kind == "approval"
        let body = try JSONSerialization.data(withJSONObject: ["request_id": control.promptID, "execution_generation": generation, isApproval ? "choice" : "answer": answer])
        _ = try await request(path: ["v1", "runs", runID, isApproval ? "approval" : "clarify"], method: "POST", body: body)
    }
    public func adoptLegacyConversation(sessionID: String, consumptions: [LegacyConsumption] = []) async throws -> Bool {
        struct Body: Encodable { let session_id: String; let consumptions: [LegacyConsumption] }
        struct Response: Decodable { let adopted: Bool }
        return try await decode(Response.self, path: ["momo", "v1", "conversation", "adopt"], method: "POST",
                                body: try JSONEncoder().encode(Body(session_id: sessionID, consumptions: consumptions))).adopted
    }
    public func resolveUnknown(run: AgentRun) async throws {
        guard let admission = run.admissionID, let generation = run.executionGeneration else { throw RemoteTaskStore.StoreError.invalidResponse }
        _ = try await request(path: ["v1", "runs", run.runID, "resolve-unknown"], method: "POST",
                              body: try JSONSerialization.data(withJSONObject: ["admission_id": admission, "execution_generation": generation]))
    }
    public func markConversationRead(through seq: Int) async throws {
        _ = try await request(path: ["momo", "v1", "conversation", "read"], method: "POST", body: try JSONSerialization.data(withJSONObject: ["through_seq": seq]))
    }
    public func workOverview(limit: Int = 50) async throws -> ConversationWorkOverview {
        try await decode(ConversationWorkOverview.self, path: ["momo", "v1", "conversation", "works"], query: [.init(name: "limit", value: String(max(1, min(100, limit))))])
    }
    public func workDetail(id: String, interactive: Bool = true) async throws -> ConversationWorkDetail {
        try await decode(
            ConversationWorkDetail.self,
            path: ["momo", "v1", "conversation", "work", id],
            networkServiceType: interactive ? .responsiveData : .default
        )
    }
    public func sendWorkMessage(id: String, content: String, operationID: UUID = UUID()) async throws -> WorkMessageResponse {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !trimmed.isEmpty, trimmed.count <= 12_000 else { throw AgentClientError.invalidInput }
        return try await postJSON(
            WorkMessageResponse.self,
            path: ["momo", "v1", "conversation", "work", id, "message"],
            json: ["operation_id": operationID.uuidString.lowercased(), "content": trimmed],
            operationID: operationID
        )
    }
    public func retryWork(id: String, mode: String = "resume", operationID: UUID = UUID()) async throws {
        let payload: [String: Any] = ["operation_id": operationID.uuidString.lowercased(), "mode": mode]
        _ = try await request(path: ["momo", "v1", "conversation", "work", id, "retry"], method: "POST", body: try JSONSerialization.data(withJSONObject: payload))
    }
    public func dismissWorkAttention(id: String, operationID: UUID = UUID()) async throws {
        let payload: [String: Any] = ["operation_id": operationID.uuidString.lowercased()]
        _ = try await request(path: ["momo", "v1", "conversation", "work", id, "dismiss-attention"], method: "POST", body: try JSONSerialization.data(withJSONObject: payload))
    }
    public func dismissWork(id: String, operationID: UUID = UUID()) async throws {
        let payload: [String: Any] = ["operation_id": operationID.uuidString.lowercased()]
        _ = try await request(path: ["momo", "v1", "conversation", "work", id, "dismiss"], method: "POST", body: try JSONSerialization.data(withJSONObject: payload))
    }
    public func restoreWork(id: String, operationID: UUID = UUID()) async throws {
        let payload: [String: Any] = ["operation_id": operationID.uuidString.lowercased()]
        _ = try await request(path: ["momo", "v1", "conversation", "work", id, "restore"], method: "POST", body: try JSONSerialization.data(withJSONObject: payload))
    }
    public func setMessageFeedback(messageID: String, reaction: String?, operationID: UUID = UUID(), note: String = "") async throws -> MessageFeedbackResponse {
        guard !messageID.isEmpty else { throw AgentClientError.invalidInput }
        return try await postJSON(MessageFeedbackResponse.self, path: ["momo", "v1", "conversation", "feedback"],
                                  json: ["operation_id": operationID.uuidString.lowercased(), "message_id": messageID,
                                         "reaction": reaction.flatMap { $0.isEmpty ? nil : $0 } ?? NSNull(), "note": note],
                                  operationID: operationID)
    }
    public func respondToChoice(_ c: ChatChoiceDecisionRequest, operationID: UUID = UUID()) async throws -> ChoiceRespondResponse {
        guard !c.messageID.isEmpty, !c.cardKey.isEmpty else { throw AgentClientError.invalidInput }
        return try await postJSON(ChoiceRespondResponse.self, path: ["momo", "v1", "conversation", "choices", "respond"],
                                  json: ["operation_id": operationID.uuidString.lowercased(), "message_id": c.messageID, "card_key": c.cardKey,
                                         "card_id": c.cardID, "card_kind": c.cardKind, "card_topic": c.cardTopic, "card_title": c.cardTitle,
                                         "disposition": c.disposition, "selected_option_ids": c.selectedOptionIDs, "selected_labels": c.selectedLabels,
                                         "unselected_labels": c.unselectedLabels, "reply_text": c.replyText, "reason": c.reason,
                                         "send_reply": c.disposition == "proceed" ? c.sendReply : false,
                                         "update_reason": c.disposition == "proceed" ? false : c.updateReason],
                                  operationID: operationID)
    }
    public func fetchConversationFeedback(afterTs: Double? = nil) async throws -> ConversationFeedbackSnapshot {
        let query: [URLQueryItem] = (afterTs.flatMap { $0.isFinite && $0 >= 0 ? [.init(name: "after_ts", value: String(format: "%.9f", locale: Locale(identifier: "en_US_POSIX"), $0))] : nil }) ?? []
        return try await decode(ConversationFeedbackSnapshot.self, path: ["momo", "v1", "conversation", "feedback"], query: query)
    }
    public func fetchLearnedPreferences() async throws -> LearnedPreferencesResponse {
        try await decode(LearnedPreferencesResponse.self, path: ["momo", "v1", "memories", "learned-preferences"])
    }
    public func decideLearnedPreferenceProposal(proposalID: String, action: String, operationID: UUID = UUID()) async throws -> LearnedPreferenceDecideResponse {
        guard !proposalID.isEmpty, ["approve", "reject"].contains(action) else { throw AgentClientError.invalidInput }
        return try await postJSON(LearnedPreferenceDecideResponse.self, path: ["momo", "v1", "memories", "learned-preferences", "decide"],
                                  json: ["proposal_id": proposalID, "action": action], operationID: operationID)
    }
    public func editLearnedPreference(ruleID: String, ruleText: String, operationID: UUID = UUID()) async throws -> LearnedPreferenceEditResponse {
        let t = ruleText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ruleID.isEmpty, !t.isEmpty, t.count <= 400 else { throw AgentClientError.invalidInput }
        return try await postJSON(LearnedPreferenceEditResponse.self, path: ["momo", "v1", "memories", "learned-preferences", "edit"],
                                  json: ["rule_id": ruleID, "rule_text": t], operationID: operationID)
    }
    public func revokeLearnedPreference(ruleID: String, restore: Bool = false, operationID: UUID = UUID()) async throws -> LearnedPreferenceRevokeResponse {
        guard !ruleID.isEmpty else { throw AgentClientError.invalidInput }
        return try await postJSON(LearnedPreferenceRevokeResponse.self, path: ["momo", "v1", "memories", "learned-preferences", "revoke"],
                                  json: ["rule_id": ruleID, "restore": restore], operationID: operationID)
    }
}
