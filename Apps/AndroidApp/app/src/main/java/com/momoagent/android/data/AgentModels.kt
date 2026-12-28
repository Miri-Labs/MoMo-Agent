package com.momoagent.android.data

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
data class PairingInvitation(
    val version: Int,
    val application: String,
    @SerialName("invitation_id") val invitationID: String,
    val endpoint: String,
    @SerialName("instance_id") val instanceID: String,
    val expires: Double,
    val network: String? = null,
    @SerialName("relay_code") val relayCode: String? = null,
    @SerialName("tls_sha256") val tlsSHA256: String? = null,
)

@Serializable
data class PairingReceipt(
    val id: String,
    val name: String,
    val code: String,
    val state: String,
    val expires: Double,
    val connection: AgentConnection? = null,
)

@Serializable
data class PairIdentityResponse(
    val application: String = "",
    @SerialName("instance_id") val instanceID: String = "",
)

@Serializable
data class AgentConnection(
    @SerialName("workspace_id") val workspaceID: String,
    @SerialName("assistant_id") val assistantID: String,
    @SerialName("instance_id") val instanceID: String,
    @SerialName("base_url") val baseURL: String,
    @SerialName("data_url") val dataURL: String,
    @SerialName("event_transport") val eventTransport: String? = null,
    val network: String? = null,
    @SerialName("relay_code") val relayCode: String? = null,
    @SerialName("tls_sha256") val tlsSHA256: String? = null,
    @SerialName("alternate_routes") val alternateRoutes: List<ConnectionRoute>? = null,
) {
    fun primaryRoute(): ConnectionRoute? =
        if (dataURL.isBlank()) null else ConnectionRoute.from(baseURL, dataURL, network, relayCode, tlsSHA256)
}

@Serializable
data class AgentAttachment(
    val id: String,
    val name: String,
    val kind: String,
    @SerialName("media_type") val mediaType: String,
    @SerialName("byte_count") val byteCount: Int,
    val data: String? = null,
    val text: String? = null,
    val preview: String? = null,
    val recording: RecordingReference? = null,
    @SerialName("asset_sha256") val assetSha256: String? = null,
    @SerialName("duration_seconds") val durationSeconds: Double? = null,
    val presentation: String? = null,
) {
    val isHTMLDocument: Boolean
        get() {
            if (kind != "document") return false
            val mime = mediaType.lowercase()
            if (mime.contains("html")) return true
            val ext = name.substringAfterLast('.', "").lowercase()
            return ext == "html" || ext == "htm"
        }

    val isImmersiveStory: Boolean
        get() {
            if (!isHTMLDocument) return false
            if (presentation?.trim()?.equals("story", ignoreCase = true) == true) return true
            val header = text?.take(4_096)?.lowercase() ?: return false
            if (!header.contains("momo-presentation")) return false
            return STORY_META_REGEX.containsMatchIn(header)
        }

    val isMarkdownDocument: Boolean
        get() {
            if (kind != "document") return false
            val mime = mediaType.lowercase()
            if (mime.contains("markdown")) return true
            val ext = name.substringAfterLast('.', "").lowercase()
            return ext == "md" || ext == "markdown"
        }

    val isVideoDocument: Boolean
        get() {
            if (kind != "document") return false
            val mime = mediaType.lowercase()
            if (mime.startsWith("video/")) return true
            val ext = name.substringAfterLast('.', "").lowercase()
            return ext in VIDEO_EXTENSIONS
        }

    companion object {
        const val MAX_ATTACHMENT_COUNT: Int = 9
        const val MAX_ATTACHMENT_BYTES: Int = 50 * 1_048_576
        const val MAX_TOTAL_ATTACHMENT_BYTES: Long = 100L * 1_048_576L
        const val MAX_INLINE_LEGACY_IMAGE_BYTES: Int = 4 * 1_048_576
        const val MAX_INLINE_LEGACY_TOTAL_IMAGE_BYTES: Int = 5 * 1_048_576
        val SUPPORTED_IMAGE_MEDIA_TYPES: Set<String> = setOf(
            "image/jpeg",
            "image/png",
            "image/webp",
            "image/heic",
            "image/heif",
            "image/gif",
        )
        val VIDEO_EXTENSIONS: Set<String> = setOf("mp4", "mov", "m4v", "webm")
        private val STORY_META_REGEX = Regex(
            """<meta\b[^>]*name\s*=\s*["']?momo-presentation["']?[^>]*content\s*=\s*["']?story["']?|<meta\b[^>]*content\s*=\s*["']?story["']?[^>]*name\s*=\s*["']?momo-presentation["']?""",
        )
    }
}

@Serializable
data class UploadedAttachmentReceipt(
    @SerialName("asset_sha256") val assetSha256: String,
    @SerialName("byte_count") val byteCount: Int,
    @SerialName("media_type") val mediaType: String,
)

@Serializable
data class RecordingReference(
    @SerialName("library_id") val libraryID: String,
    val sessions: List<Session>,
) {
    @Serializable
    data class Session(
        @SerialName("session_id") val sessionID: String,
        val version: Long,
        val generation: Long,
        @SerialName("span_ids") val spanIDs: List<String>,
    )
}

@Serializable
data class ChatReplyReference(
    @SerialName("message_id") val messageID: String,
    val role: String = "assistant",
    val excerpt: String = "",
)

@Serializable
data class ConversationMessage(
    val id: String,
    val seq: Int,
    val role: String,
    val content: String,
    @SerialName("created_at") val createdAt: Double = 0.0,
    @SerialName("operation_id") val operationID: String? = null,
    @SerialName("run_id") val runID: String? = null,
    @SerialName("source_session") val sourceSession: String? = null,
    @SerialName("delivery_state") val deliveryState: String? = null,
    val attachments: List<AgentAttachment>? = null,
    @SerialName("reply_to") val replyTo: ChatReplyReference? = null,
)

@Serializable
data class ChatChoiceState(
    @SerialName("message_id") val messageID: String = "",
    @SerialName("card_key") val cardKey: String = "",
    @SerialName("card_id") val cardID: String? = null,
    @SerialName("card_kind") val cardKind: String = "choice",
    @SerialName("card_topic") val cardTopic: String = "",
    @SerialName("card_title") val cardTitle: String = "",
    val disposition: String = "",
    val status: String = "",
    @SerialName("selected_option_ids") val selectedOptionIDs: List<String> = emptyList(),
    @SerialName("selected_labels") val selectedLabels: List<String> = emptyList(),
    @SerialName("unselected_labels") val unselectedLabels: List<String> = emptyList(),
    val reason: String = "",
    @SerialName("reply_message_id") val replyMessageID: String? = null,
    @SerialName("operation_id") val operationID: String? = null,
    @SerialName("updated_at") val updatedAt: Double? = null,
)

val SUPPORTED_MESSAGE_REACTIONS: Set<String> = setOf(
    "thumbs_up",
    "heart",
    "thumbs_down",
    "spark",
    "smile",
)

fun normalizeMessageReaction(raw: String?): String? {
    val trimmed = raw?.trim().orEmpty()
    return trimmed.takeIf { it in SUPPORTED_MESSAGE_REACTIONS }
}

@Serializable
data class MessageFeedbackBody(
    @SerialName("operation_id") val operationID: String,
    @SerialName("message_id") val messageID: String,
    val reaction: String,
    val note: String = "",
)

@Serializable
data class MessageFeedbackResponse(
    val ok: Boolean = true,
    val idempotent: Boolean = false,
    val changed: Boolean = false,
    @SerialName("message_id") val messageID: String = "",
    val reaction: String? = null,
    @SerialName("updated_at") val updatedAt: Double? = null,
)

@Serializable
data class ChoiceRespondBody(
    @SerialName("operation_id") val operationID: String,
    @SerialName("message_id") val messageID: String,
    @SerialName("card_key") val cardKey: String,
    @SerialName("card_id") val cardID: String = "",
    @SerialName("card_kind") val cardKind: String = "choice",
    @SerialName("card_topic") val cardTopic: String = "",
    @SerialName("card_title") val cardTitle: String = "",
    val disposition: String,
    @SerialName("selected_option_ids") val selectedOptionIDs: List<String> = emptyList(),
    @SerialName("selected_labels") val selectedLabels: List<String> = emptyList(),
    @SerialName("unselected_labels") val unselectedLabels: List<String> = emptyList(),
    @SerialName("reply_text") val replyText: String = "",
    val reason: String = "",
    @SerialName("send_reply") val sendReply: Boolean = false,
    @SerialName("update_reason") val updateReason: Boolean = false,
)

@Serializable
data class ChoiceRespondResponse(
    val ok: Boolean = true,
    val idempotent: Boolean = false,
    val changed: Boolean = false,
    @SerialName("already_decided") val alreadyDecided: Boolean = false,
    @SerialName("choice_state") val choiceState: ChatChoiceState? = null,
    val run: AgentRun? = null,
)

@Serializable
data class ConversationFeedbackSnapshot(
    @SerialName("message_feedback") val messageFeedback: Map<String, String> = emptyMap(),
    @SerialName("cleared_message_ids") val clearedMessageIDs: List<String> = emptyList(),
    @SerialName("choice_states") val choiceStates: Map<String, ChatChoiceState> = emptyMap(),
    @SerialName("server_ts") val serverTs: Double? = null,
    @SerialName("has_more") val hasMore: Boolean = false,
)

@Serializable
data class LearnedPreferenceProposal(
    val id: String = "",
    @SerialName("rule_text") val ruleText: String = "",
    @SerialName("target_file") val targetFile: String = "",
    val category: String = "",
    @SerialName("source_tag") val sourceTag: String = "",
    @SerialName("evidence_quote") val evidenceQuote: String = "",
    val status: String = "pending",
    @SerialName("created_at") val createdAt: Double? = null,
    @SerialName("decided_at") val decidedAt: Double? = null,
)

@Serializable
data class LearnedPreferenceItem(
    val id: String = "",
    @SerialName("rule_text") val ruleText: String = "",
    @SerialName("target_file") val targetFile: String = "",
    val category: String = "decision",
    val status: String = "active",
    @SerialName("source_tag") val sourceTag: String = "",
    @SerialName("evidence_quote") val evidenceQuote: String = "",
    @SerialName("hit_count") val hitCount: Int = 1,
    @SerialName("distinct_days") val distinctDays: Int = 1,
    @SerialName("last_evidenced_at") val lastEvidencedAt: Double? = null,
    @SerialName("user_edited") val userEdited: Boolean = false,
    @SerialName("created_at") val createdAt: Double? = null,
    @SerialName("updated_at") val updatedAt: Double? = null,
)

@Serializable
data class LearnedPreferencesCounts(
    val pending: Int = 0,
    val active: Int = 0,
    val observing: Int = 0,
)

@Serializable
data class LearnedPreferencesResponse(
    @SerialName("pending_proposals") val pendingProposals: List<LearnedPreferenceProposal> = emptyList(),
    val items: List<LearnedPreferenceItem> = emptyList(),
    val counts: LearnedPreferencesCounts = LearnedPreferencesCounts(),
)

@Serializable
data class LearnedPreferenceDecideBody(
    @SerialName("proposal_id") val proposalID: String,
    val action: String,
)

@Serializable
data class LearnedPreferenceDecideResponse(
    val ok: Boolean = true,
    val changed: Boolean = false,
    val proposal: LearnedPreferenceProposal? = null,
    val item: LearnedPreferenceItem? = null,
)

@Serializable
data class LearnedPreferenceEditBody(
    @SerialName("rule_id") val ruleID: String,
    @SerialName("rule_text") val ruleText: String,
)

@Serializable
data class LearnedPreferenceEditResponse(
    val ok: Boolean = true,
    val changed: Boolean = false,
    val item: LearnedPreferenceItem? = null,
)

@Serializable
data class LearnedPreferenceRevokeBody(
    @SerialName("rule_id") val ruleID: String,
    val restore: Boolean = false,
)

@Serializable
data class LearnedPreferenceRevokeResponse(
    val ok: Boolean = true,
    val changed: Boolean = false,
    val restored: Boolean = false,
    val item: LearnedPreferenceItem? = null,
)

@Serializable
data class ConversationPage(
    val data: List<ConversationMessage> = emptyList(),
    @SerialName("next_cursor") val nextCursor: Int = 0,
    @SerialName("has_more") val hasMore: Boolean = false,
    @SerialName("message_feedback") val messageFeedback: Map<String, String> = emptyMap(),
    @SerialName("choice_states") val choiceStates: Map<String, ChatChoiceState> = emptyMap(),
)

@Serializable
data class AgentControl(
    @SerialName("prompt_id") val promptID: String,
    val kind: String = "",
    val prompt: String? = null,
    val command: String? = null,
    val question: String? = null,
    val choices: List<String>? = null,
)

@Serializable
data class AgentRun(
    @SerialName("run_id") val runID: String,
    @SerialName("session_id") val sessionID: String? = null,
    val status: String = "",
    val output: String? = null,
    val error: String? = null,
    @SerialName("admission_id") val admissionID: String? = null,
    @SerialName("delivery_state") val deliveryState: String? = null,
    @SerialName("execution_generation") val executionGeneration: Int? = null,
    @SerialName("pending_controls") val pendingControls: List<AgentControl>? = null,
    @SerialName("work_id") val workID: String? = null,
    val title: String? = null,
    @SerialName("origin_run_id") val originRunID: String? = null,
    @SerialName("wait_reason") val waitReason: String? = null,
    @SerialName("blocking_work_id") val blockingWorkID: String? = null,
    @SerialName("created_at") val createdAt: Double? = null,
    val cancellable: Boolean? = null,
    @SerialName("cancel_requested") val cancelRequested: Boolean? = null,
) {
    val isTerminal: Boolean
        get() = status in setOf("completed", "failed", "cancelled", "interrupted", "not_applied")
}

@Serializable
data class ConversationSnapshot(
    @SerialName("conversation_id") val conversationID: String,
    val cursor: Int = 0,
    val messages: ConversationPage = ConversationPage(),
    val runs: List<AgentRun> = emptyList(),
    @SerialName("background_work") val backgroundWork: List<ConversationWork> = emptyList(),
    @SerialName("message_states") val messageStates: Map<String, String> = emptyMap(),
    @SerialName("provider_notice") val providerNotice: ProviderServiceNotice? = null,
    @SerialName("message_feedback") val messageFeedback: Map<String, String> = emptyMap(),
    @SerialName("choice_states") val choiceStates: Map<String, ChatChoiceState> = emptyMap(),
    @SerialName("feedback_server_ts") val feedbackServerTs: Double? = null,
)

@Serializable
data class ConversationEvent(
    @SerialName("conversation_id") val conversationID: String? = null,
    val cursor: Int? = null,
    @SerialName("head_cursor") val headCursor: Int? = null,
    val kind: String = "",
    val resource: String? = null,
    val message: ConversationMessage? = null,
    val run: AgentRun? = null,
    @SerialName("run_event") val runEvent: AgentRunEvent? = null,
    @SerialName("background_work") val backgroundWork: List<ConversationWork>? = null,
    @SerialName("message_states") val messageStates: Map<String, String>? = null,
    @SerialName("provider_notice") val providerNotice: ProviderServiceNotice? = null,
)

@Serializable
data class AgentRunEvent(
    val event: String,
    @SerialName("run_id") val runID: String = "",
    val seq: Int? = null,
    val delta: String? = null,
    val text: String? = null,
    val tool: String? = null,
    @SerialName("tool_call_id") val toolCallID: String? = null,
    val message: ConversationMessage? = null,
    val input: ConversationMessage? = null,
    val receipt: AgentRun? = null,
)

@Serializable
data class ConversationWork(
    val id: String,
    val kind: String? = null,
    val state: String = "",
    @SerialName("native_state") val nativeState: String? = null,
    @SerialName("report_state") val reportState: String = "",
    @SerialName("work_id") val workID: String? = null,
    @SerialName("origin_run_id") val originRunID: String? = null,
    @SerialName("execution_generation") val executionGeneration: Int? = null,
    val title: String? = null,
    @SerialName("wait_reason") val waitReason: String? = null,
    @SerialName("blocking_work_id") val blockingWorkID: String? = null,
    @SerialName("report_retry_available") val reportRetryAvailable: Boolean? = null,
    val cancellable: Boolean? = null,
    @SerialName("cancel_requested") val cancelRequested: Boolean? = null,
    @SerialName("cancel_state") val cancelState: String? = null,
    @SerialName("created_at") val createdAt: Double? = null,
    @SerialName("updated_at") val updatedAt: Double? = null,
    @SerialName("source_recorded_at") val sourceRecordedAt: Double? = null,
    @SerialName("origin_kind") val originKind: String? = null,
    @SerialName("origin_label") val originLabel: String? = null,
    val summary: String? = null,
)

@Serializable
data class ConversationWorkOverview(
    val active: List<ConversationWork> = emptyList(),
    val recent: List<ConversationWork> = emptyList(),
    val skipped: List<ConversationWork> = emptyList(),
)

@Serializable
data class ConversationWorkDetail(
    val id: String,
    @SerialName("ticket_id") val ticketID: String? = null,
    val title: String = "",
    val status: String = "",
    @SerialName("status_label") val statusLabel: String = "",
    @SerialName("origin_kind") val originKind: String = "",
    @SerialName("origin_label") val originLabel: String = "",
    @SerialName("created_at") val createdAt: Double? = null,
    @SerialName("updated_at") val updatedAt: Double? = null,
    @SerialName("ended_at") val endedAt: Double? = null,
    @SerialName("source_id") val sourceID: String? = null,
    @SerialName("source_title") val sourceTitle: String? = null,
    @SerialName("source_recorded_at") val sourceRecordedAt: Double? = null,
    @SerialName("trigger_preview") val triggerPreview: String? = null,
    val scope: String? = null,
    @SerialName("matched_rules") val matchedRules: List<String> = emptyList(),
    val summary: String? = null,
    @SerialName("attention_question") val attentionQuestion: String? = null,
    @SerialName("workspace_path") val workspacePath: String? = null,
    val cancellable: Boolean = false,
    @SerialName("turn_count") val turnCount: Int = 0,
    @SerialName("step_count") val stepCount: Int = 0,
    val todos: List<WorkTodoItem> = emptyList(),
    val activities: List<WorkActivityItem> = emptyList(),
    val attachments: List<AgentAttachment> = emptyList(),
)

@Serializable
data class WorkTodoItem(
    val id: String,
    val content: String = "",
    val status: String = "",
)

@Serializable
data class WorkActivityItem(
    val id: String,
    val kind: String = "",
    val title: String = "",
    val detail: String? = null,
    val status: String = "",
    val timestamp: Double? = null,
)

@Serializable
data class WorkCancelBody(
    @SerialName("operation_id") val operationID: String,
    @SerialName("execution_generation") val executionGeneration: Int,
    @SerialName("target_run_id") val targetRunID: String? = null,
)

@Serializable
data class WorkCancelResponse(
    val id: String = "",
    @SerialName("cancel_requested") val cancelRequested: Boolean = false,
    val state: String = "",
)

@Serializable
data class ChatModeBody(val mode: String)

@Serializable
data class ConversationReadBody(@SerialName("through_seq") val throughSeq: Int)

@Serializable
data class ProviderServiceNotice(
    val id: String,
    val kind: String = "",
    val provider: String = "",
    @SerialName("provider_label") val providerLabel: String = "",
    val title: String = "",
    val message: String = "",
    @SerialName("short_error") val shortError: String? = null,
    @SerialName("created_at") val createdAt: Double = 0.0,
    @SerialName("updated_at") val updatedAt: Double? = null,
)

@Serializable
data class ReportedDirectEndpoint(
    @SerialName("base_url") val baseURL: String,
    @SerialName("data_url") val dataURL: String? = null,
    val network: String? = null,
    @SerialName("relay_code") val relayCode: String? = null,
    @SerialName("tls_sha256") val tlsSHA256: String? = null,
)

@Serializable
data class HostEventLoopStall(
    @SerialName("duration_ms") val durationMs: Int = 0,
    @SerialName("load_average") val loadAverage: Double? = null,
    @SerialName("cpu_count") val cpuCount: Int = 0,
    @SerialName("recorded_at") val recordedAt: Double = 0.0,
)

@Serializable
data class ConnectionMetadata(
    @SerialName("direct_endpoints") val directEndpoints: List<ReportedDirectEndpoint>? = null,
    @SerialName("last_stall") val lastStall: HostEventLoopStall? = null,
    @SerialName("runtime_epoch") val runtimeEpoch: String? = null,
    @SerialName("backup_relay_enabled") val backupRelayEnabled: Boolean? = null,
)

@Serializable
data class AgentCapabilities(
    val features: Features = Features(),
    @SerialName("momo_connection") val momoConnection: ConnectionMetadata? = null,
) {
    @Serializable
    data class Features(
        @SerialName("run_submission") val runSubmission: Boolean? = null,
        @SerialName("run_status") val runStatus: Boolean? = null,
        @SerialName("run_stop") val runStop: Boolean? = null,
        @SerialName("session_resources") val sessionResources: Boolean? = null,
        @SerialName("runs_idempotency") val runsIdempotency: Idempotency? = null,
        @SerialName("conversation_events") val conversationEvents: Boolean? = null,
        @SerialName("domain_events") val domainEvents: Boolean? = null,
        @SerialName("message_streaming") val messageStreaming: Boolean? = null,
        @SerialName("chat_feedback") val chatFeedback: Boolean? = null,
    )

    @Serializable
    data class Idempotency(
        val supported: Boolean? = null,
        val durable: Boolean? = null,
        @SerialName("retention_seconds") val retentionSeconds: Int? = null,
    )
}

@Serializable
data class ContextStatus(
    @SerialName("workspace_id") val workspaceID: String = "",
    @SerialName("source_sync") val sourceSync: Boolean = false,
    @SerialName("memory_writer") val memoryWriter: String = "",
)

@Serializable
data class ContextMemory(
    val id: String,
    val text: String,
    val kind: String = "note",
    val basis: String = "",
    val status: String = "",
    val revision: Long = 0,
    val evidence: List<Evidence> = emptyList(),
    val path: String? = null,
) {
    @Serializable
    data class Evidence(
        @SerialName("source_id") val sourceID: String = "",
        @SerialName("source_revision") val sourceRevision: String = "",
        val quote: String = "",
        @SerialName("recorded_at") val recordedAt: Double? = null,
    )
}

@Serializable
data class MemoryPage(
    @SerialName("workspace_id") val workspaceID: String? = null,
    val revision: Long = 0,
    @SerialName("base_revision") val baseRevision: Long? = null,
    @SerialName("removed_ids") val removedIDs: List<String>? = null,
    val items: List<ContextMemory> = emptyList(),
    @SerialName("next_cursor") val nextCursor: String? = null,
)

@Serializable
data class ContextEventChapter(
    val at: Double = 0.0,
    val title: String = "",
)

@Serializable
data class ContextWindow(
    val id: String,
    @SerialName("source_id") val sourceID: String = "",
    @SerialName("source_revision") val sourceRevision: String = "",
    @SerialName("first_span_id") val firstSpanID: String? = null,
    @SerialName("recorded_at") val recordedAt: Double? = null,
    @SerialName("end_at") val endAt: Double? = null,
    @SerialName("natural_day") val naturalDay: String? = null,
    @SerialName("timezone_offset") val timezoneOffset: Int? = null,
    @SerialName("date_evidence") val dateEvidence: String? = null,
    val offset: Int = 0,
    val end: Int = 0,
    @SerialName("total_characters") val totalCharacters: Int = 0,
    val preview: String? = null,
    val summary: String? = null,
    val scene: String? = null,
    val chapters: List<ContextEventChapter> = emptyList(),
)

@Serializable
data class ContextSource(
    val id: String,
    val revision: String = "",
    @SerialName("events_hash") val eventsHash: String? = null,
    @SerialName("recorded_at") val recordedAt: Double? = null,
    @SerialName("total_characters") val totalCharacters: Int = 0,
    val summary: String? = null,
    val preview: String? = null,
    @SerialName("recorded_summary") val recordedSummary: String? = null,
    val windows: List<ContextWindow> = emptyList(),
)

@Serializable
data class RecordingSearchResponse(val matches: List<RecordingMatch>)

@Serializable
data class RecordingMatch(
    @SerialName("source_id") val sourceID: String,
    @SerialName("source_revision") val sourceRevision: String,
    @SerialName("span_id") val spanID: String,
    @SerialName("source_offset") val offset: Int,
    @SerialName("source_end") val end: Int,
    @SerialName("recorded_at") val recordedAt: Double? = null,
    val speaker: String? = null,
    val text: String,
)

@Serializable
data class ContextSpan(
    val id: String,
    @SerialName("recorded_at") val recordedAt: Double? = null,
    @SerialName("end_at") val endAt: Double? = null,
    @SerialName("timezone_offset") val timezoneOffset: Int? = null,
    val text: String = "",
    @SerialName("citation_url") val citationURL: String? = null,
    @SerialName("is_owner") val isOwner: Boolean? = null,
    val speaker: String? = null,
    @SerialName("speaker_inferred_by_dream") val speakerInferredByDream: Boolean? = null,
    @SerialName("speaker_attribution_excluded") val speakerAttributionExcluded: Boolean? = null,
    @SerialName("cluster_key") val clusterKey: String? = null,
    @SerialName("voice_profile_id") val voiceProfileID: String? = null,
)

@Serializable
data class SourcePage(
    val revision: Long = 0,
    val items: List<ContextSource> = emptyList(),
    @SerialName("next_cursor") val nextCursor: String? = null,
)

@Serializable
data class SourceTextPage(
    @SerialName("source_id") val sourceID: String = "",
    @SerialName("source_revision") val sourceRevision: String = "",
    @SerialName("text_sha256") val textSHA256: String = "",
    val text: String = "",
    val offset: Int = 0,
    val end: Int = 0,
    @SerialName("total_characters") val totalCharacters: Int = 0,
    val truncated: Boolean = false,
    @SerialName("next_offset") val nextOffset: Int? = null,
    val spans: List<ContextSpan> = emptyList(),
)

@Serializable
data class PairRequestBody(
    @SerialName("invitation_id") val invitationID: String,
    val name: String,
)

@Serializable
data class MessageBody(
    @SerialName("operation_id") val operationID: String,
    val content: String,
    val intent: String = "new",
    @SerialName("target_run_id") val targetRunID: String? = null,
    @SerialName("execution_generation") val executionGeneration: Int? = null,
    @SerialName("work_id") val workID: String? = null,
    val attachments: List<AgentAttachment>? = null,
    @SerialName("reply_to") val replyTo: ChatReplyReference? = null,
)

@Serializable
data class RevokeResponse(val revoked: Boolean = false)

@Serializable
data class DesktopStatus(
    val approved: Boolean = false,
    val screen: Boolean = false,
    val input: Boolean = false,
    val owner: String = "",
    val active: Boolean = false,
    val epoch: Int = 0,
    val session: String? = null,
    @SerialName("input_sequence") val inputSequence: Int? = null,
    @SerialName("preview_stream") val previewStream: Boolean? = null,
)

@Serializable
data class DesktopInputEvent(
    val kind: String,
    val x: Double? = null,
    val y: Double? = null,
    @SerialName("to_x") val toX: Double? = null,
    @SerialName("to_y") val toY: Double? = null,
    val delta: Int? = null,
    @SerialName("delta_x") val deltaX: Int? = null,
    val text: String? = null,
    val key: String? = null,
    val modifiers: List<String>? = null,
    val button: String? = null,
    val sequence: Int? = null,
    @SerialName("click_count") val clickCount: Int? = null,
)

data class DesktopPicture(
    val jpeg: ByteArray,
    val streamID: String,
    val sequence: Int,
)

@Serializable
data class DesktopControlBody(
    val session: String? = null,
    @SerialName("request_id") val requestID: String? = null,
)

@Serializable
data class DesktopInputBody(
    val session: String,
    @SerialName("event_id") val eventID: String,
    val event: DesktopInputEvent,
)

@Serializable
data class DesktopFrameReceipt(
    @SerialName("stream_id") val streamID: String,
    val sequence: Int,
)

// ── Today / Briefing / Todos / Interest Reading ───────────────────────────────

@Serializable
data class TodayEditionSummary(
    val day: String,
    @SerialName("has_briefing") val hasBriefing: Boolean = false,
    @SerialName("reading_count") val readingCount: Int = 0,
    val preview: String = "",
    @SerialName("generated_at") val generatedAt: Double? = null,
)

@Serializable
data class InterestReadingItem(
    val id: String,
    val day: String = "",
    val title: String = "",
    val source: String = "",
    val url: String = "",
    val hook: String = "",
    val reason: String = "",
    val minutes: Int? = null,
    @SerialName("topic_slug") val topicSlug: String = "",
    val angle: String = "",
    @SerialName("image_file") val imageFile: String? = null,
    @SerialName("image_is_title_card") val imageIsTitleCard: Boolean = false,
    val opened: Boolean = false,
    val saved: Boolean = false,
)

@Serializable
data class InterestReadingFeed(
    val day: String = "",
    val status: String = "idle",
    @SerialName("generated_at") val generatedAt: Double? = null,
    val items: List<InterestReadingItem> = emptyList(),
    val generating: Boolean = false,
)

@Serializable
data class TodayTodoItem(
    val id: String,
    val day: String = "",
    val category: String = "work",
    val title: String = "",
    val detail: String = "",
    val due: String = "",
    val source: String = "",
    val status: String = "suggested",
    val completed: Boolean = false,
    val origin: String = "auto",
    @SerialName("origin_day") val originDay: String = "",
    @SerialName("carried_days") val carriedDays: Int = 0,
    @SerialName("completion_hint") val completionHint: String = "",
)

@Serializable
data class TodayEdition(
    val day: String = "",
    @SerialName("briefing_markdown") val briefingMarkdown: String? = null,
    @SerialName("briefing_generated_at") val briefingGeneratedAt: Double? = null,
    @SerialName("todos_updated_at") val todosUpdatedAt: Double? = null,
    @SerialName("updated_at") val updatedAt: Double? = null,
    val reading: InterestReadingFeed = InterestReadingFeed(),
    val todos: List<TodayTodoItem> = emptyList(),
    @SerialName("todos_generating") val todosGenerating: Boolean = false,
    @SerialName("available_days") val availableDays: List<String> = emptyList(),
    @SerialName("edition_summaries") val editionSummaries: List<TodayEditionSummary> = emptyList(),
)

@Serializable
data class TodayEditionsResponse(
    val editions: List<TodayEditionSummary> = emptyList(),
)

@Serializable
data class BriefingRegenerateBody(val silent: Boolean = true)

@Serializable
data class BriefingRegenerateResponse(
    val ok: Boolean = false,
    val day: String = "",
    @SerialName("briefing_markdown") val briefingMarkdown: String? = null,
    val error: String? = null,
)

@Serializable
data class TodayTodoActionBody(
    val day: String? = null,
    val id: String,
    val completed: Boolean? = null,
)

@Serializable
data class TodayTodoAddBody(
    val day: String? = null,
    val category: String,
    val title: String,
    val detail: String? = null,
    val due: String? = null,
)

@Serializable
data class TodayTodoResponse(
    val ok: Boolean = false,
    val item: TodayTodoItem? = null,
)

@Serializable
data class TodayTodoDismissResponse(val ok: Boolean = false)

@Serializable
data class TodayRefreshBody(
    val day: String? = null,
    val wait: Boolean = false,
)

@Serializable
data class TodayTodosRefreshResponse(
    val ok: Boolean = false,
    val day: String = "",
    val todos: List<TodayTodoItem> = emptyList(),
    @SerialName("todos_generating") val todosGenerating: Boolean = false,
)

@Serializable
data class InterestReadingRefreshResponse(
    val ok: Boolean = false,
    val day: String = "",
    val status: String = "idle",
    @SerialName("generated_at") val generatedAt: Double? = null,
    val items: List<InterestReadingItem> = emptyList(),
    val generating: Boolean = false,
)

@Serializable
data class InterestReadingFeedbackBody(
    val day: String? = null,
    @SerialName("item_id") val itemID: String? = null,
    val title: String? = null,
    val url: String? = null,
    @SerialName("topic_slug") val topicSlug: String? = null,
    val action: String,
)

@Serializable
data class InterestReadingFeedbackResponse(
    val ok: Boolean = false,
    val day: String = "",
    @SerialName("item_id") val itemID: String = "",
    val action: String = "",
    @SerialName("recorded_at") val recordedAt: Double? = null,
)

// ── Life Illustrations ────────────────────────────────────────────────────────

@Serializable
data class LifeIllustrationSettings(
    val enabled: Boolean = false,
    @SerialName("interval_hours") val intervalHours: Int = 3,
    @SerialName("updated_at") val updatedAt: Double = 0.0,
    val provider: String? = null,
    val supported: Boolean = false,
    @SerialName("service_status") val serviceStatus: String = "unavailable",
    @SerialName("day_start_hour") val dayStartHour: Int = 0,
    @SerialName("pending_count") val pendingCount: Int = 0,
    @SerialName("needs_review_count") val needsReviewCount: Int = 0,
    @SerialName("retryable_count") val retryableCount: Int = 0,
)

@Serializable
data class LifeIllustrationSettingsUpdate(
    val enabled: Boolean? = null,
    @SerialName("interval_hours") val intervalHours: Int? = null,
)

@Serializable
data class LifeIllustrationRoutePoint(
    val latitude: Double,
    val longitude: Double,
    val timestamp: Double,
    @SerialName("end_timestamp") val endTimestamp: Double? = null,
    val kind: String = "visit",
    val title: String? = null,
)

@Serializable
data class LifeIllustrationSourceAnchor(
    val day: String,
    @SerialName("recorded_at") val recordedAt: Double,
    @SerialName("timezone_offset") val timezoneOffset: Int = 0,
    @SerialName("source_id") val sourceID: String? = null,
    @SerialName("span_id") val spanID: String? = null,
    @SerialName("date_evidence") val dateEvidence: String? = null,
)

@Serializable
data class LifeIllustrationItem(
    val id: String,
    val deleted: Boolean = false,
    @SerialName("window_start") val windowStart: Double = 0.0,
    @SerialName("window_end") val windowEnd: Double = 0.0,
    @SerialName("logical_day") val logicalDay: String = "",
    @SerialName("source_days") val sourceDays: List<String> = emptyList(),
    @SerialName("source_anchors") val sourceAnchors: List<LifeIllustrationSourceAnchor> = emptyList(),
    val timezone: String = "",
    val place: String? = null,
    val summary: String? = null,
    val latitude: Double? = null,
    val longitude: Double? = null,
    @SerialName("place_start") val placeStart: Double? = null,
    @SerialName("place_end") val placeEnd: Double? = null,
    @SerialName("route_points") val routePoints: List<LifeIllustrationRoutePoint> = emptyList(),
    @SerialName("asset_sha256") val assetSHA256: String = "",
    @SerialName("thumbnail_sha256") val thumbnailSHA256: String = "",
    val width: Int = 0,
    val height: Int = 0,
    @SerialName("source_ids") val sourceIDs: List<String> = emptyList(),
    @SerialName("created_at") val createdAt: Double = 0.0,
    @SerialName("updated_at") val updatedAt: Double = 0.0,
)

@Serializable
data class LifeIllustrationManifest(
    val items: List<LifeIllustrationItem> = emptyList(),
    @SerialName("next_cursor") val nextCursor: String = "0",
    @SerialName("has_more") val hasMore: Boolean = false,
)

@Serializable
data class LifeIllustrationDeleteBody(val id: String)

// ── Speech Dictation, Audio Playback & Memory Actions ─────────────────────────

@Serializable
data class DictationResponse(
    val text: String = "",
    @SerialName("duration_sec") val durationSec: Double = 0.0,
    @SerialName("elapsed_sec") val elapsedSec: Double = 0.0,
)

@Serializable
data class AudioChunkInfo(
    @SerialName("chunk_id") val chunkID: String,
    @SerialName("chunk_seq") val chunkSeq: Int = 0,
    @SerialName("recorded_at") val recordedAt: Double = 0.0,
    @SerialName("duration_sec") val durationSec: Double = 0.0,
    @SerialName("end_at") val endAt: Double = 0.0,
    val codec: String = "aac",
    @SerialName("byte_size") val byteSize: Int = 0,
    val exists: Boolean = true,
)

@Serializable
data class SourceAudioChunksResponse(
    @SerialName("source_id") val sourceID: String = "",
    val chunks: List<AudioChunkInfo> = emptyList(),
)

@Serializable
data class MemoryForgetBody(
    val id: String,
    @SerialName("operation_id") val operationID: String,
    @SerialName("base_revision") val baseRevision: Long,
)

@Serializable
data class MemoryForgetResponse(
    val id: String = "",
    val status: String = "",
)

@Serializable
data class MemoryDreamResponse(
    @SerialName("job_id") val jobID: String = "",
    val state: String = "",
    val enqueued: Boolean = false,
)

// ── Mac CoreML Audio Upload, Transcription Status, Summaries & Desktop v2 ────

@Serializable
data class AudioChunkUploadMeta(
    @SerialName("chunk_id") val chunkID: String,
    @SerialName("library_id") val libraryID: String,
    @SerialName("session_id") val sessionID: String,
    @SerialName("device_id") val deviceID: String,
    @SerialName("chunk_seq") val chunkSeq: Int,
    @SerialName("recorded_at") val recordedAt: Double,
    @SerialName("duration_sec") val durationSec: Double,
    @SerialName("timezone_offset") val timezoneOffset: Int,
    @SerialName("source_kind") val sourceKind: String = "phone",
    val codec: String = "aac",
    @SerialName("sample_rate") val sampleRate: Int = 16_000,
    val sha256: String,
    @SerialName("byte_size") val byteSize: Int? = null,
)

@Serializable
data class AudioChunkUploadResponse(
    val accepted: Boolean = false,
    val deduplicated: Boolean = false,
    val repaired: Boolean = false,
    @SerialName("chunk_id") val chunkID: String = "",
    @SerialName("source_id") val sourceID: String = "",
    val sha256: String = "",
    @SerialName("transcription_status") val transcriptionStatus: String = "pending",
)

@Serializable
data class AudioChunkBatchManifest(
    val chunks: List<AudioChunkUploadMeta>,
)

@Serializable
data class AudioChunkBatchResultItem(
    val accepted: Boolean = false,
    val deduplicated: Boolean? = null,
    @SerialName("chunk_id") val chunkID: String = "",
    @SerialName("source_id") val sourceID: String? = null,
    val sha256: String? = null,
    @SerialName("transcription_status") val transcriptionStatus: String? = null,
    val status: Int? = null,
    val error: String? = null,
)

@Serializable
data class AudioChunkBatchResponse(
    val results: List<AudioChunkBatchResultItem> = emptyList(),
)

@Serializable
data class AudioChunkBatchStatusRequest(
    @SerialName("chunk_ids") val chunkIDs: List<String>,
    @SerialName("verify_files") val verifyFiles: Boolean = false,
)

@Serializable
data class AudioChunkStatusEntry(
    val uploaded: Boolean = false,
    @SerialName("verified_source_id") val verifiedSourceID: String? = null,
    val sha256: String? = null,
    @SerialName("vad_status") val vadStatus: String? = null,
    @SerialName("transcription_status") val transcriptionStatus: String? = null,
    @SerialName("speech_seconds") val speechSeconds: Double? = null,
    val error: String? = null,
)

@Serializable
data class AudioChunkBatchStatusResponse(
    val statuses: Map<String, AudioChunkStatusEntry> = emptyMap(),
    @SerialName("files_verified") val filesVerified: Boolean = false,
)

@Serializable
data class TranscriptionQueueStats(
    val pending: Int = 0,
    val processing: Int = 0,
    val done: Int = 0,
    val silent: Int = 0,
    val failed: Int = 0,
)

@Serializable
data class MacSpeechSettings(
    val enabled: Boolean = true,
    val paused: Boolean = false,
    @SerialName("vad_threshold") val vadThreshold: Double = 0.45,
    @SerialName("speaker_lock_threshold") val speakerLockThreshold: Double = 0.56,
    @SerialName("speaker_lock_margin") val speakerLockMargin: Double = 0.08,
    @SerialName("window_max_seconds") val windowMaxSeconds: Int = 180,
    @SerialName("window_flush_silence_seconds") val windowFlushSilenceSeconds: Int = 12,
    @SerialName("language_hint") val languageHint: String = "auto",
    @SerialName("custom_hotwords") val customHotwords: List<String> = emptyList(),
    @SerialName("audio_retention_days") val audioRetentionDays: Int = 30,
    @SerialName("audio_max_gb") val audioMaxGb: Double = 10.0,
    @SerialName("auto_enroll_from_confirm") val autoEnrollFromConfirm: Boolean = true,
)

@Serializable
data class TranscriptionStorageStats(
    @SerialName("chunk_count") val chunkCount: Int = 0,
    @SerialName("total_bytes") val totalBytes: Long = 0L,
    @SerialName("total_mb") val totalMb: Double = 0.0,
)

@Serializable
data class TranscriptionEngineHealth(
    val reachable: Boolean? = null,
    @SerialName("silero_available") val sileroAvailable: Boolean? = null,
    @SerialName("moss_available") val mossAvailable: Boolean? = null,
    @SerialName("redimnet_available") val redimnetAvailable: Boolean? = null,
    @SerialName("moss_loaded") val mossLoaded: Boolean? = null,
    @SerialName("redimnet_loaded") val redimnetLoaded: Boolean? = null,
    @SerialName("thermal_state") val thermalState: String? = null,
    val error: String? = null,
)

@Serializable
data class TranscriptionStatusResponse(
    val settings: MacSpeechSettings = MacSpeechSettings(),
    val queue: TranscriptionQueueStats = TranscriptionQueueStats(),
    val storage: TranscriptionStorageStats = TranscriptionStorageStats(),
    val engine: TranscriptionEngineHealth? = null,
    @SerialName("voiceprint_count") val voiceprintCount: Int = 0,
)

@Serializable
internal data class RetranscribeResponse(@SerialName("requeued_chunks") val requeuedChunks: Int)

@Serializable
data class RetranscribeRequest(
    @SerialName("source_id") val sourceID: String,
    @SerialName("only_failed") val onlyFailed: Boolean = true,
)

@Serializable
data class SummaryCreateRequest(
    @SerialName("library_id") val libraryID: String,
    @SerialName("window_id") val windowID: String,
    val revision: String,
    val text: String,
    @SerialName("user_requested") val userRequested: Boolean = true,
    @SerialName("session_id") val sessionID: String? = null,
    @SerialName("first_span_id") val firstSpanID: String? = null,
    @SerialName("window_end_at") val windowEndAt: Double? = null,
)

@Serializable
data class RemoteSummaryReceipt(
    val id: String = "",
    val revision: String = "",
    val state: String = "",
    val text: String? = null,
    val error: String? = null,
    @SerialName("retry_at") val retryAt: Double? = null,
)

@Serializable
data class DesktopVideoSignal(
    val version: Int = 1,
    val nonce: String,
    val sdp: String,
)

// ── Run Interactive Controls & Summary Lookup ────────────────────────────────

@Serializable
data class ControlApprovalBody(
    @SerialName("request_id") val requestID: String,
    @SerialName("execution_generation") val executionGeneration: Int,
    val choice: String,
)

@Serializable
data class ControlClarifyBody(
    @SerialName("request_id") val requestID: String,
    @SerialName("execution_generation") val executionGeneration: Int,
    val answer: String,
)

@Serializable
data class ResolveUnknownBody(
    @SerialName("admission_id") val admissionID: String,
    @SerialName("execution_generation") val executionGeneration: Int,
)

@Serializable
data class WorkReportRetryBody(
    @SerialName("operation_id") val operationID: String,
)

@Serializable
data class SummaryLookupRequest(
    @SerialName("library_id") val libraryID: String,
    val revisions: Map<String, String>,
)

@Serializable
data class CompletedRecordingSummary(
    val id: String = "",
    val text: String = "",
    val finished: Double? = null,
    @SerialName("session_id") val sessionID: String? = null,
    @SerialName("first_span_id") val firstSpanID: String? = null,
    @SerialName("window_id") val windowID: String? = null,
    @SerialName("window_end_at") val windowEndAt: Double? = null,
)

// ── Voiceprints & Speaker Attribution ────────────────────────────────────────

@Serializable
data class VoiceprintSample(
    val id: String,
    @SerialName("source_kind") val sourceKind: String = "",
    @SerialName("source_device") val sourceDevice: String = "",
    @SerialName("clean_seconds") val cleanSeconds: Double = 0.0,
    @SerialName("snr_db") val snrDb: Double = 0.0,
    @SerialName("has_clip") val hasClip: Boolean = false,
    @SerialName("origin_source_id") val originSourceID: String? = null,
    @SerialName("origin_span_id") val originSpanID: String? = null,
    @SerialName("created_at") val createdAt: Double = 0.0,
)

@Serializable
data class VoiceprintProfile(
    val id: String,
    val name: String,
    @SerialName("is_owner") val isOwner: Boolean = false,
    val aliases: List<String> = emptyList(),
    @SerialName("memory_file") val memoryFile: String? = null,
    val notes: String = "",
    @SerialName("sample_count") val sampleCount: Int = 0,
    @SerialName("total_clean_seconds") val totalCleanSeconds: Double = 0.0,
    @SerialName("rejection_count") val rejectionCount: Int = 0,
    @SerialName("created_at") val createdAt: Double = 0.0,
    @SerialName("updated_at") val updatedAt: Double = 0.0,
    val samples: List<VoiceprintSample> = emptyList(),
)

@Serializable
data class VoiceprintProfilesResponse(
    val profiles: List<VoiceprintProfile> = emptyList(),
)

@Serializable
data class VoiceprintCreateUpdateBody(
    val name: String,
    @SerialName("is_owner") val isOwner: Boolean = false,
    val aliases: List<String> = emptyList(),
    @SerialName("memory_file") val memoryFile: String? = null,
    val notes: String = "",
)

@Serializable
data class VoiceprintRematchSummary(
    @SerialName("scanned_clusters") val scannedClusters: Int = 0,
    @SerialName("updated_clusters") val updatedClusters: Int = 0,
    @SerialName("updated_spans") val updatedSpans: Int = 0,
    @SerialName("touched_sources") val touchedSources: List<String> = emptyList(),
    @SerialName("elapsed_ms") val elapsedMs: Double = 0.0,
)

@Serializable
data class VoiceprintSampleEnrollResponse(
    val quality: Quality = Quality(),
    val rematch: VoiceprintRematchSummary = VoiceprintRematchSummary(),
    val profile: VoiceprintProfile,
) {
    @Serializable
    data class Quality(
        @SerialName("clean_seconds") val cleanSeconds: Double? = null,
        @SerialName("snr_db") val snrDb: Double? = null,
        @SerialName("rms_db") val rmsDb: Double? = null,
    )
}

@Serializable
data class VoiceprintBindRequest(
    @SerialName("source_id") val sourceID: String,
    @SerialName("span_ids") val spanIDs: List<String>? = null,
    @SerialName("cluster_key") val clusterKey: String? = null,
    @SerialName("profile_id") val profileID: String? = null,
    @SerialName("target_name") val targetName: String? = null,
    @SerialName("is_owner") val isOwner: Boolean = false,
    @SerialName("enroll_voiceprint") val enrollVoiceprint: Boolean = false,
    @SerialName("rematch_history") val rematchHistory: Boolean = true,
    @SerialName("async_rematch") val asyncRematch: Boolean = false,
    val scope: String = "cluster",
)

@Serializable
data class VoiceprintBindResponse(
    val success: Boolean = false,
    @SerialName("source_id") val sourceID: String = "",
    @SerialName("profile_id") val profileID: String? = null,
    @SerialName("target_name") val targetName: String = "",
    @SerialName("is_owner") val isOwner: Boolean = false,
    @SerialName("enrolled_voiceprint") val enrolledVoiceprint: Boolean = false,
    @SerialName("enrolled_samples") val enrolledSamples: Int = 0,
    @SerialName("updated_span_count") val updatedSpanCount: Int = 0,
)

@Serializable
data class VoiceprintRejectRequest(
    @SerialName("source_id") val sourceID: String,
    @SerialName("profile_id") val profileID: String? = null,
    @SerialName("speaker_name") val speakerName: String? = null,
    @SerialName("span_ids") val spanIDs: List<String>? = null,
    @SerialName("cluster_key") val clusterKey: String? = null,
)

@Serializable
data class VoiceprintRejectResponse(
    val success: Boolean = false,
    @SerialName("profile_id") val profileID: String? = null,
    val speaker: String? = null,
    @SerialName("rejected_vectors") val rejectedVectors: Int = 0,
    @SerialName("affected_spans") val affectedSpans: Int = 0,
)

@Serializable
data class VoiceprintRematchRequest(
    @SerialName("profile_ids") val profileIDs: List<String>? = null,
)

@Serializable
data class SpeakersAckBody(val ids: List<String>)

// ── Connectors (Email / Feishu) & Device Telemetry ───────────────────────────

@Serializable
data class ConnectorsStatusSnapshot(
    val connectors: ConnectorsBlock = ConnectorsBlock(),
) {
    @Serializable
    data class FeishuStatus(
        val enabled: Boolean = false,
        val connected: Boolean = false,
        val domain: String = "",
        @SerialName("app_id") val appID: String = "",
        @SerialName("has_secret") val hasSecret: Boolean = false,
        @SerialName("account_label") val accountLabel: String = "",
        @SerialName("last_synced") val lastSynced: Double? = null,
        @SerialName("last_error") val lastError: String? = null,
        @SerialName("item_count") val itemCount: Int = 0,
    )

    @Serializable
    data class EmailStatus(
        val enabled: Boolean = false,
        val connected: Boolean = false,
        val provider: String = "",
        val pending: Boolean = false,
        @SerialName("has_api_key") val hasApiKey: Boolean = false,
        @SerialName("needs_reconnect") val needsReconnect: Boolean = false,
        @SerialName("account_label") val accountLabel: String = "",
        @SerialName("last_synced") val lastSynced: Double? = null,
        @SerialName("last_error") val lastError: String? = null,
        @SerialName("item_count") val itemCount: Int = 0,
    )

    @Serializable
    data class ConnectorsBlock(
        val feishu: FeishuStatus = FeishuStatus(),
        val email: EmailStatus = EmailStatus(),
    )
}

@Serializable
data class EmailConnectorOAuthStartResponse(
    @SerialName("authorize_url") val authorizeURL: String = "",
)

@Serializable
data class EmailConnectorOAuthCheck(
    val connected: Boolean = false,
    val pending: Boolean = false,
    @SerialName("new_connection") val newConnection: Boolean? = null,
)

@Serializable
data class ConnectorSyncResponse(
    val results: Map<String, Entry> = emptyMap(),
) {
    @Serializable
    data class Entry(val error: String? = null)
}

@Serializable
data class ConnectorDisconnectBody(
    val connector: String,
    @SerialName("clear_data") val clearData: Boolean = false,
)

@Serializable
data class DeviceTelemetrySnapshot(
    @SerialName("device_id") val deviceID: String,
    val revision: Long,
    val state: String,
    @SerialName("observed_at") val observedAt: Double,
    val timezone: String,
    @SerialName("app_version") val appVersion: String = com.momoagent.android.BuildConfig.VERSION_NAME,
    val phone: PhoneTelemetry? = null,
) {
    @Serializable
    data class AudioRoute(
        @SerialName("port_type") val portType: String,
        @SerialName("port_name") val portName: String,
    )

    @Serializable
    data class PhoneTelemetry(
        @SerialName("battery_level") val batteryLevel: Double? = null,
        @SerialName("battery_state") val batteryState: String = "unknown",
        @SerialName("low_power_mode") val lowPowerMode: Boolean = false,
        @SerialName("thermal_state") val thermalState: Int = 0,
        @SerialName("free_storage_bytes") val freeStorageBytes: Long? = null,
        @SerialName("audio_route") val audioRoute: AudioRoute? = null,
    )
}

@Serializable
data class DeviceTelemetryReceipt(
    @SerialName("device_id") val deviceID: String = "",
    val revision: Long = 0L,
)
