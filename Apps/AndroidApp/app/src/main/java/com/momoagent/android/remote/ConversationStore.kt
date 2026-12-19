package com.momoagent.android.remote

import com.momoagent.android.R
import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentAttachment
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentControl
import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.AgentRun
import com.momoagent.android.data.AgentRunEvent
import com.momoagent.android.data.ConnectionMetadata
import com.momoagent.android.data.ConnectionRouteCatalog
import com.momoagent.android.data.ChatChoiceState
import com.momoagent.android.data.ChoiceRespondBody
import com.momoagent.android.data.ConversationEvent
import com.momoagent.android.data.ConversationMessage
import com.momoagent.android.data.ConversationWork
import com.momoagent.android.data.ConversationWorkDetail
import com.momoagent.android.data.ConversationWorkOverview
import com.momoagent.android.data.HostEventLoopStall
import com.momoagent.android.data.ProviderServiceNotice
import com.momoagent.android.data.normalizeMessageReaction
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID
import kotlin.math.min
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject

internal fun AgentConnection.learnedRoutes(meta: ConnectionMetadata): AgentConnection? {
    if (meta.directEndpoints.isNullOrEmpty() && meta.backupRelayEnabled != false) return null
    val catalog = ConnectionRouteCatalog(primaryRoute() ?: return null, alternateRoutes.orEmpty())
    if (!catalog.learn(meta.directEndpoints.orEmpty(), meta.backupRelayEnabled)) return null
    return copy(alternateRoutes = catalog.alternates())
}

enum class ConnectionState { Connecting, Ready, Retrying, AuthenticationRequired, Unavailable }

@kotlinx.serialization.Serializable
data class OutgoingMessage(
    val operationID: String,
    val content: String,
    val attachments: List<AgentAttachment>,
    val createdAt: Double = System.currentTimeMillis() / 1_000.0,
    val afterMessageSeq: Int? = null,
    val runID: String? = null,
    val failed: Boolean = false,
    val failure: String? = null,
    val retryOnReconnect: Boolean = false,
)

data class ConversationState(
    val conversationID: String = "",
    val messages: List<ConversationMessage> = emptyList(),
    val outgoing: List<OutgoingMessage> = emptyList(),
    val runs: Map<String, AgentRun> = emptyMap(),
    val streaming: Map<String, String> = emptyMap(),
    val streamingTools: Map<String, List<RenderTool>> = emptyMap(),
    val controlsInFlight: Set<String> = emptySet(),
    val works: List<ConversationWork> = emptyList(),
    val workOverview: ConversationWorkOverview? = null,
    val workOverviewLoading: Boolean = false,
    val workDetail: ConversationWorkDetail? = null,
    val workDetailLoading: Boolean = false,
    val workDetailError: Int? = null,
    val messageStates: Map<String, String> = emptyMap(),
    val messageFeedback: Map<String, String> = emptyMap(),
    val choiceStates: Map<String, ChatChoiceState> = emptyMap(),
    val chatFeedbackSupported: Boolean = true,
    val feedbackSyncEpoch: Int = 0,
    val providerNotice: ProviderServiceNotice? = null,
    val cursor: Int = 0,
    val olderMessagesBefore: Int? = null,
    val loadingOlderMessages: Boolean = false,
    val olderMessagesError: Int? = null,
    val chatMode: String = "standard",
    val chatModeSupported: Boolean = true,
    val dictating: Boolean = false,
    val loading: Boolean = true,
    val failure: Int? = null,
    val connection: ConnectionState = ConnectionState.Connecting,
    val draft: String = "",
    val attachments: List<AgentAttachment> = emptyList(),
    val recordingReferenceFailure: Boolean = false,
    val runtimeEpoch: String? = null,
    val lastStall: HostEventLoopStall? = null,
) {
    val hasOlderMessages: Boolean
        get() = olderMessagesBefore != null

    val busy: Boolean
        get() = runs.values.any { !it.isTerminal } ||
            outgoing.any { !it.failed && it.runID == null }
}

/**
 * Mirrors the iPhone RemoteTaskStore contract against Mac v0.8.38:
 * snapshot + `domains=1` SSE subscription, older-message pagination, read cursors,
 * optimistic sends, `momo-choices` quick replies, works overview/detail/cancel,
 * chat mode, and Mac CoreML voice dictation.
 */
class ConversationStore(
    private val api: AgentApi,
    private val scope: CoroutineScope,
    connection: AgentConnection,
    private val credential: String,
    private val loadReadingPosition: () -> String?,
    private val saveReadingPosition: (String?) -> Unit,
    private val pendingSends: () -> List<String> = { emptyList() },
    private val checkpointSend: (String, String?) -> Unit = { _, _ -> },
    private val onDomainInvalidation: ((String) -> Unit)? = null,
    private val onConnectionUpdated: ((AgentConnection) -> Unit)? = null,
    private val onFailoverRequested: (suspend () -> AgentConnection?)? = null,
) {
    @Volatile
    var connection: AgentConnection = connection
        private set

    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
        coerceInputValues = true
    }
    private val _state = MutableStateFlow(ConversationState())
    val state: StateFlow<ConversationState> = _state
    val screenState = state.map { it.copy(draft = "") }.distinctUntilChanged()
    val draft = state.map { it.draft }.distinctUntilChanged()

    private var job: Job? = null
    private var readSyncJob: Job? = null
    private var readingPositionSaveJob: Job? = null
    private var feedbackRefreshJob: Job? = null
    private var feedbackRefreshPending = false
    private var olderPageJob: Job? = null
    private var feedbackServerTs: Double? = null
    private var chatFeedbackCapabilityChecked = false
    private var feedbackMutationSeq = 0L
    private val pendingFeedbackMutations = mutableMapOf<String, Long>()
    private val pendingChoiceMutations = mutableMapOf<String, Long>()
    private var subscriptionStarted = false
    private var restoredOutbox = false
    private val enqueueMutex = Mutex()
    private var lastReportedReadSeq = 0
    private var lastRuntimeEpoch: String? = null
    private val dispatching = mutableSetOf<String>()
    @Volatile
    private var cachedReadingPositionLoaded = false
    @Volatile
    private var cachedReadingPosition: JsonObject? = null

    fun updateConnection(next: AgentConnection) {
        val routeChanged = next.baseURL != connection.baseURL || next.network != connection.network
        connection = next
        onConnectionUpdated?.invoke(next)
        if (routeChanged && job?.isActive == true) {
            stop()
            start()
        }
    }

    fun start() {
        if (job?.isActive == true) return
        job = scope.launch {
            if (!cachedReadingPositionLoaded) {
                val raw = withContext(Dispatchers.IO) { runCatching { loadReadingPosition() }.getOrNull() }
                cachedReadingPosition = raw?.let { runCatching { json.parseToJsonElement(it).jsonObject }.getOrNull() }
                cachedReadingPositionLoaded = true
            }
            if (!restoredOutbox) {
                try {
                    val saved = withContext(Dispatchers.IO) {
                        pendingSends().map { json.decodeFromString<OutgoingMessage>(it) }
                    }
                    _state.update { state ->
                        state.copy(outgoing = (state.outgoing + saved).distinctBy { it.operationID }.sortedBy { it.createdAt })
                    }
                    restoredOutbox = true
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    _state.update { it.copy(failure = friendlyError(error)) }
                    return@launch
                }
            }
            val reconnecting = chatFeedbackCapabilityChecked
            loadSnapshot()
            launch {
                // Route discovery still needs metadata when feedback support came from the snapshot.
                if (reconnecting || (feedbackServerTs != null && onConnectionUpdated != null)) {
                    probeCapabilitiesAndMode()
                } else {
                    probeMode()
                }
            }
            subscribeLoop()
        }
    }

    fun stop() {
        job?.cancel()
        job = null
        readSyncJob?.cancel()
        _state.update { it.copy(loadingOlderMessages = false) }
        feedbackRefreshJob?.cancel()
        feedbackRefreshJob = null
        feedbackRefreshPending = false
        olderPageJob?.cancel()
        olderPageJob = null
        subscriptionStarted = false
    }

    fun refresh() {
        if (job?.isActive != true) {
            start()
            return
        }
        scope.launch {
            loadSnapshot()
            probeCapabilitiesAndMode()
        }
    }

    fun newDesktopSession(context: android.content.Context? = null): DesktopStore =
        DesktopStore(api, { connection }, credential, context)

    fun setDraft(value: String) {
        _state.update { it.copy(draft = value) }
    }

    fun prefillDraft(value: String) {
        val trimmed = value.trim()
        if (trimmed.isEmpty()) return
        _state.update { current ->
            val next = if (current.draft.isBlank()) trimmed else "${current.draft.trimEnd()}\n$trimmed"
            current.copy(draft = next)
        }
    }

    fun addAttachment(value: AgentAttachment) {
        _state.update { current ->
            if (current.attachments.size >= 4) current
            else current.copy(attachments = current.attachments + value)
        }
    }

    fun removeAttachment(id: String) {
        _state.update { it.copy(attachments = it.attachments.filterNot { item -> item.id == id }) }
    }

    fun dismissProviderNotice() {
        _state.update { it.copy(providerNotice = null) }
    }

    fun dismissFailure() {
        _state.update { it.copy(failure = null) }
    }

    fun dismissHostStall() {
        _state.update { it.copy(lastStall = null) }
    }

    fun respondControl(run: AgentRun, control: AgentControl, answer: String) {
        val key = "${run.runID}:${control.promptID}"
        if (key in _state.value.controlsInFlight) return
        _state.update { it.copy(controlsInFlight = it.controlsInFlight + key, failure = null) }
        scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    api.respondControl(
                        connection = connection,
                        credential = credential,
                        runID = run.runID,
                        control = control,
                        executionGeneration = run.executionGeneration ?: 1,
                        answer = answer,
                    )
                }
                _state.update { current ->
                    val existing = current.runs[run.runID]
                    val updatedRuns = if (existing != null) {
                        val remaining = existing.pendingControls.orEmpty().filterNot { it.promptID == control.promptID }
                        current.runs + (run.runID to existing.copy(pendingControls = remaining.takeIf { it.isNotEmpty() }))
                    } else {
                        current.runs
                    }
                    current.copy(runs = updatedRuns, controlsInFlight = current.controlsInFlight - key)
                }
            } catch (error: CancellationException) {
                _state.update { it.copy(controlsInFlight = it.controlsInFlight - key) }
                throw error
            } catch (error: Exception) {
                _state.update {
                    it.copy(
                        controlsInFlight = it.controlsInFlight - key,
                        failure = friendlyError(error),
                    )
                }
            }
        }
    }

    fun resolveUnknown(run: AgentRun) {
        val admission = run.admissionID ?: return
        val generation = run.executionGeneration ?: return
        val key = "resolve:${run.runID}"
        if (key in _state.value.controlsInFlight) return
        _state.update { it.copy(controlsInFlight = it.controlsInFlight + key, failure = null) }
        scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    api.resolveUnknownRun(connection, credential, run.runID, admission, generation)
                }
                loadSnapshot()
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(failure = friendlyError(error)) }
            } finally {
                _state.update { it.copy(controlsInFlight = it.controlsInFlight - key) }
            }
        }
    }

    fun retryWorkReport(work: ConversationWork) {
        val key = "retry:${work.id}"
        if (key in _state.value.controlsInFlight) return
        _state.update { it.copy(controlsInFlight = it.controlsInFlight + key, failure = null) }
        scope.launch {
            try {
                val opID = UUID.randomUUID().toString().lowercase()
                withContext(Dispatchers.IO) {
                    api.retryWorkReport(connection, credential, work.id, opID)
                }
                loadWorksOverview()
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(failure = friendlyError(error)) }
            } finally {
                _state.update { it.copy(controlsInFlight = it.controlsInFlight - key) }
            }
        }
    }

    fun dismissRecordingReferenceFailure() {
        _state.update { it.copy(recordingReferenceFailure = false) }
    }

    /**
     * Replaces any previous recording reference while keeping the draft and other
     * attachments. Returns false when the attachment limit leaves no room.
     */
    fun setRecordingAttachment(attachment: AgentAttachment): Boolean {
        if (attachment.recording == null) return false
        val current = _state.value
        val others = current.attachments.filterNot { it.recording != null }
        if (others.size >= 4) return false
        _state.update {
            it.copy(
                attachments = others + attachment,
                recordingReferenceFailure = false,
            )
        }
        return true
    }

    /**
     * Restores the text and non-recording attachments from a failed message whose
     * recording reference changed, then removes the failed outbox row.
     */
    fun reselectRecording(operationID: String): Boolean {
        val failed = _state.value.outgoing.firstOrNull { it.operationID == operationID } ?: return false
        val isRefFailure = failed.failure?.contains("recording_reference_changed") == true
        if (!isRefFailure) return false
        scope.launch {
            withContext(Dispatchers.IO) { runCatching { checkpointSend(operationID, null) } }
        }
        val keptAttachments = failed.attachments.filterNot { it.recording != null }
        _state.update { current ->
            current.copy(
                outgoing = current.outgoing.filterNot { it.operationID == operationID },
                draft = if (current.draft.isBlank()) failed.content else current.draft,
                attachments = (current.attachments.filterNot { it.recording != null } + keptAttachments)
                    .distinctBy { it.id }
                    .take(4),
                recordingReferenceFailure = false,
            )
        }
        return true
    }

    fun send() {
        val current = _state.value
        val content = current.draft.trim()
        if (content.isEmpty() && current.attachments.isEmpty()) return
        enqueueMessage(content = content, attachments = current.attachments, clearDraftSnapshot = current.draft)
    }

    /** Submits a `momo-choices` quick reply as an independent message without touching the user's draft. */
    fun sendQuickReply(text: String) {
        val trimmed = text.trim()
        if (trimmed.isEmpty() || trimmed.length > 2_000) return
        enqueueMessage(content = trimmed, attachments = emptyList(), clearDraftSnapshot = null)
    }

    private fun enqueueMessage(
        content: String,
        attachments: List<AgentAttachment>,
        clearDraftSnapshot: String?,
    ) {
        scope.launch {
            enqueueMutex.withLock {
                val current = _state.value
                val operationID = UUID.randomUUID().toString().lowercase()
                val anchorSeq = current.messages.maxOfOrNull { it.seq }
                    ?: if (!current.loading) 0 else null
                val outgoing = OutgoingMessage(operationID, content, attachments, afterMessageSeq = anchorSeq)
                try {
                    withContext(Dispatchers.IO) { checkpointSend(operationID, json.encodeToString(outgoing)) }
                    _state.update { state ->
                        state.copy(
                            outgoing = (state.outgoing + outgoing).distinctBy { it.operationID },
                            draft = if (clearDraftSnapshot != null && state.draft == clearDraftSnapshot) "" else state.draft,
                            attachments = if (clearDraftSnapshot != null) {
                                state.attachments.filterNot { it in attachments }
                            } else {
                                state.attachments
                            },
                            failure = null,
                            recordingReferenceFailure = false,
                        )
                    }
                    dispatch(outgoing)
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    _state.update { it.copy(failure = friendlyError(error)) }
                }
            }
        }
    }

    fun retry(operationID: String) {
        val outgoing = _state.value.outgoing.firstOrNull { it.operationID == operationID } ?: return
        _state.update { current ->
            current.copy(
                outgoing = current.outgoing.map {
                    if (it.operationID == operationID) it.copy(failed = false, failure = null) else it
                },
                failure = null,
                recordingReferenceFailure = false,
            )
        }
        dispatch(outgoing.copy(failed = false, failure = null))
    }

    fun loadOlderMessages() = loadOlderPage()

    fun setMessageFeedback(messageID: String, reaction: String?) {
        val trimmedID = messageID.trim()
        if (trimmedID.isEmpty()) return
        if (chatFeedbackCapabilityChecked && !_state.value.chatFeedbackSupported) {
            _state.update { it.copy(feedbackSyncEpoch = it.feedbackSyncEpoch + 1) }
            return
        }
        val trimmedReaction = reaction?.trim().orEmpty()
        val normalized = if (trimmedReaction.isEmpty()) {
            null
        } else {
            normalizeMessageReaction(trimmedReaction) ?: run {
                _state.update { it.copy(feedbackSyncEpoch = it.feedbackSyncEpoch + 1) }
                return
            }
        }
        val previous = _state.value.messageFeedback[trimmedID]
        feedbackMutationSeq += 1
        val token = feedbackMutationSeq
        pendingFeedbackMutations[trimmedID] = token
        val operationID = UUID.randomUUID().toString().lowercase()
        _state.update { current ->
            val updated = if (normalized != null) {
                current.messageFeedback + (trimmedID to normalized)
            } else {
                current.messageFeedback - trimmedID
            }
            current.copy(messageFeedback = updated)
        }
        scope.launch {
            try {
                val response = withContext(Dispatchers.IO) {
                    api.setMessageFeedback(connection, credential, trimmedID, normalized, operationID)
                }
                if (pendingFeedbackMutations[trimmedID] == token) {
                    pendingFeedbackMutations.remove(trimmedID)
                    _state.update { current ->
                        val confirmed = response.reaction?.takeIf { it.isNotEmpty() }
                        val updated = if (confirmed != null) {
                            current.messageFeedback + (trimmedID to confirmed)
                        } else {
                            current.messageFeedback - trimmedID
                        }
                        current.copy(
                            messageFeedback = updated,
                            feedbackSyncEpoch = current.feedbackSyncEpoch + 1,
                        )
                    }
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                val legacyMissingRoute = isLegacyMissingFeedbackRoute(error)
                if (legacyMissingRoute) {
                    chatFeedbackCapabilityChecked = true
                }
                if (pendingFeedbackMutations[trimmedID] == token) {
                    pendingFeedbackMutations.remove(trimmedID)
                    _state.update { current ->
                        val reverted = if (previous != null) {
                            current.messageFeedback + (trimmedID to previous)
                        } else {
                            current.messageFeedback - trimmedID
                        }
                        current.copy(
                            messageFeedback = reverted,
                            chatFeedbackSupported = if (legacyMissingRoute) false else current.chatFeedbackSupported,
                            feedbackSyncEpoch = current.feedbackSyncEpoch + 1,
                        )
                    }
                }
            }
        }
    }

    fun respondToChoice(choice: ChoiceRespondBody) {
        if (choice.messageID.isEmpty() || choice.cardKey.isEmpty()) return
        val stateKey = "${choice.messageID}:${choice.cardKey}"
        val previous = _state.value.choiceStates[stateKey]
        val optimisticStatus = if (choice.disposition == "proceed") "submitted" else "declined"
        val optimistic = ChatChoiceState(
            messageID = choice.messageID,
            cardKey = choice.cardKey,
            cardID = choice.cardID.ifEmpty { previous?.cardID.orEmpty() },
            cardKind = choice.cardKind.ifEmpty { previous?.cardKind ?: "choice" },
            cardTopic = choice.cardTopic.ifEmpty { previous?.cardTopic.orEmpty() },
            cardTitle = choice.cardTitle.ifEmpty { previous?.cardTitle.orEmpty() },
            disposition = if (choice.updateReason) (previous?.disposition ?: choice.disposition) else choice.disposition,
            status = if (choice.updateReason) (previous?.status ?: optimisticStatus) else optimisticStatus,
            selectedOptionIDs = if (choice.updateReason) (previous?.selectedOptionIDs ?: choice.selectedOptionIDs) else choice.selectedOptionIDs,
            selectedLabels = if (choice.updateReason) (previous?.selectedLabels ?: choice.selectedLabels) else choice.selectedLabels,
            unselectedLabels = if (choice.updateReason) (previous?.unselectedLabels ?: choice.unselectedLabels) else choice.unselectedLabels,
            reason = if (choice.updateReason) choice.reason else if (choice.disposition == "proceed") "" else choice.reason,
            replyMessageID = previous?.replyMessageID,
            operationID = choice.operationID,
            updatedAt = System.currentTimeMillis() / 1_000.0,
        )
        // Seamless downgrade when connected to an older Mac server without `capabilities.chat_feedback`.
        if (chatFeedbackCapabilityChecked && !_state.value.chatFeedbackSupported) {
            if (choice.disposition == "proceed" && choice.sendReply && choice.replyText.isNotBlank()) {
                _state.update { current ->
                    current.copy(
                        choiceStates = current.choiceStates + (stateKey to optimistic),
                        feedbackSyncEpoch = current.feedbackSyncEpoch + 1,
                    )
                }
                sendQuickReply(choice.replyText)
            } else {
                _state.update { current ->
                    val nextChoices = if (choice.updateReason) current.choiceStates else current.choiceStates + (stateKey to optimistic)
                    current.copy(
                        choiceStates = nextChoices,
                        feedbackSyncEpoch = current.feedbackSyncEpoch + 1,
                    )
                }
            }
            return
        }
        feedbackMutationSeq += 1
        val token = feedbackMutationSeq
        pendingChoiceMutations[stateKey] = token
        _state.update { current ->
            current.copy(choiceStates = current.choiceStates + (stateKey to optimistic))
        }
        scope.launch {
            try {
                val response = withContext(Dispatchers.IO) {
                    api.respondToChoice(connection, credential, choice)
                }
                _state.update { current ->
                    var next = current
                    if (pendingChoiceMutations[stateKey] == token) {
                        pendingChoiceMutations.remove(stateKey)
                        response.choiceState?.let { authoritative ->
                            next = next.copy(choiceStates = next.choiceStates + (stateKey to authoritative))
                        }
                        next = next.copy(feedbackSyncEpoch = next.feedbackSyncEpoch + 1)
                    }
                    response.run?.takeIf { it.runID.isNotEmpty() }?.let { run ->
                        next = next.copy(runs = next.runs + (run.runID to run))
                    }
                    next
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                val legacyMissingRoute = isLegacyMissingFeedbackRoute(error)
                if (legacyMissingRoute) {
                    chatFeedbackCapabilityChecked = true
                    if (choice.disposition == "proceed" &&
                        choice.sendReply &&
                        choice.replyText.isNotBlank()
                    ) {
                        if (pendingChoiceMutations[stateKey] == token) {
                            pendingChoiceMutations.remove(stateKey)
                            _state.update { current ->
                                current.copy(
                                    choiceStates = current.choiceStates + (stateKey to optimistic),
                                    chatFeedbackSupported = false,
                                    feedbackSyncEpoch = current.feedbackSyncEpoch + 1,
                                )
                            }
                        }
                        sendQuickReply(choice.replyText)
                        return@launch
                    }
                }
                if (pendingChoiceMutations[stateKey] == token) {
                    pendingChoiceMutations.remove(stateKey)
                    _state.update { current ->
                        val reverted = if (previous != null) {
                            current.choiceStates + (stateKey to previous)
                        } else {
                            current.choiceStates - stateKey
                        }
                        current.copy(
                            choiceStates = reverted,
                            chatFeedbackSupported = if (legacyMissingRoute) false else current.chatFeedbackSupported,
                            feedbackSyncEpoch = current.feedbackSyncEpoch + 1,
                        )
                    }
                }
            }
        }
    }

    private fun isLegacyMissingFeedbackRoute(error: Exception): Boolean {
        if (chatFeedbackCapabilityChecked) return false
        val httpError = error as? AgentHttpException ?: return false
        return httpError.status == 404 && !httpError.isDomainNotFound
    }

    fun loadOlderPage(limit: Int = 50) {
        if (olderPageJob?.isActive == true) return
        val before = _state.value.olderMessagesBefore ?: return
        _state.update { it.copy(loadingOlderMessages = true, olderMessagesError = null) }
        olderPageJob = scope.launch {
            try {
                val page = withContext(Dispatchers.IO) {
                    api.conversationMessagesBefore(connection, credential, before = before, limit = limit)
                }
                _state.update { current ->
                    val mergedMessages = (current.messages + page.data)
                        .distinctBy { it.id }
                        .sortedBy { it.seq }
                    val mergedFeedback = current.messageFeedback.toMutableMap()
                    page.messageFeedback.forEach { (id, reaction) ->
                        if (id !in pendingFeedbackMutations) mergedFeedback[id] = reaction
                    }
                    val mergedChoices = current.choiceStates.toMutableMap()
                    page.choiceStates.forEach { (key, state) ->
                        if (key !in pendingChoiceMutations) mergedChoices[key] = state
                    }
                    current.copy(
                        messages = mergedMessages,
                        messageFeedback = mergedFeedback,
                        choiceStates = mergedChoices,
                        olderMessagesBefore = if (page.hasMore && page.data.isNotEmpty() && page.nextCursor < before) page.nextCursor else null,
                        loadingOlderMessages = false,
                        olderMessagesError = null,
                    )
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update {
                    it.copy(
                        loadingOlderMessages = false,
                        olderMessagesError = friendlyError(error),
                    )
                }
            }
        }
    }

    fun markVisibleMessagesRead(visibleMessageIDs: List<String>) {
        if (visibleMessageIDs.isEmpty()) return
        val idSet = visibleMessageIDs.toSet()
        val maxSeq = _state.value.messages
            .filter { it.id in idSet }
            .maxOfOrNull { it.seq } ?: return
        if (maxSeq <= lastReportedReadSeq) return
        readSyncJob?.cancel()
        readSyncJob = scope.launch {
            delay(400)
            if (maxSeq <= lastReportedReadSeq) return@launch
            try {
                withContext(Dispatchers.IO) { api.markConversationRead(connection, credential, maxSeq) }
                lastReportedReadSeq = maxOf(lastReportedReadSeq, maxSeq)
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                // Non-critical read receipt; retried on next scroll update.
            }
        }
    }

    private fun scheduleIncrementalFeedbackRefresh() {
        if (feedbackRefreshJob?.isActive == true) {
            feedbackRefreshPending = true
            return
        }
        feedbackRefreshJob = scope.launch {
            try {
                do {
                    feedbackRefreshPending = false
                    refreshFeedbackIncremental()
                } while (feedbackRefreshPending && isActive)
            } finally {
                feedbackRefreshJob = null
                feedbackRefreshPending = false
            }
        }
    }

    fun loadWorksOverview() {
        scope.launch {
            _state.update { it.copy(workOverviewLoading = true) }
            try {
                val overview = withContext(Dispatchers.IO) { api.conversationWorks(connection, credential) }
                _state.update {
                    it.copy(
                        workOverview = overview,
                        works = overview.active,
                        workOverviewLoading = false,
                    )
                }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                _state.update { it.copy(workOverviewLoading = false) }
            }
        }
    }

    fun openWorkDetail(workID: String) {
        scope.launch {
            _state.update { it.copy(workDetailLoading = true, workDetailError = null) }
            try {
                val detail = withContext(Dispatchers.IO) { api.conversationWorkDetail(connection, credential, workID) }
                _state.update { it.copy(workDetail = detail, workDetailLoading = false, workDetailError = null) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(workDetailLoading = false, workDetailError = friendlyError(error)) }
            }
        }
    }

    fun closeWorkDetail() {
        _state.update { it.copy(workDetail = null, workDetailLoading = false, workDetailError = null) }
    }

    fun cancelWork(work: ConversationWork) {
        scope.launch {
            try {
                val opID = UUID.randomUUID().toString().lowercase()
                withContext(Dispatchers.IO) {
                    api.cancelConversationWork(
                        connection = connection,
                        credential = credential,
                        workID = work.id,
                        operationID = opID,
                        executionGeneration = work.executionGeneration ?: 1,
                        targetRunID = work.originRunID,
                    )
                }
                loadWorksOverview()
                if (_state.value.workDetail?.id == work.id) {
                    openWorkDetail(work.id)
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(failure = friendlyError(error)) }
            }
        }
    }

    fun setChatMode(mode: String) {
        if (mode !in setOf("standard", "creator")) return
        val previous = _state.value.chatMode
        _state.update { it.copy(chatMode = mode) }
        scope.launch {
            try {
                val updated = withContext(Dispatchers.IO) { api.setConversationMode(connection, credential, mode) }
                _state.update { it.copy(chatMode = updated.mode, chatModeSupported = true) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: AgentHttpException) {
                _state.update {
                    it.copy(
                        chatMode = previous,
                        chatModeSupported = error.status != 404,
                        failure = if (error.status == 404) null else friendlyError(error),
                    )
                }
            } catch (error: Exception) {
                _state.update { it.copy(chatMode = previous, failure = friendlyError(error)) }
            }
        }
    }

    /** Sends recorded 16 kHz mono audio bytes to Mac CoreML speech dictation and appends text to draft. */
    suspend fun dictateAudio(
        audioBytes: ByteArray,
        filename: String = "dictate.m4a",
        contentType: String = "audio/mp4",
    ): Result<String> {
        _state.update { it.copy(dictating = true) }
        return try {
            val hashPrefix = MessageDigest.getInstance("SHA-256")
                .digest(audioBytes)
                .take(12)
                .joinToString("") { "%02x".format(it) }
            val response = withContext(Dispatchers.IO) {
                api.dictateAudio(
                    connection = connection,
                    credential = credential,
                    audioBytes = audioBytes,
                    filename = filename,
                    contentType = contentType,
                    idempotencyKey = "dictate-$hashPrefix",
                )
            }
            val text = response.text.trim()
            if (text.isNotEmpty()) {
                _state.update { current ->
                    val separator = if (current.draft.isBlank() || current.draft.endsWith(" ")) "" else " "
                    current.copy(draft = current.draft + separator + text, dictating = false)
                }
            } else {
                _state.update { it.copy(dictating = false) }
            }
            Result.success(text)
        } catch (error: CancellationException) {
            _state.update { it.copy(dictating = false) }
            throw error
        } catch (error: Exception) {
            _state.update { it.copy(dictating = false) }
            Result.failure(error)
        }
    }

    private suspend fun probeCapabilitiesAndMode() {
        try {
            val caps = withContext(Dispatchers.IO) { api.capabilities(connection, credential) }
            caps.momoConnection?.let { applyMetadata(it) }
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            // Non-fatal metadata probe.
        }
        probeMode()
    }

    private suspend fun applyMetadata(meta: ConnectionMetadata) {
        val epoch = meta.runtimeEpoch
        val epochChanged = epoch != null && lastRuntimeEpoch != null && epoch != lastRuntimeEpoch
        if (epoch != null) lastRuntimeEpoch = epoch
        _state.update {
            it.copy(
                runtimeEpoch = epoch ?: it.runtimeEpoch,
                lastStall = meta.lastStall ?: it.lastStall,
            )
        }
        connection.learnedRoutes(meta)?.let(::updateConnection)
        if (epochChanged) {
            loadSnapshot()
            listOf("today", "memories", "transcripts", "illustrations").forEach {
                onDomainInvalidation?.invoke(it)
            }
        }
    }

    private suspend fun refreshFeedbackIncremental() {
        try {
            repeat(10) {
                val cursorBefore = feedbackServerTs
                val snap = withContext(Dispatchers.IO) {
                    api.fetchConversationFeedback(connection, credential, afterTs = cursorBefore)
                }
                _state.update { current ->
                    val nextFeedback = current.messageFeedback.toMutableMap()
                    snap.messageFeedback.forEach { (id, reaction) ->
                        if (id !in pendingFeedbackMutations) nextFeedback[id] = reaction
                    }
                    snap.clearedMessageIDs.forEach { id ->
                        if (id !in pendingFeedbackMutations) nextFeedback.remove(id)
                    }
                    val nextChoices = current.choiceStates.toMutableMap()
                    snap.choiceStates.forEach { (key, state) ->
                        if (key !in pendingChoiceMutations) nextChoices[key] = state
                    }
                    current.copy(messageFeedback = nextFeedback, choiceStates = nextChoices)
                }
                snap.serverTs?.let { ts ->
                    feedbackServerTs = maxOf(feedbackServerTs ?: 0.0, ts)
                }
                val nextTs = snap.serverTs
                if (!snap.hasMore || nextTs == null || nextTs <= (cursorBefore ?: -1.0)) {
                    return
                }
            }
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            // Best-effort sync; next snapshot or invalidation reconciles cleanly.
        }
    }

    private suspend fun probeMode() {
        try {
            val mode = withContext(Dispatchers.IO) { api.conversationMode(connection, credential) }
            _state.update { it.copy(chatMode = mode.mode, chatModeSupported = true) }
        } catch (error: CancellationException) {
            throw error
        } catch (error: AgentHttpException) {
            if (error.status == 404) {
                _state.update { it.copy(chatModeSupported = false) }
            }
        } catch (_: Exception) {
            // Non-fatal mode probe.
        }
    }

    private fun dispatch(outgoing: OutgoingMessage) {
        if (!dispatching.add(outgoing.operationID)) return
        scope.launch {
            try {
                val run = withContext(Dispatchers.IO) {
                    api.sendMessage(connection, credential, outgoing.content, outgoing.operationID, outgoing.attachments)
                }
                withContext(Dispatchers.IO) { checkpointSend(outgoing.operationID, null) }
                _state.update { current ->
                    current.copy(
                        outgoing = current.outgoing.map {
                            if (it.operationID == outgoing.operationID) it.copy(runID = run.runID) else it
                        },
                        runs = current.runs + (run.runID to run),
                    )
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                val referenceChanged = error.message?.contains("recording_reference_changed") == true
                val message = if (referenceChanged) "recording_reference_changed" else "send_failed"
                val retryOnReconnect = error !is AgentHttpException || error.status in setOf(408, 429) || error.status >= 500
                var checkpointFailure: Int? = null
                if (!retryOnReconnect) {
                    try {
                        withContext(Dispatchers.IO) {
                            val failed = outgoing.copy(failed = true, failure = message, retryOnReconnect = false)
                            checkpointSend(outgoing.operationID, json.encodeToString(failed))
                        }
                    } catch (error: CancellationException) {
                        throw error
                    } catch (error: Exception) {
                        checkpointFailure = friendlyError(error)
                    }
                }
                _state.update { current ->
                    current.copy(
                        outgoing = current.outgoing.map {
                            if (it.operationID == outgoing.operationID) {
                                it.copy(failed = true, failure = message, retryOnReconnect = retryOnReconnect)
                            } else {
                                it
                            }
                        },
                        failure = checkpointFailure ?: if (referenceChanged) current.failure else R.string.chat_send_failed,
                        recordingReferenceFailure = current.recordingReferenceFailure || referenceChanged,
                    )
                }
            } finally {
                dispatching.remove(outgoing.operationID)
            }
        }
    }

    private suspend fun attemptFailover(failover: suspend () -> AgentConnection?): AgentConnection? = try {
        failover()
    } catch (error: CancellationException) {
        throw error
    } catch (_: Exception) {
        // The caller reports the original network failure and controls the retry cadence.
        null
    }

    private suspend fun loadSnapshot() {
        _state.update { it.copy(loading = true, connection = ConnectionState.Connecting) }
        try {
            val snapshot = withContext(Dispatchers.IO) { api.conversationSnapshot(connection, credential) }
            var resolvedFeedbackCap: Boolean? = null
            if (!chatFeedbackCapabilityChecked) {
                if (snapshot.feedbackServerTs != null) {
                    // Snapshot already proves chat_feedback support; skip serial /capabilities RTT (§5).
                    chatFeedbackCapabilityChecked = true
                    resolvedFeedbackCap = true
                } else {
                    val caps = withContext(Dispatchers.IO) {
                        try {
                            api.capabilities(connection, credential)
                        } catch (error: CancellationException) {
                            throw error
                        } catch (_: Exception) {
                            null
                        }
                    }
                    if (caps != null) {
                        chatFeedbackCapabilityChecked = true
                        resolvedFeedbackCap = caps.features.chatFeedback == true
                        caps.momoConnection?.let { applyMetadata(it) }
                    }
                }
            }
            snapshot.feedbackServerTs?.let { ts ->
                feedbackServerTs = maxOf(feedbackServerTs ?: 0.0, ts)
            }
            val echoed = snapshot.messages.data.mapNotNull { it.operationID }.toSet()
            val acknowledged = _state.value.outgoing.filter { it.operationID in echoed }
            withContext(Dispatchers.IO) { acknowledged.forEach { checkpointSend(it.operationID, null) } }
            _state.update { current ->
                val incoming = snapshot.messages.data
                val oldestIncoming = incoming.minOfOrNull { it.seq }
                val retainedOlder = if (oldestIncoming != null) {
                    current.messages.filter { it.seq < oldestIncoming }
                } else {
                    emptyList()
                }
                val merged = (retainedOlder + incoming).distinctBy { it.id }.sortedBy { it.seq }
                val retainedIDs = retainedOlder.mapTo(mutableSetOf()) { it.id }
                val activeRunIDs = snapshot.runs.filterNot { it.isTerminal }.map { it.runID }.toSet()
                val confirmedAssistantRuns = merged.filter { it.role == "assistant" }.mapNotNull { it.runID }.toSet()
                val incomingFeedback = snapshot.messageFeedback.ifEmpty { snapshot.messages.messageFeedback }
                val incomingChoices = snapshot.choiceStates.ifEmpty { snapshot.messages.choiceStates }
                val mergedFeedback = current.messageFeedback.filterKeys { it in retainedIDs }.toMutableMap()
                mergedFeedback.putAll(incomingFeedback)
                pendingFeedbackMutations.keys.forEach { id ->
                    val localVal = current.messageFeedback[id]
                    if (localVal != null) mergedFeedback[id] = localVal else mergedFeedback.remove(id)
                }
                val mergedChoices = current.choiceStates.filterValues { it.messageID in retainedIDs }.toMutableMap()
                mergedChoices.putAll(incomingChoices)
                pendingChoiceMutations.keys.forEach { key ->
                    val localVal = current.choiceStates[key]
                    if (localVal != null) mergedChoices[key] = localVal else mergedChoices.remove(key)
                }
                current.copy(
                    conversationID = snapshot.conversationID,
                    messages = merged,
                    runs = snapshot.runs.associateBy { it.runID },
                    streaming = current.streaming.filterKeys { it in activeRunIDs && it !in confirmedAssistantRuns },
                    streamingTools = current.streamingTools.filterKeys { it in activeRunIDs && it !in confirmedAssistantRuns },
                    works = snapshot.backgroundWork,
                    messageStates = snapshot.messageStates,
                    messageFeedback = mergedFeedback,
                    choiceStates = mergedChoices,
                    chatFeedbackSupported = resolvedFeedbackCap ?: current.chatFeedbackSupported,
                    providerNotice = snapshot.providerNotice ?: current.providerNotice,
                    cursor = maxOf(current.cursor, snapshot.cursor),
                    olderMessagesBefore = when {
                        retainedOlder.isNotEmpty() -> current.olderMessagesBefore
                        snapshot.messages.hasMore -> oldestIncoming?.takeIf { it > 1 }
                        else -> null
                    },
                    olderMessagesError = null,
                    outgoing = current.outgoing.filterNot { it.operationID in echoed },
                    loading = false,
                    connection = ConnectionState.Ready,
                    failure = null,
                )
            }
            _state.value.outgoing.filter { it.runID == null && (!it.failed || it.retryOnReconnect) }.forEach(::dispatch)
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            val auth = (error as? AgentHttpException)?.status == 401
            val failover = onFailoverRequested
            if (!auth && failover != null) {
                val switched = attemptFailover(failover)
                if (switched != null) {
                    updateConnection(switched)
                    loadSnapshot()
                    return
                }
            }
            _state.update {
                it.copy(
                    loading = false,
                    connection = if (auth) ConnectionState.AuthenticationRequired else ConnectionState.Unavailable,
                    failure = friendlyError(error),
                )
            }
        }
    }

    private suspend fun subscribeLoop() {
        var backoff = 250L
        while (scope.isActive) {
            if (!subscriptionStarted) subscriptionStarted = true
            try {
                api.subscribe(connection, credential, _state.value.cursor).collect { event ->
                    backoff = 250L
                    if (event.kind == "ready") {
                        val wasOffline = _state.value.connection in setOf(
                            ConnectionState.Retrying,
                            ConnectionState.Unavailable,
                        )
                        if (wasOffline) {
                            loadSnapshot()
                            probeCapabilitiesAndMode()
                        }
                    }
                    apply(event)
                }
                delay(250)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                val status = (error as? AgentHttpException)?.status
                val message = error.message.orEmpty()
                if (status == 401 || message.contains("401")) {
                    _state.update { it.copy(connection = ConnectionState.AuthenticationRequired) }
                    return
                }
                if (status == 409 || message.contains("event_cursor_invalid")) {
                    _state.update { it.copy(cursor = 0) }
                    loadSnapshot()
                    delay(250)
                    continue
                }
                _state.update {
                    it.copy(
                        connection = if (it.connection == ConnectionState.AuthenticationRequired) {
                            it.connection
                        } else {
                            ConnectionState.Retrying
                        },
                    )
                }
                val failover = onFailoverRequested
                if (backoff >= 2_000L && failover != null) {
                    val switched = attemptFailover(failover)
                    if (switched != null) {
                        updateConnection(switched)
                        backoff = 250L
                        loadSnapshot()
                        continue
                    }
                }
                delay(backoff)
                backoff = min(5_000L, backoff * 2)
            }
        }
    }

    private suspend fun apply(event: ConversationEvent) {
        if (event.kind == "resource.changed") {
            val resource = event.resource?.trim().orEmpty()
            if (resource == "chat_feedback") scheduleIncrementalFeedbackRefresh()
            if (resource.isNotEmpty()) {
                onDomainInvalidation?.invoke(resource)
            }
            _state.update { it.copy(connection = ConnectionState.Ready) }
            return
        }
        if (event.kind == "message.created") {
            val echoed = event.message?.operationID
            if (echoed != null && _state.value.outgoing.any { it.operationID == echoed }) {
                withContext(Dispatchers.IO) { checkpointSend(echoed, null) }
            }
        }
        if (event.kind == "ready" || event.kind == "heartbeat") {
            _state.update { current ->
                current.copy(
                    cursor = maxOf(current.cursor, event.headCursor ?: current.cursor),
                    connection = ConnectionState.Ready,
                )
            }
            return
        }
        val cursor = event.cursor
        _state.update { current ->
            if (cursor != null && cursor <= current.cursor) return@update current
            var next = current.copy(cursor = cursor ?: current.cursor)
            event.providerNotice?.let { next = next.copy(providerNotice = it) }
            event.messageStates?.let { next = next.copy(messageStates = next.messageStates + it) }
            event.backgroundWork?.let { next = next.copy(works = it) }
            when (event.kind) {
                "message.created" -> event.message?.let { message ->
                    val echoed = message.operationID
                    val outgoing = next.outgoing.filterNot { it.operationID == echoed }
                    val messages = (next.messages.filterNot { it.id == message.id } + message)
                        .sortedBy { it.seq }
                    next = next.copy(messages = messages, outgoing = outgoing)
                    if (message.role == "assistant" && message.runID != null) {
                        next = next.copy(
                            streaming = next.streaming - message.runID,
                            streamingTools = next.streamingTools - message.runID,
                        )
                    }
                }
                "run.updated" -> event.run?.let { run ->
                    next = next.copy(
                        runs = next.runs + (run.runID to run),
                        streaming = if (run.isTerminal) next.streaming - run.runID else next.streaming,
                        streamingTools = if (run.isTerminal) next.streamingTools - run.runID else next.streamingTools,
                    )
                }
                "run.event" -> event.runEvent?.let { value -> next = applyRunEvent(next, value) }
            }
            next.copy(connection = ConnectionState.Ready)
        }
    }

    private fun applyRunEvent(current: ConversationState, event: AgentRunEvent): ConversationState {
        val runID = event.runID
        if (runID.isEmpty()) return current
        val previous = current.streaming[runID].orEmpty()
        val text = when (event.event) {
            "message.delta" -> previous + event.delta.orEmpty()
            "message.interim" -> event.text ?: previous
            else -> previous
        }
        val toolName = event.tool?.takeIf { it.isNotBlank() }
        val existingTools = current.streamingTools[runID].orEmpty()
        val updatedTools = when (event.event) {
            "tool.started", "tool.call" -> if (toolName != null) {
                val id = event.toolCallID?.takeIf { it.isNotBlank() } ?: "$runID:${existingTools.size}"
                val entry = RenderTool(id = id, name = toolName, state = "running", output = event.text)
                existingTools.filterNot { it.id == id } + entry
            } else {
                existingTools
            }
            "tool.completed", "tool.finished", "tool.result" -> if (toolName != null || !event.toolCallID.isNullOrBlank()) {
                val id = event.toolCallID?.takeIf { it.isNotBlank() }
                val idx = existingTools.indexOfLast { (id != null && it.id == id) || (id == null && it.name == toolName && it.state == "running") }
                if (idx >= 0) {
                    existingTools.toMutableList().apply {
                        this[idx] = this[idx].copy(state = "complete", output = event.text ?: this[idx].output)
                    }
                } else {
                    existingTools
                }
            } else {
                existingTools
            }
            "tool.failed", "tool.error" -> if (toolName != null || !event.toolCallID.isNullOrBlank()) {
                val id = event.toolCallID?.takeIf { it.isNotBlank() }
                val idx = existingTools.indexOfLast { (id != null && it.id == id) || (id == null && it.name == toolName && it.state == "running") }
                if (idx >= 0) {
                    existingTools.toMutableList().apply {
                        this[idx] = this[idx].copy(state = "failed", output = event.text ?: this[idx].output)
                    }
                } else {
                    existingTools
                }
            } else {
                existingTools
            }
            else -> existingTools
        }
        val run = current.runs[runID]
        val terminal = event.event in setOf("run.completed", "run.failed", "run.cancelled", "run.interrupted")
        val updatedRun = when {
            run == null && terminal -> AgentRun(runID = runID, status = terminalStatus(event.event))
            run != null && terminal -> run.copy(status = terminalStatus(event.event))
            else -> run
        }
        val nextStreaming = when {
            terminal -> current.streaming - runID
            text.isNotEmpty() -> current.streaming + (runID to text)
            else -> current.streaming
        }
        val nextTools = when {
            terminal -> current.streamingTools - runID
            updatedTools.isNotEmpty() -> current.streamingTools + (runID to updatedTools)
            else -> current.streamingTools
        }
        return current.copy(
            streaming = nextStreaming,
            streamingTools = nextTools,
            runs = if (updatedRun != null) current.runs + (runID to updatedRun) else current.runs,
        )
    }

    private fun terminalStatus(event: String): String = when (event) {
        "run.completed" -> "completed"
        "run.failed" -> "failed"
        "run.cancelled" -> "cancelled"
        "run.interrupted" -> "interrupted"
        else -> "running"
    }

    data class RenderFrame(
        val fullPayload: String,
        val structureKey: String,
        val tailPatch: String? = null,
    )

    fun renderPayload(dark: Boolean, scale: Double, reduceMotion: Boolean, headerInset: Double = 0.0): String =
        renderFrame(dark, scale, reduceMotion, headerInset).fullPayload

    fun renderFrame(
        dark: Boolean,
        scale: Double,
        reduceMotion: Boolean,
        headerInset: Double = 0.0,
        current: ConversationState = _state.value,
        localize: (Int) -> String = { id ->
            when (id) {
                R.string.task_hint_stopped -> "Stopped"
                R.string.task_hint_failed -> "Did not finish"
                R.string.link_open_transcripts -> "View transcripts"
                else -> "Could not load the conversation."
            }
        },
    ): RenderFrame {
        val remoteRows = mutableListOf<RenderMessage>()
        val remoteAnchors = mutableListOf<Pair<Int, Double?>>()
        val confirmedAssistantRuns = current.messages
            .filter { it.role == "assistant" }
            .mapNotNull { it.runID }
            .toSet()
        for (message in current.messages) {
            if (message.role !in setOf("user", "assistant", "system")) continue
            val blocks = renderBlocks(message)
            val sentAtMs = message.createdAt.takeIf { it > 0 }?.times(1_000)
            remoteRows += RenderMessage(
                id = message.id,
                turnID = message.runID ?: if (message.role == "user") message.operationID ?: message.id else message.id,
                role = message.role,
                state = "complete",
                blocks = blocks,
                sentAtMs = sentAtMs,
                delivery = if (message.role == "user") {
                    receipt(message.runID?.let(current.runs::get), current.messageStates[message.id] ?: message.deliveryState)
                } else null,
                reaction = if (message.role == "assistant") current.messageFeedback[message.id] else null,
            )
            remoteAnchors += message.seq to sentAtMs
        }
        val insertedFailedBuckets = mutableMapOf<Int, MutableList<RenderMessage>>()
        val tailOutgoing = mutableListOf<RenderMessage>()
        for (outgoing in current.outgoing) {
            if (current.messages.any { it.operationID == outgoing.operationID }) continue
            val blocks = buildList {
                outgoing.attachments.forEach { add(attachmentBlock("${outgoing.operationID}:${it.id}", it)) }
                if (outgoing.content.isNotEmpty() || isEmpty()) {
                    add(RenderBlock(id = "${outgoing.operationID}:text", type = "text", text = outgoing.content))
                }
            }
            val action = if (outgoing.failed && outgoing.failure?.contains("recording_reference_changed") == true) {
                localize(R.string.link_open_transcripts)
            } else {
                null
            }
            val row = RenderMessage(
                id = "local-${outgoing.operationID}",
                turnID = outgoing.operationID,
                role = "user",
                state = "complete",
                blocks = blocks,
                sentAtMs = outgoing.createdAt * 1_000,
                delivery = if (outgoing.failed) "failed" else receipt(outgoing.runID?.let(current.runs::get), null),
                // Let the renderer localize failures, including legacy persisted transport diagnostics.
                deliveryAction = action,
            )
            if (outgoing.failed) {
                val anchorSeq = outgoing.afterMessageSeq
                val index = if (anchorSeq != null) {
                    val lastBeforeOrAt = remoteAnchors.indexOfLast { it.first <= anchorSeq }
                    if (lastBeforeOrAt >= 0) lastBeforeOrAt + 1 else 0
                } else {
                    val createdMs = outgoing.createdAt * 1_000
                    val firstNewer = remoteAnchors.indexOfFirst { (_, sentAtMs) -> sentAtMs != null && sentAtMs > createdMs }
                    if (firstNewer >= 0) firstNewer else remoteRows.size
                }
                if (index < remoteRows.size) {
                    insertedFailedBuckets.getOrPut(index) { mutableListOf() }.add(row)
                } else {
                    tailOutgoing += row
                }
            } else {
                tailOutgoing += row
            }
        }
        val runByRow = buildMap {
            current.messages.forEach { message -> message.runID?.let { put(message.id, it) } }
            current.outgoing.forEach { outgoing -> outgoing.runID?.let { put("local-${outgoing.operationID}", it) } }
        }
        val lastUserByRun = (remoteRows + tailOutgoing).filter { it.role == "user" }.associateBy { runByRow[it.id] }
        val rendered = mutableListOf<RenderMessage>()
        fun appendRow(row: RenderMessage) {
            rendered += row
            val runID = runByRow[row.id] ?: return
            if (runID in confirmedAssistantRuns || lastUserByRun[runID] !== row) return
            val status = current.runs[runID]?.status
            val notice = when (status) {
                "failed" -> R.string.task_hint_failed
                "cancelled", "interrupted" -> R.string.task_hint_stopped
                else -> return
            }
            rendered += RenderMessage(
                id = "$runID:notice:$status",
                turnID = runID,
                role = "system",
                state = "complete",
                blocks = listOf(RenderBlock(id = "$runID:status", type = "text", text = localize(notice))),
            )
        }
        for (index in remoteRows.indices) {
            insertedFailedBuckets[index]?.forEach(::appendRow)
            appendRow(remoteRows[index])
        }
        tailOutgoing.forEach(::appendRow)
        for (run in current.runs.values) {
            val text = current.streaming[run.runID].orEmpty()
            val tools = current.streamingTools[run.runID].orEmpty()
            if ((text.isEmpty() && tools.isEmpty()) || run.runID in confirmedAssistantRuns) continue
            val blocks = buildList {
                tools.forEach { tool ->
                    add(RenderBlock(id = "${run.runID}:tool:${tool.id}", type = "tool", tool = tool))
                }
                if (text.isNotEmpty()) {
                    add(RenderBlock(id = "${run.runID}:text", type = "text", text = text))
                }
            }
            rendered += RenderMessage(
                id = "${run.runID}:streaming",
                turnID = run.runID,
                role = "assistant",
                state = if (run.isTerminal) "complete" else "streaming",
                blocks = blocks,
                sentAtMs = run.createdAt?.times(1_000),
            )
        }
        // Per v0.8.38 ChatRenderSnapshot: show three-dot waiting bubble only once receipt is "read".
        val lastUser = rendered.indexOfLast { it.role == "user" }
        val lastRun = rendered.getOrNull(lastUser)?.let { runByRow[it.id] }?.let(current.runs::get)
        val waiting = current.busy && lastRun != null && !lastRun.isTerminal &&
            rendered[lastUser].delivery == "read" &&
            rendered.drop(lastUser + 1).none { it.role == "assistant" }
        val payload = ChatRenderPayload(
            sessionID = connection.assistantID,
            locale = renderLocale(),
            messages = rendered,
            busy = current.busy,
            waitingForReply = waiting,
            chatEntryReady = !current.loading,
            hasOlderMessages = current.hasOlderMessages,
            loadingOlderMessages = current.loadingOlderMessages,
            olderMessagesError = current.olderMessagesError?.let(localize),
            messageFeedback = current.messageFeedback,
            choiceStates = current.choiceStates,
            chatFeedbackSupported = current.chatFeedbackSupported,
            feedbackSyncEpoch = current.feedbackSyncEpoch,
            readingPosition = readingPosition(),
            appearance = RenderAppearance(
                dark = dark,
                reduceMotion = reduceMotion,
                scale = scale,
                headerInset = headerInset,
                platform = "android",
            ),
        )
        val full = json.encodeToString(ChatRenderPayload.serializer(), payload)
        val lastMsg = rendered.lastOrNull()
        val canTailPatch = lastMsg != null && lastMsg.role == "assistant" && lastMsg.state == "streaming"
        val structureKey = buildString {
            append(connection.assistantID).append('|')
            append(dark).append('|').append(scale).append('|').append(reduceMotion).append('|').append(headerInset.toInt()).append('|')
            append(current.busy).append('|').append(waiting).append('|').append(current.loading).append('|')
            append(current.hasOlderMessages).append('|').append(current.loadingOlderMessages).append('|')
            append(current.olderMessagesError).append('|').append(current.chatFeedbackSupported).append('|')
            append(current.feedbackSyncEpoch).append('|').append(current.messageFeedback.hashCode()).append('|')
            append(current.choiceStates.hashCode()).append('|')
            append(rendered.size).append('|')
            val prefixCount = if (canTailPatch) rendered.size - 1 else rendered.size
            for (i in 0 until prefixCount) {
                val m = rendered[i]
                append(m.id).append(':').append(m.delivery).append(':').append(m.state).append(',')
            }
            if (canTailPatch) {
                append("tail:").append(lastMsg.id).append(':').append(lastMsg.turnID)
            }
        }
        val tailPatch = if (canTailPatch) {
            json.encodeToString(RenderMessage.serializer(), lastMsg)
        } else {
            null
        }
        return RenderFrame(fullPayload = full, structureKey = structureKey, tailPatch = tailPatch)
    }

    private fun renderBlocks(message: ConversationMessage): List<RenderBlock> = buildList {
        message.attachments?.forEach { add(attachmentBlock("${message.id}:${it.id}", it)) }
        if (message.content.isNotEmpty() || isEmpty()) {
            add(RenderBlock(id = "${message.id}:text", type = "text", text = message.content))
        }
    }

    private fun attachmentBlock(id: String, item: AgentAttachment): RenderBlock {
        val preview = item.preview?.let { "data:image/jpeg;base64,$it" }
        return RenderBlock(
            id = id,
            type = "attachment",
            name = item.name,
            preview = preview,
            kind = item.kind,
            format = displayFormat(item),
            size = displaySize(item.byteCount),
            attachmentID = item.id,
        )
    }

    private fun displayFormat(item: AgentAttachment): String {
        val zh = renderLocale() == "zh-Hans"
        return when {
            item.recording != null -> if (zh) "录音引用" else "RECORDING"
            item.kind == "image" -> if (zh) "照片" else "IMAGE"
            item.isImmersiveStory -> if (item.name.contains("周记")) "周记" else "STORY"
            item.isHTMLDocument -> "HTML"
            item.isMarkdownDocument -> "MD"
            else -> {
                val ext = item.name.substringAfterLast('.', "").uppercase(Locale.ROOT)
                if (ext.isNotEmpty() && ext != item.name.uppercase(Locale.ROOT)) ext
                else item.mediaType.substringAfter('/', "").uppercase(Locale.ROOT)
            }
        }
    }

    private fun displaySize(bytes: Int): String = when {
        bytes >= 1_048_576 -> String.format(Locale.US, "%.1f MB", bytes / 1_048_576.0)
        bytes >= 1_024 -> String.format(Locale.US, "%.1f KB", bytes / 1_024.0)
        else -> "$bytes B"
    }

    private fun receipt(run: AgentRun?, messageState: String?): String? {
        if (run?.deliveryState == "not_applied" || run?.status == "not_applied" || messageState == "not_applied") {
            return "failed"
        }
        // A stopped execution is not a failed send. Never offer a retry that could duplicate it.
        if (run != null && run.isTerminal && run.status != "completed") return null
        if (messageState == "applied" || run?.deliveryState == "applied") return "read"
        if (run == null) return messageState?.takeIf { it == "read" || it == "delivered" }
        if (run.deliveryState in setOf("pending", "steering")) return "delivered"
        if (messageState in setOf("pending", "steering")) return "delivered"
        if (messageState == "read" || run.deliveryState == "read" ||
            run.status in setOf(
                "running", "waiting_for_approval", "waiting_for_input",
                "waiting_for_computer", "stopping", "completed",
            )
        ) {
            return "read"
        }
        return "delivered"
    }

    private fun readingPosition(): JsonObject? {
        if (!cachedReadingPositionLoaded) {
            val raw = runCatching { loadReadingPosition() }.getOrNull()
            cachedReadingPosition = raw?.let { runCatching { json.parseToJsonElement(it).jsonObject }.getOrNull() }
            cachedReadingPositionLoaded = true
        }
        return cachedReadingPosition
    }

    fun saveReadingPosition(value: String?) {
        cachedReadingPositionLoaded = true
        cachedReadingPosition = value?.let { runCatching { json.parseToJsonElement(it).jsonObject }.getOrNull() }
        readingPositionSaveJob?.cancel()
        readingPositionSaveJob = scope.launch(Dispatchers.IO) {
            delay(350L)
            runCatching { saveReadingPosition.invoke(value) }
        }
    }

    private fun friendlyError(error: Exception): Int = when {
        error is AgentHttpException && error.status == 401 -> R.string.chat_status_auth
        error is java.io.IOException -> R.string.connect_unavailable
        else -> R.string.chat_load_failed
    }

    private fun renderLocale(): String = when (Locale.getDefault().language) {
        "zh" -> "zh-Hans"
        "ja" -> "ja"
        "ko" -> "ko"
        else -> "en"
    }
}
