package com.momoagent.android.remote

import com.momoagent.android.data.ChatChoiceState
import com.momoagent.android.data.ChatReplyReference
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject

/** Wire format consumed by the iPhone v0.8.38 Web renderer copied into assets/chat. */
@Serializable
data class ChatRenderPayload(
    val sessionID: String,
    val locale: String,
    val messages: List<RenderMessage>,
    val busy: Boolean,
    val stopped: Boolean = false,
    val canRegenerate: Boolean = false,
    val contextState: String = "idle",
    val waitingForReply: Boolean? = null,
    val focus: RenderFocus? = null,
    val firstUnreadMessageID: String? = null,
    val chatEntryReady: Boolean = true,
    val hasOlderMessages: Boolean = false,
    val loadingOlderMessages: Boolean = false,
    val olderMessagesError: String? = null,
    val messageFeedback: Map<String, String> = emptyMap(),
    val choiceStates: Map<String, ChatChoiceState> = emptyMap(),
    val chatFeedbackSupported: Boolean = true,
    val feedbackSyncEpoch: Int = 0,
    val readingPosition: JsonObject? = null,
    val appearance: RenderAppearance,
)

@Serializable
data class RenderFocus(
    val requestID: String,
    val messageID: String,
)

@Serializable
data class RenderAppearance(
    val dark: Boolean,
    val reduceMotion: Boolean,
    val scale: Double,
    val headerInset: Double = 0.0,
    val platform: String = "android",
)

@Serializable
data class RenderMessage(
    val id: String,
    val turnID: String,
    val role: String,
    val state: String,
    val blocks: List<RenderBlock>,
    val canonicalMessageID: String? = null,
    val replyTo: ChatReplyReference? = null,
    val sentAtMs: Double? = null,
    val delivery: String? = null,
    val deliveryError: String? = null,
    val deliveryAction: String? = null,
    val reaction: String? = null,
)

@Serializable
data class RenderHtmlPreview(
    val badge: String? = null,
    val heading: String? = null,
    val summary: String? = null,
    val actions: List<String>? = null,
    val isStory: Boolean? = null,
    val inlineHTML: String? = null,
)

@Serializable
data class RenderBlock(
    val id: String,
    val type: String,
    val text: String? = null,
    val redacted: Boolean? = null,
    val tool: RenderTool? = null,
    val name: String? = null,
    val preview: String? = null,
    val kind: String? = null,
    val format: String? = null,
    val size: String? = null,
    @SerialName("attachmentID") val attachmentID: String? = null,
    val mediaType: String? = null,
    val cardKind: String? = null,
    val title: String? = null,
    val excerpt: String? = null,
    val duration: String? = null,
    val aspectRatio: Double? = null,
    val htmlPreview: RenderHtmlPreview? = null,
    val isGenerating: Boolean? = null,
)

@Serializable
data class RenderTool(
    val id: String,
    val name: String,
    val input: String = "{}",
    val output: String? = null,
    val state: String = "running",
)
