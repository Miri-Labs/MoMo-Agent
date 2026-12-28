package com.momoagent.android.data

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URLEncoder
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.buffer
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.Call
import okhttp3.Callback
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartReader
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.sse.EventSource
import okhttp3.sse.EventSourceListener
import okhttp3.sse.EventSources
import okio.Pipe
import okio.buffer

/**
 * HTTP, SSE, multipart, and `relay-e2e/v1` client for the Mac v0.8.38 access boundary.
 *
 * The wire contract is owned by Mac `access_server.py`, `superagent_gateway.py`,
 * `context_server.py`, and Swift `MoMoAgentClient`. All requests route transparently
 * through `RelayTransport` when `network == "relay"` and direct/pinned OkHttp otherwise.
 */
class AgentApi(
    http: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(12, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .build(),
    relay: RelayTransport? = null,
) {
    @Volatile private var transportsClosed = false
    private val synchronousCalls = ConcurrentHashMap.newKeySet<Call>()
    private val http: OkHttpClient = http.newBuilder()
        .dispatcher(okhttp3.Dispatcher())
        .addInterceptor { chain ->
            if (transportsClosed) throw IOException("Pairing session closed")
            chain.proceed(chain.request())
        }
        .followRedirects(false)
        .followSslRedirects(false)
        .addNetworkInterceptor(StrictCleartextGuardInterceptor)
        .writeTimeout(30, TimeUnit.SECONDS)
        .build()
    private val relay: RelayTransport = relay ?: RelayTransport(this.http)
    private val json = Json {
        coerceInputValues = true
        ignoreUnknownKeys = true
        isLenient = true
        encodeDefaults = true
        explicitNulls = false
    }
    private val jsonNoDefaults = Json {
        ignoreUnknownKeys = true
        isLenient = true
        encodeDefaults = false
        explicitNulls = false
    }
    private val jsonMediaType = "application/json; charset=utf-8".toMediaType()
    private val clients = ConcurrentHashMap<String, OkHttpClient>()

    // ── Pairing & Route Identity ─────────────────────────────────────────────

    suspend fun pairIdentity(route: ConnectionRoute): PairIdentityResponse =
        executeProbe(
            method = "GET",
            fullUrl = join(route.baseURL, "pair/identity"),
            headers = emptyMap(),
            network = route.network,
            endpoint = route.baseURL,
            relayCode = route.relayCode,
            tlsSHA256 = route.tlsSHA256,
            timeoutMs = 6_000L,
        )

    fun pairRequest(invitation: PairingInvitation, name: String, credential: String): PairingReceipt {
        val body = json.encodeToString(PairRequestBody(invitation.invitationID, name)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(invitation.endpoint, "pair/requests"),
            headers = mapOf(
                "Authorization" to "Bearer $credential",
                "Content-Type" to "application/json",
            ),
            body = body,
            network = invitation.network,
            endpoint = invitation.endpoint,
            relayCode = invitation.relayCode,
            tlsSHA256 = invitation.tlsSHA256,
        )
    }

    fun pairStatus(invitation: PairingInvitation, id: String, credential: String): PairingReceipt =
        executeJson(
            method = "GET",
            fullUrl = join(invitation.endpoint, "pair/requests/$id"),
            headers = mapOf("Authorization" to "Bearer $credential"),
            network = invitation.network,
            endpoint = invitation.endpoint,
            relayCode = invitation.relayCode,
            tlsSHA256 = invitation.tlsSHA256,
        )

    suspend fun capabilities(
        connection: AgentConnection,
        credential: String,
        timeoutMs: Long = 15_000L,
    ): AgentCapabilities =
        executeProbe(
            method = "GET",
            fullUrl = join(connection.baseURL, "v1/capabilities"),
            headers = authHeaders(connection, credential),
            network = connection.network,
            endpoint = connection.baseURL,
            relayCode = connection.relayCode,
            tlsSHA256 = connection.tlsSHA256,
            timeoutMs = timeoutMs,
        )

    fun revoke(connection: AgentConnection, credential: String) {
        val result = try {
            executeJson<RevokeResponse>(
                method = "POST",
                fullUrl = join(connection.baseURL, "pair/revoke"),
                headers = mapOf(
                    "Authorization" to "Bearer $credential",
                    "Content-Type" to "application/json",
                ),
                body = "{}".toByteArray(Charsets.UTF_8),
                connection = connection,
            )
        } catch (error: AgentHttpException) {
            // A rejected bearer already has no access. Unsupported endpoints still require force unpair.
            if (error.status == 401) return
            throw error
        }
        if (!result.revoked) throw java.io.IOException("Device revocation was not confirmed")
    }

    // ── Shared Conversation ──────────────────────────────────────────────────

    fun conversationSnapshot(connection: AgentConnection, credential: String): ConversationSnapshot =
        executeJson(
            method = "GET",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/snapshot"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )

    fun snapshot(connection: AgentConnection, credential: String): ConversationSnapshot =
        conversationSnapshot(connection, credential)

    fun conversationMessagesBefore(
        connection: AgentConnection,
        credential: String,
        before: Int,
        limit: Int = 50,
    ): ConversationPage {
        val clamped = limit.coerceIn(1, 100)
        return executeJson(
            method = "GET",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/messages?before=$before&limit=$clamped"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )
    }

    fun markConversationRead(connection: AgentConnection, credential: String, throughSeq: Int) {
        val body = json.encodeToString(ConversationReadBody(throughSeq)).toByteArray(Charsets.UTF_8)
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/read"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun conversationMode(connection: AgentConnection, credential: String): ChatModeBody =
        executeJson(
            method = "GET",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/mode"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )

    fun setConversationMode(connection: AgentConnection, credential: String, mode: String): ChatModeBody {
        val body = json.encodeToString(ChatModeBody(mode)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/mode"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun conversationWorks(
        connection: AgentConnection,
        credential: String,
        limit: Int = 15,
    ): ConversationWorkOverview {
        val clamped = limit.coerceIn(1, 50)
        return executeJson(
            method = "GET",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/works?limit=$clamped"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )
    }

    fun conversationWorkDetail(
        connection: AgentConnection,
        credential: String,
        workID: String,
    ): ConversationWorkDetail =
        executeJson(
            method = "GET",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/work/${encodeSegment(workID)}"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )

    fun cancelConversationWork(
        connection: AgentConnection,
        credential: String,
        workID: String,
        operationID: String,
        executionGeneration: Int,
        targetRunID: String? = null,
    ): WorkCancelResponse {
        val body = jsonNoDefaults.encodeToString(
            WorkCancelBody(
                operationID = operationID,
                executionGeneration = executionGeneration,
                targetRunID = targetRunID,
            ),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/work/${encodeSegment(workID)}/cancel"),
            headers = authHeaders(connection, credential) + ("Idempotency-Key" to operationID),
            body = body,
            connection = connection,
        )
    }

    fun retryWorkReport(
        connection: AgentConnection,
        credential: String,
        workID: String,
        operationID: String,
    ) {
        val body = json.encodeToString(WorkReportRetryBody(operationID)).toByteArray(Charsets.UTF_8)
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/work/${encodeSegment(workID)}/report-retry"),
            headers = authHeaders(connection, credential) + ("Idempotency-Key" to operationID),
            body = body,
            connection = connection,
        )
    }

    fun respondControl(
        connection: AgentConnection,
        credential: String,
        runID: String,
        control: AgentControl,
        executionGeneration: Int,
        answer: String,
    ) {
        val isApproval = control.kind == "approval"
        val body = if (isApproval) {
            json.encodeToString(ControlApprovalBody(control.promptID, executionGeneration, answer))
        } else {
            json.encodeToString(ControlClarifyBody(control.promptID, executionGeneration, answer))
        }.toByteArray(Charsets.UTF_8)
        val suffix = if (isApproval) "approval" else "clarify"
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.baseURL, "v1/runs/${encodeSegment(runID)}/$suffix"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun resolveUnknownRun(
        connection: AgentConnection,
        credential: String,
        runID: String,
        admissionID: String,
        executionGeneration: Int,
    ) {
        val body = json.encodeToString(
            ResolveUnknownBody(admissionID, executionGeneration),
        ).toByteArray(Charsets.UTF_8)
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.baseURL, "v1/runs/${encodeSegment(runID)}/resolve-unknown"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun subscribe(
        connection: AgentConnection,
        credential: String,
        after: Int,
    ): Flow<ConversationEvent> {
        val url = join(connection.baseURL, "momo/v1/conversation/subscribe?after=$after&domains=1")
        val headers = authHeaders(connection, credential) + ("Accept" to "text/event-stream")
        return openSse(
            method = "GET",
            fullUrl = url,
            headers = headers,
            body = null,
            connection = connection,
        ).map { json.decodeFromString<ConversationEvent>(it) }
    }

    fun fetchConversationFeedback(
        connection: AgentConnection,
        credential: String,
        afterTs: Double? = null,
    ): ConversationFeedbackSnapshot {
        val suffix = if (afterTs != null && afterTs.isFinite() && afterTs >= 0.0) {
            "?after_ts=${String.format(Locale.US, "%.9f", afterTs)}"
        } else ""
        return executeJson(
            "GET", join(connection.baseURL, "momo/v1/conversation/feedback$suffix"),
            authHeaders(connection, credential), connection = connection,
        )
    }

    private inline fun <reified T> postOperation(
        connection: AgentConnection, credential: String, path: String, operationID: String, body: String,
    ): T = executeJson(
        "POST", join(connection.baseURL, path),
        authHeaders(connection, credential) + mapOf("Accept" to "application/json", "Idempotency-Key" to operationID),
        body.toByteArray(Charsets.UTF_8), connection,
    )

    fun setMessageFeedback(
        connection: AgentConnection, credential: String, messageID: String, reaction: String?, operationID: String,
    ): MessageFeedbackResponse = postOperation(
        connection, credential, "momo/v1/conversation/feedback", operationID,
        json.encodeToString(MessageFeedbackBody(
            operationID = operationID, messageID = messageID, reaction = normalizeMessageReaction(reaction).orEmpty(), note = "",
        )),
    )

    fun respondToChoice(
        connection: AgentConnection, credential: String, choice: ChoiceRespondBody,
    ): ChoiceRespondResponse {
        val safeChoice = if (choice.disposition == "proceed") choice.copy(updateReason = false) else choice.copy(sendReply = false)
        return postOperation(connection, credential, "momo/v1/conversation/choices/respond", safeChoice.operationID, json.encodeToString(safeChoice))
    }

    fun fetchLearnedPreferences(connection: AgentConnection, credential: String): LearnedPreferencesResponse =
        executeJson("GET", join(connection.baseURL, "momo/v1/memories/learned-preferences"),
            authHeaders(connection, credential), connection = connection)

    fun decideLearnedPreferenceProposal(
        connection: AgentConnection, credential: String, proposalID: String, action: String, operationID: String,
    ): LearnedPreferenceDecideResponse = postOperation(
        connection, credential, "momo/v1/memories/learned-preferences/decide", operationID,
        json.encodeToString(LearnedPreferenceDecideBody(proposalID = proposalID, action = action)),
    )

    fun editLearnedPreference(
        connection: AgentConnection, credential: String, ruleID: String, ruleText: String, operationID: String,
    ): LearnedPreferenceEditResponse = postOperation(
        connection, credential, "momo/v1/memories/learned-preferences/edit", operationID,
        json.encodeToString(LearnedPreferenceEditBody(ruleID = ruleID, ruleText = ruleText)),
    )

    fun revokeLearnedPreference(
        connection: AgentConnection, credential: String, ruleID: String, restore: Boolean, operationID: String,
    ): LearnedPreferenceRevokeResponse = postOperation(
        connection, credential, "momo/v1/memories/learned-preferences/revoke", operationID,
        json.encodeToString(LearnedPreferenceRevokeBody(ruleID = ruleID, restore = restore)),
    )

    fun uploadConversationAttachment(
        connection: AgentConnection,
        credential: String,
        bytes: ByteArray,
        mediaType: String,
        filename: String,
        operationID: String,
    ): UploadedAttachmentReceipt {
        require(bytes.isNotEmpty() && bytes.size <= AgentAttachment.MAX_ATTACHMENT_BYTES) {
            "attachment too large"
        }
        val safeFilename = URLEncoder.encode(
            filename.replace("\r", "").replace("\n", "").take(256).ifBlank { "attachment" },
            "UTF-8",
        ).replace("+", "%20")
        val contentMediaType = runCatching { mediaType.toMediaType().toString() }
            .getOrDefault("application/octet-stream")
        val receipt: UploadedAttachmentReceipt = executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/attachments"),
            headers = authHeaders(connection, credential) + mapOf(
                "Content-Type" to contentMediaType,
                "Idempotency-Key" to operationID,
                "X-MoMo-Filename" to safeFilename,
                "Accept" to "application/json",
            ),
            body = bytes,
            connection = connection,
            timeoutMs = 180_000L,
        )
        val expectedSha256 = sha256Hex(bytes)
        if (receipt.byteCount != bytes.size || receipt.assetSha256 != expectedSha256) {
            throw IOException("Uploaded attachment integrity check failed")
        }
        return receipt
    }

    fun downloadConversationAttachment(
        connection: AgentConnection,
        credential: String,
        sha256: String,
    ): ByteArray {
        require(Regex("^[a-f0-9]{64}$").matches(sha256)) { "invalid attachment digest" }
        val headers = authHeaders(connection, credential) - "Content-Type"
        val bytes = executeBytes(
            method = "GET",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/attachments/$sha256"),
            headers = headers,
            connection = connection,
            timeoutMs = 180_000L,
            maxResponseBytes = AgentAttachment.MAX_ATTACHMENT_BYTES,
        )
        if (sha256Hex(bytes) != sha256) {
            throw IOException("Downloaded attachment integrity check failed")
        }
        return bytes
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(Locale.ROOT, it) }

    fun sendMessage(
        connection: AgentConnection,
        credential: String,
        content: String,
        operationID: String,
        attachments: List<AgentAttachment> = emptyList(),
        replyTo: ChatReplyReference? = null,
    ): AgentRun {
        val body = json.encodeToString(
            MessageBody(
                operationID = operationID,
                content = content,
                intent = "new",
                attachments = attachments.takeIf { it.isNotEmpty() },
                replyTo = replyTo?.takeIf { it.messageID.isNotBlank() && it.excerpt.isNotBlank() },
            ),
        ).toByteArray(Charsets.UTF_8)
        val timeoutMs = if (body.size > 32 * 1024) {
            minOf(90_000L, maxOf(45_000L, 30_000L + body.size * 1_000L / 4_096L))
        } else {
            30_000L
        }
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/messages"),
            headers = authHeaders(connection, credential) + mapOf(
                "Idempotency-Key" to operationID,
                "Accept" to "application/json",
            ),
            body = body,
            connection = connection,
            timeoutMs = timeoutMs,
        )
    }

    fun submitMessage(
        connection: AgentConnection,
        credential: String,
        content: String,
        operationID: String,
    ): Flow<AgentRunEvent> {
        val body = json.encodeToString(MessageBody(operationID, content)).toByteArray(Charsets.UTF_8)
        return openSse(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/conversation/messages"),
            headers = authHeaders(connection, credential) + mapOf(
                "Idempotency-Key" to operationID,
                "Accept" to "text/event-stream",
            ),
            body = body,
            connection = connection,
        ).map { json.decodeFromString<AgentRunEvent>(it) }
    }

    // ── Today / Briefing / Todos / Interest Reading ──────────────────────────

    fun todayEditions(
        connection: AgentConnection,
        credential: String,
        limit: Int = 30,
    ): TodayEditionsResponse {
        val clamped = limit.coerceIn(1, 90)
        return executeJson(
            method = "GET",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/editions?limit=$clamped"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )
    }

    fun todayEdition(
        connection: AgentConnection,
        credential: String,
        day: String? = null,
        prefetch: Boolean = false,
    ): TodayEdition {
        val path = if (day.isNullOrBlank()) {
            "momo/v1/briefing/edition"
        } else {
            "momo/v1/briefing/edition?day=${URLEncoder.encode(day, "UTF-8")}"
        }
        val headers = authHeaders(connection, credential) +
            if (prefetch) mapOf("X-MoMo-Prefetch" to "1") else emptyMap()
        return executeJson(
            method = "GET",
            fullUrl = join(connection.baseURL, path),
            headers = headers,
            connection = connection,
        )
    }

    fun regenerateBriefing(
        connection: AgentConnection,
        credential: String,
        silent: Boolean = true,
    ): BriefingRegenerateResponse {
        val body = json.encodeToString(BriefingRegenerateBody(silent = silent)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/regenerate"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 120_000L,
        )
    }

    fun toggleTodayTodo(
        connection: AgentConnection,
        credential: String,
        day: String?,
        id: String,
        completed: Boolean,
    ): TodayTodoResponse {
        val body = jsonNoDefaults.encodeToString(
            TodayTodoActionBody(day = day, id = id, completed = completed),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/todos/toggle"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun delegateTodayTodo(
        connection: AgentConnection,
        credential: String,
        day: String?,
        id: String,
    ): TodayTodoResponse {
        val body = jsonNoDefaults.encodeToString(TodayTodoActionBody(day = day, id = id)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/todos/delegate"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun confirmTodayTodo(
        connection: AgentConnection,
        credential: String,
        day: String?,
        id: String,
    ): TodayTodoResponse {
        val body = jsonNoDefaults.encodeToString(TodayTodoActionBody(day = day, id = id)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/todos/confirm"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun renewTodayTodo(
        connection: AgentConnection,
        credential: String,
        day: String?,
        id: String,
    ): TodayTodoResponse {
        val body = jsonNoDefaults.encodeToString(TodayTodoActionBody(day = day, id = id)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/todos/renew"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun addTodayTodo(
        connection: AgentConnection,
        credential: String,
        day: String?,
        category: String,
        title: String,
        detail: String? = null,
        due: String? = null,
        operationID: String = java.util.UUID.randomUUID().toString(),
    ): TodayTodoResponse {
        val body = jsonNoDefaults.encodeToString(
            TodayTodoAddBody(day = day, category = category, title = title, detail = detail, due = due),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/todos/add"),
            headers = authHeaders(connection, credential) + ("Idempotency-Key" to operationID),
            body = body,
            connection = connection,
        )
    }

    fun dismissTodayTodo(
        connection: AgentConnection,
        credential: String,
        day: String?,
        id: String,
    ): TodayTodoDismissResponse {
        val body = jsonNoDefaults.encodeToString(TodayTodoActionBody(day = day, id = id)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/todos/dismiss"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun refreshTodayTodos(
        connection: AgentConnection,
        credential: String,
        day: String? = null,
        wait: Boolean = false,
    ): TodayTodosRefreshResponse {
        val body = json.encodeToString(TodayRefreshBody(day = day, wait = wait)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/todos/refresh"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = if (wait) 120_000L else 30_000L,
        )
    }

    fun refreshInterestReading(
        connection: AgentConnection,
        credential: String,
        day: String? = null,
        wait: Boolean = false,
    ): InterestReadingRefreshResponse {
        val body = json.encodeToString(TodayRefreshBody(day = day, wait = wait)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/reading/refresh"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = if (wait) 120_000L else 30_000L,
        )
    }

    fun sendInterestReadingFeedback(
        connection: AgentConnection,
        credential: String,
        day: String?,
        item: InterestReadingItem,
        action: String,
    ): InterestReadingFeedbackResponse {
        val body = jsonNoDefaults.encodeToString(
            InterestReadingFeedbackBody(
                day = day,
                itemID = item.id,
                title = item.title,
                url = item.url,
                topicSlug = item.topicSlug,
                action = action,
            ),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/reading/feedback"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun downloadReadingImage(
        connection: AgentConnection,
        credential: String,
        filename: String,
    ): ByteArray =
        executeBytes(
            method = "GET",
            fullUrl = join(connection.baseURL, "momo/v1/briefing/reading/image/${encodeSegment(filename)}"),
            headers = mapOf("Authorization" to "Bearer $credential"),
            connection = connection,
            timeoutMs = 20_000L,
        )

    // ── Context, Memories, Transcripts, Life Illustrations & Audio ───────────

    fun contextStatus(connection: AgentConnection, credential: String): ContextStatus =
        executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/status"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )

    fun contextMemories(
        connection: AgentConnection,
        credential: String,
        after: String? = null,
        revision: Long? = null,
        sinceRevision: Long? = null,
        limit: Int = 200,
    ): MemoryPage {
        val query = buildString {
            append("?limit=").append(limit)
            if (after != null) append("&after=").append(URLEncoder.encode(after, "UTF-8"))
            if (revision != null) append("&revision=").append(revision)
            if (sinceRevision != null) append("&since_revision=").append(sinceRevision)
        }
        return executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/memories$query"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )
    }

    fun forgetMemory(
        connection: AgentConnection,
        credential: String,
        id: String,
        operationID: String,
        baseRevision: Long,
    ): MemoryForgetResponse {
        val body = json.encodeToString(
            MemoryForgetBody(id = id, operationID = operationID, baseRevision = baseRevision),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/memories/forget"),
            headers = authHeaders(connection, credential) + ("Idempotency-Key" to operationID),
            body = body,
            connection = connection,
        )
    }

    fun triggerMemoryDream(connection: AgentConnection, credential: String): MemoryDreamResponse =
        executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/memories/dream"),
            headers = authHeaders(connection, credential),
            body = "{}".toByteArray(Charsets.UTF_8),
            connection = connection,
        )

    fun searchRecordings(connection: AgentConnection, credential: String, term: String): List<RecordingMatch> {
        val body = json.encodeToString(mapOf("query" to term)).toByteArray(Charsets.UTF_8)
        return executeJson<RecordingSearchResponse>(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/recordings/search"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        ).matches
    }

    fun contextSources(
        connection: AgentConnection,
        credential: String,
        after: String? = null,
        limit: Int = 200,
    ): SourcePage {
        val query = buildString {
            append("?limit=").append(limit)
            if (after != null) append("&after=").append(URLEncoder.encode(after, "UTF-8"))
        }
        return executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/sources$query"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )
    }

    fun contextSource(
        connection: AgentConnection,
        credential: String,
        source: ContextSource,
        offset: Int = 0,
        limit: Int = 24_000,
    ): SourceTextPage {
        val path = "v1/source?source_id=${URLEncoder.encode(source.id, "UTF-8")}" +
            "&revision=${URLEncoder.encode(source.revision, "UTF-8")}&offset=$offset&limit=$limit"
        return executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, path),
            headers = authHeaders(connection, credential),
            connection = connection,
        )
    }

    fun lifeIllustrationSettings(
        connection: AgentConnection,
        credential: String,
    ): LifeIllustrationSettings =
        executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/life-illustrations/settings"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )

    fun updateLifeIllustrationSettings(
        connection: AgentConnection,
        credential: String,
        enabled: Boolean? = null,
        intervalHours: Int? = null,
    ): LifeIllustrationSettings {
        val body = jsonNoDefaults.encodeToString(
            LifeIllustrationSettingsUpdate(enabled = enabled, intervalHours = intervalHours),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/life-illustrations/settings"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun retryLifeIllustrations(
        connection: AgentConnection,
        credential: String,
    ): LifeIllustrationSettings =
        executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/life-illustrations/retry"),
            headers = authHeaders(connection, credential),
            body = "{}".toByteArray(Charsets.UTF_8),
            connection = connection,
        )

    fun lifeIllustrationManifest(
        connection: AgentConnection,
        credential: String,
        cursor: String = "0",
        limit: Int = 100,
    ): LifeIllustrationManifest {
        val path = "v1/life-illustrations/manifest?cursor=${URLEncoder.encode(cursor, "UTF-8")}&limit=${limit.coerceIn(1, 200)}"
        return executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, path),
            headers = authHeaders(connection, credential),
            connection = connection,
        )
    }

    fun downloadLifeIllustrationAsset(
        connection: AgentConnection,
        credential: String,
        sha256: String,
    ): ByteArray =
        executeBytes(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/life-illustrations/assets/${encodeSegment(sha256)}"),
            headers = mapOf("Authorization" to "Bearer $credential"),
            connection = connection,
            timeoutMs = 25_000L,
        )

    fun deleteLifeIllustration(
        connection: AgentConnection,
        credential: String,
        id: String,
    ) {
        val body = json.encodeToString(LifeIllustrationDeleteBody(id)).toByteArray(Charsets.UTF_8)
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/life-illustrations/delete"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun dictateAudio(
        connection: AgentConnection,
        credential: String,
        audioBytes: ByteArray,
        filename: String = "dictate.m4a",
        contentType: String = "audio/mp4",
        idempotencyKey: String,
    ): DictationResponse =
        executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/speech/dictate"),
            headers = mapOf(
                "Authorization" to "Bearer $credential",
                "Content-Type" to contentType,
                "X-MoMo-Filename" to filename,
                "Idempotency-Key" to idempotencyKey,
            ),
            body = audioBytes,
            connection = connection,
            timeoutMs = 60_000L,
        )

    fun sourceAudioChunks(
        connection: AgentConnection,
        credential: String,
        sourceID: String,
    ): SourceAudioChunksResponse =
        executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/audio/chunks?source_id=${URLEncoder.encode(sourceID, "UTF-8")}"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )

    fun downloadAudioClip(
        connection: AgentConnection,
        credential: String,
        chunkID: String,
        startUs: Long,
        endUs: Long,
    ): ByteArray {
        val path = "v1/audio/clip?chunk_id=${URLEncoder.encode(chunkID, "UTF-8")}&start_us=$startUs&end_us=$endUs"
        return executeBytes(
            method = "GET",
            fullUrl = join(connection.dataURL, path),
            headers = mapOf("Authorization" to "Bearer $credential"),
            connection = connection,
            timeoutMs = 30_000L,
        )
    }

    fun downloadAudioStream(
        connection: AgentConnection,
        credential: String,
        chunkID: String? = null,
        sourceID: String? = null,
        at: Double? = null,
    ): ByteArray {
        val path = buildString {
            append("v1/audio/stream?")
            if (!chunkID.isNullOrBlank()) {
                append("chunk_id=").append(URLEncoder.encode(chunkID, "UTF-8"))
            } else {
                append("source_id=").append(URLEncoder.encode(sourceID.orEmpty(), "UTF-8"))
                if (at != null) append("&at=").append(at)
            }
        }
        return executeBytes(
            method = "GET",
            fullUrl = join(connection.dataURL, path),
            headers = mapOf("Authorization" to "Bearer $credential"),
            connection = connection,
            timeoutMs = 45_000L,
        )
    }

    fun uploadAudioChunk(
        connection: AgentConnection,
        credential: String,
        meta: AudioChunkUploadMeta,
        audioBytes: ByteArray,
    ): AudioChunkUploadResponse {
        val metaJson = json.encodeToString(meta.copy(byteSize = null))
        val encodedMeta = java.util.Base64.getEncoder().encodeToString(metaJson.toByteArray(Charsets.UTF_8))
        val contentType = if (meta.codec.lowercase() in setOf("wav", "pcm", "pcmint16", "pcmfloat32")) {
            "audio/wav"
        } else {
            "audio/mp4"
        }
        val idempotency = "chunk-${meta.chunkID.lowercase()}-${meta.sha256.take(16)}"
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/audio/chunks"),
            headers = mapOf(
                "Authorization" to "Bearer $credential",
                "Content-Type" to contentType,
                "X-MoMo-Chunk-Meta" to encodedMeta,
                "Idempotency-Key" to idempotency,
            ),
            body = audioBytes,
            connection = connection,
            timeoutMs = 60_000L,
        )
    }

    fun uploadAudioChunksBatch(
        connection: AgentConnection,
        credential: String,
        items: List<Pair<AudioChunkUploadMeta, ByteArray>>,
    ): AudioChunkBatchResponse {
        require(items.isNotEmpty() && items.size <= 64) { "Batch size must be 1..64" }
        val manifest = AudioChunkBatchManifest(
            chunks = items.map { (meta, bytes) -> meta.copy(byteSize = bytes.size) },
        )
        val manifestBytes = json.encodeToString(manifest).toByteArray(Charsets.UTF_8)
        require(manifestBytes.size in 1..262_144) { "Invalid batch manifest size" }
        val framed = java.io.ByteArrayOutputStream(4 + manifestBytes.size + items.sumOf { it.second.size })
        framed.write(
            java.nio.ByteBuffer.allocate(4)
                .order(java.nio.ByteOrder.BIG_ENDIAN)
                .putInt(manifestBytes.size)
                .array(),
        )
        framed.write(manifestBytes)
        items.forEach { (_, bytes) -> framed.write(bytes) }
        val hashPrefix = java.security.MessageDigest.getInstance("SHA-256")
            .digest(manifestBytes)
            .take(12)
            .joinToString("") { "%02x".format(it) }
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/audio/chunks/batch"),
            headers = mapOf(
                "Authorization" to "Bearer $credential",
                "Content-Type" to "application/octet-stream",
                "Idempotency-Key" to "batch-$hashPrefix",
            ),
            body = framed.toByteArray(),
            connection = connection,
            timeoutMs = 90_000L,
        )
    }

    fun audioChunkBatchStatus(
        connection: AgentConnection,
        credential: String,
        chunkIDs: List<String>,
        verifyFiles: Boolean = false,
    ): AudioChunkBatchStatusResponse {
        val body = json.encodeToString(
            AudioChunkBatchStatusRequest(chunkIDs = chunkIDs, verifyFiles = verifyFiles),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/audio/chunks/batch-status"),
            headers = authHeaders(connection, credential) + ("Idempotency-Key" to "bstatus-${chunkIDs.hashCode()}"),
            body = body,
            connection = connection,
            timeoutMs = 20_000L,
        )
    }

    fun transcriptionStatus(
        connection: AgentConnection,
        credential: String,
    ): TranscriptionStatusResponse =
        executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/transcription/status"),
            headers = authHeaders(connection, credential),
            connection = connection,
            timeoutMs = 15_000L,
        )

    fun requestRetranscribe(
        connection: AgentConnection,
        credential: String,
        sourceID: String,
        onlyFailed: Boolean = true,
        idempotencyKey: String = "retranscribe-${java.util.UUID.randomUUID()}",
    ) {
        val body = json.encodeToString(RetranscribeRequest(sourceID, onlyFailed)).toByteArray(Charsets.UTF_8)
        val result = executeJson<RetranscribeResponse>(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/transcription/retranscribe"),
            headers = authHeaders(connection, credential) + ("Idempotency-Key" to idempotencyKey),
            body = body,
            connection = connection,
            timeoutMs = 30_000L,
        )
        if (result.requeuedChunks <= 0) throw java.io.IOException("No chunks were queued")
    }

    fun requestRecordingSummary(
        connection: AgentConnection,
        credential: String,
        libraryID: String,
        windowID: String,
        revision: String,
        text: String,
        userRequested: Boolean = true,
        sessionID: String? = null,
        firstSpanID: String? = null,
        windowEndAt: Double? = null,
    ): RemoteSummaryReceipt {
        val body = json.encodeToString(
            SummaryCreateRequest(
                libraryID = libraryID,
                windowID = windowID,
                revision = revision,
                text = text,
                userRequested = userRequested,
                sessionID = sessionID,
                firstSpanID = firstSpanID,
                windowEndAt = windowEndAt,
            ),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/summaries"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 45_000L,
        )
    }

    fun lookupRecordingSummaries(
        connection: AgentConnection,
        credential: String,
        libraryID: String,
        revisions: Map<String, String>,
    ): Map<String, CompletedRecordingSummary> {
        val body = json.encodeToString(SummaryLookupRequest(libraryID.lowercase(), revisions))
            .toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/summaries/lookup"),
            headers = authHeaders(connection, credential) + ("Idempotency-Key" to "sum-lookup-${java.util.UUID.randomUUID()}"),
            body = body,
            connection = connection,
            timeoutMs = 15_000L,
        )
    }

    fun recordingSummary(
        connection: AgentConnection,
        credential: String,
        summaryID: String,
    ): RemoteSummaryReceipt =
        executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/summaries?id=${URLEncoder.encode(summaryID, "UTF-8")}"),
            headers = authHeaders(connection, credential),
            connection = connection,
            timeoutMs = 15_000L,
        )

    // ── Mac Speech Settings & Voiceprints ────────────────────────────────────

    fun speechSettings(
        connection: AgentConnection,
        credential: String,
    ): MacSpeechSettings =
        executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/speech/settings"),
            headers = authHeaders(connection, credential),
            connection = connection,
            timeoutMs = 15_000L,
        )

    fun updateSpeechSettings(
        connection: AgentConnection,
        credential: String,
        settings: MacSpeechSettings,
    ): MacSpeechSettings {
        val body = json.encodeToString(settings).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "PATCH",
            fullUrl = join(connection.dataURL, "v1/speech/settings"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 20_000L,
        )
    }

    fun voiceprintProfiles(
        connection: AgentConnection,
        credential: String,
        compact: Boolean = false,
    ): List<VoiceprintProfile> {
        val suffix = if (compact) "v1/voiceprints/profiles?compact=1" else "v1/voiceprints/profiles"
        return executeJson<VoiceprintProfilesResponse>(
            method = "GET",
            fullUrl = join(connection.dataURL, suffix),
            headers = authHeaders(connection, credential),
            connection = connection,
            timeoutMs = 15_000L,
        ).profiles
    }

    fun voiceprintProfile(
        connection: AgentConnection,
        credential: String,
        profileID: String,
    ): VoiceprintProfile =
        executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/voiceprints/profiles/${encodeSegment(profileID)}"),
            headers = authHeaders(connection, credential),
            connection = connection,
            timeoutMs = 15_000L,
        )

    fun createVoiceprintProfile(
        connection: AgentConnection,
        credential: String,
        name: String,
        isOwner: Boolean = false,
        aliases: List<String> = emptyList(),
        notes: String = "",
    ): VoiceprintProfile {
        val body = json.encodeToString(
            VoiceprintCreateUpdateBody(name = name, isOwner = isOwner, aliases = aliases, notes = notes),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/voiceprints/profiles"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 25_000L,
        )
    }

    fun updateVoiceprintProfile(
        connection: AgentConnection,
        credential: String,
        profileID: String,
        name: String,
        isOwner: Boolean,
        aliases: List<String> = emptyList(),
        notes: String = "",
    ): VoiceprintProfile {
        val body = json.encodeToString(
            VoiceprintCreateUpdateBody(name = name, isOwner = isOwner, aliases = aliases, notes = notes),
        ).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "PATCH",
            fullUrl = join(connection.dataURL, "v1/voiceprints/profiles/${encodeSegment(profileID)}"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 25_000L,
        )
    }

    fun deleteVoiceprintProfile(
        connection: AgentConnection,
        credential: String,
        profileID: String,
    ) {
        executeIgnoringBody(
            method = "DELETE",
            fullUrl = join(connection.dataURL, "v1/voiceprints/profiles/${encodeSegment(profileID)}"),
            headers = authHeaders(connection, credential),
            connection = connection,
            timeoutMs = 25_000L,
        )
    }

    fun enrollVoiceprintSample(
        connection: AgentConnection,
        credential: String,
        profileID: String,
        audioBytes: ByteArray,
        filename: String = "sample.m4a",
    ): VoiceprintSampleEnrollResponse {
        val contentType = if (filename.lowercase().endsWith(".wav")) "audio/wav" else "audio/mp4"
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/voiceprints/profiles/${encodeSegment(profileID)}/samples"),
            headers = mapOf(
                "Authorization" to "Bearer $credential",
                "Content-Type" to contentType,
                "X-MoMo-Filename" to filename,
                "X-MoMo-Device-Kind" to "android",
            ),
            body = audioBytes,
            connection = connection,
            timeoutMs = 90_000L,
        )
    }

    fun deleteVoiceprintSample(
        connection: AgentConnection,
        credential: String,
        profileID: String,
        sampleID: String,
    ) {
        executeIgnoringBody(
            method = "DELETE",
            fullUrl = join(
                connection.dataURL,
                "v1/voiceprints/profiles/${encodeSegment(profileID)}/samples/${encodeSegment(sampleID)}",
            ),
            headers = authHeaders(connection, credential),
            connection = connection,
            timeoutMs = 25_000L,
        )
    }

    fun downloadVoiceprintSampleAudio(
        connection: AgentConnection,
        credential: String,
        profileID: String,
        sampleID: String,
    ): ByteArray =
        executeBytes(
            method = "GET",
            fullUrl = join(
                connection.dataURL,
                "v1/voiceprints/profiles/${encodeSegment(profileID)}/samples/${encodeSegment(sampleID)}/audio",
            ),
            headers = mapOf("Authorization" to "Bearer $credential"),
            connection = connection,
            timeoutMs = 30_000L,
        )

    fun bindTranscriptSpeaker(
        connection: AgentConnection,
        credential: String,
        request: VoiceprintBindRequest,
    ): VoiceprintBindResponse {
        val body = json.encodeToString(request).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/voiceprints/bind-transcript"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 25_000L,
        )
    }

    fun rejectSpeakerMatch(
        connection: AgentConnection,
        credential: String,
        request: VoiceprintRejectRequest,
    ): VoiceprintRejectResponse {
        val body = json.encodeToString(request).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/voiceprints/reject"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 25_000L,
        )
    }

    fun rematchVoiceprints(
        connection: AgentConnection,
        credential: String,
        profileIDs: List<String>? = null,
    ): VoiceprintRematchSummary {
        val body = json.encodeToString(VoiceprintRematchRequest(profileIDs)).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/voiceprints/rematch"),
            headers = authHeaders(connection, credential) + ("Idempotency-Key" to "rematch-${java.util.UUID.randomUUID()}"),
            body = body,
            connection = connection,
            timeoutMs = 60_000L,
        )
    }

    fun ackSpeakers(
        connection: AgentConnection,
        credential: String,
        ids: List<String>,
    ) {
        val body = json.encodeToString(SpeakersAckBody(ids)).toByteArray(Charsets.UTF_8)
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/speakers/ack"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 15_000L,
        )
    }

    // ── Connectors (Email / Feishu) & Device Telemetry ───────────────────────

    fun connectorsStatus(
        connection: AgentConnection,
        credential: String,
    ): ConnectorsStatusSnapshot =
        executeJson(
            method = "GET",
            fullUrl = join(connection.dataURL, "v1/connectors"),
            headers = authHeaders(connection, credential),
            connection = connection,
            timeoutMs = 30_000L,
        )

    fun updateEmailConnectorKey(
        connection: AgentConnection,
        credential: String,
        apiKey: String,
    ) {
        val body = json.encodeToString(mapOf("api_key" to apiKey)).toByteArray(Charsets.UTF_8)
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/connectors/email/key"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 90_000L,
        )
    }

    fun startEmailConnectorOAuth(
        connection: AgentConnection,
        credential: String,
        provider: String,
    ): String {
        // Mac recognizes only "ios" as the mobile flow without a loopback callback.
        val body = json.encodeToString(mapOf("provider" to provider, "client" to "ios"))
            .toByteArray(Charsets.UTF_8)
        return executeJson<EmailConnectorOAuthStartResponse>(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/connectors/email/oauth/start"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 90_000L,
        ).authorizeURL
    }

    fun checkEmailConnectorOAuth(
        connection: AgentConnection,
        credential: String,
    ): EmailConnectorOAuthCheck =
        executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/connectors/email/oauth/check"),
            headers = authHeaders(connection, credential),
            body = "{}".toByteArray(Charsets.UTF_8),
            connection = connection,
            timeoutMs = 90_000L,
        )

    fun syncConnector(
        connection: AgentConnection,
        credential: String,
        connector: String,
    ): String? {
        val body = json.encodeToString(mapOf("connector" to connector)).toByteArray(Charsets.UTF_8)
        return executeJson<ConnectorSyncResponse>(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/connectors/sync"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 120_000L,
        ).results[connector]?.error
    }

    fun disconnectConnector(
        connection: AgentConnection,
        credential: String,
        connector: String,
        clearData: Boolean = false,
    ) {
        val body = json.encodeToString(ConnectorDisconnectBody(connector, clearData))
            .toByteArray(Charsets.UTF_8)
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/connectors/disconnect"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 90_000L,
        )
    }

    fun syncDeviceTelemetry(
        connection: AgentConnection,
        credential: String,
        snapshot: DeviceTelemetrySnapshot,
    ): DeviceTelemetryReceipt {
        val body = json.encodeToString(snapshot).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.dataURL, "v1/device-telemetry"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 15_000L,
        )
    }

    // ── Mac Remote Desktop (v2 WebRTC + v1 MJPEG fallback) ───────────────────

    fun desktopVideoOffer(
        connection: AgentConnection,
        credential: String,
        offer: DesktopVideoSignal,
    ): DesktopVideoSignal {
        val body = json.encodeToString(offer).toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "desktop/v2/offer"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
            timeoutMs = 20_000L,
        )
    }

    fun desktopStatus(connection: AgentConnection, credential: String): DesktopStatus =
        executeJson(
            method = "GET",
            fullUrl = join(connection.baseURL, "desktop/v1/status"),
            headers = authHeaders(connection, credential),
            connection = connection,
        )

    fun desktopControl(
        connection: AgentConnection,
        credential: String,
        operation: String,
        session: String? = null,
        requestID: String? = null,
    ): DesktopStatus {
        val body = json.encodeToString(DesktopControlBody(session = session, requestID = requestID))
            .toByteArray(Charsets.UTF_8)
        return executeJson(
            method = "POST",
            fullUrl = join(connection.baseURL, "desktop/v1/$operation"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun desktopInput(
        connection: AgentConnection,
        credential: String,
        session: String,
        event: DesktopInputEvent,
        eventID: String,
    ) {
        val body = json.encodeToString(DesktopInputBody(session = session, eventID = eventID, event = event))
            .toByteArray(Charsets.UTF_8)
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.baseURL, "desktop/v1/input"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun desktopFrameAck(
        connection: AgentConnection,
        credential: String,
        streamID: String,
        sequence: Int,
    ) {
        val body = json.encodeToString(DesktopFrameReceipt(streamID = streamID, sequence = sequence))
            .toByteArray(Charsets.UTF_8)
        executeIgnoringBody(
            method = "POST",
            fullUrl = join(connection.baseURL, "desktop/v1/frame-ack"),
            headers = authHeaders(connection, credential),
            body = body,
            connection = connection,
        )
    }

    fun desktopFrames(connection: AgentConnection, credential: String): Flow<DesktopPicture> = callbackFlow {
        val fullUrl = join(connection.baseURL, "desktop/v1/frames")
        val headers = authHeaders(connection, credential) + ("Accept" to "multipart/x-mixed-replace")
        if (connection.network == "relay") {
            val relayCode = connection.relayCode ?: throw IOException("Missing relay code")
            val pipe = Pipe(1024 * 1024)
            var stream: RelayStream? = null
            val worker = launch(Dispatchers.IO) {
                try {
                    val opened = relay.openStream(
                        endpoint = connection.baseURL,
                        relayCode = relayCode,
                        method = "GET",
                        path = relativePathAndQuery(fullUrl),
                        headers = headers,
                    )
                    stream = opened
                    if (opened.status !in 200..299) {
                        val err = collectStreamText(opened)
                        throw AgentHttpException(opened.status, err.take(512))
                    }
                    val boundary = extractMultipartBoundary(opened.headers["content-type"])
                        ?: throw IOException("Missing multipart boundary")
                    var pumpError: Exception? = null
                    val pump = launch(Dispatchers.IO) {
                        try {
                            val sink = pipe.sink.buffer()
                            for (chunk in opened.chunks) {
                                sink.write(chunk)
                                sink.flush()
                            }
                            sink.close()
                        } catch (error: CancellationException) {
                            pipe.cancel()
                        } catch (error: Exception) {
                            pumpError = error
                            pipe.cancel()
                        }
                    }
                    val reader = MultipartReader(pipe.source.buffer(), boundary)
                    try {
                        while (isActive) {
                            val part = reader.nextPart() ?: break
                            val streamID = part.headers["X-Stream-ID"].orEmpty()
                            val sequence = part.headers["X-Frame-Sequence"]?.toIntOrNull() ?: 0
                            val bytes = part.body.readByteArray()
                            if (streamID.isEmpty() || sequence <= 0 || bytes.size !in 5..(512 * 1024)) {
                                throw IOException("Invalid desktop frame")
                            }
                            trySend(DesktopPicture(bytes, streamID, sequence))
                        }
                    } catch (error: Exception) {
                        throw pumpError ?: error
                    }
                    pump.cancel()
                    pumpError?.let { throw it }
                    close()
                } catch (error: CancellationException) {
                    close()
                } catch (error: Exception) {
                    close(error)
                } finally {
                    stream?.close()
                    pipe.cancel()
                }
            }
            awaitClose {
                stream?.close()
                pipe.cancel()
                worker.cancel()
            }
            return@callbackFlow
        }

        val request = buildOkHttpRequest("GET", fullUrl, headers, null)
        val call = streamClientFor(connection.tlsSHA256).newCall(request)
        val worker = launch(Dispatchers.IO) {
            synchronousCalls.add(call)
            try {
                if (transportsClosed) throw IOException("Pairing session closed")
                call.execute().use { response ->
                    if (!response.isSuccessful) {
                        throw AgentHttpException(
                            response.code,
                            response.body?.string()?.take(512).orEmpty(),
                        )
                    }
                    val reader = MultipartReader(response.body ?: throw IOException("Missing desktop stream"))
                    while (isActive) {
                        val part = reader.nextPart() ?: break
                        val streamID = part.headers["X-Stream-ID"].orEmpty()
                        val sequence = part.headers["X-Frame-Sequence"]?.toIntOrNull() ?: 0
                        val bytes = part.body.readByteArray()
                        if (streamID.isEmpty() || sequence <= 0 || bytes.size !in 5..(512 * 1024)) {
                            throw IOException("Invalid desktop frame")
                        }
                        trySend(DesktopPicture(bytes, streamID, sequence))
                    }
                }
                close()
            } catch (error: CancellationException) {
                close()
            } catch (error: Exception) {
                close(error)
            } finally {
                synchronousCalls.remove(call)
            }
        }
        awaitClose {
            call.cancel()
            worker.cancel()
        }
    }.buffer(Channel.CONFLATED)

    fun closeTransports() {
        transportsClosed = true
        relay.closeAll(pause = true)
        // Pinned, streaming and timeout variants inherit the same private dispatcher.
        http.dispatcher.cancelAll()
        // OkHttp removes synchronous calls from its dispatcher before the body is drained.
        synchronousCalls.forEach { it.cancel() }
        clients.clear()
    }

    internal fun resumeTransports() {
        relay.resume()
        transportsClosed = false
    }

    // ── Transport Internals ──────────────────────────────────────────────────

    private fun authHeaders(connection: AgentConnection, credential: String): Map<String, String> =
        mapOf(
            "Authorization" to "Bearer $credential",
            "X-MoMo-Session-Key" to "momo:${connection.assistantID.lowercase()}",
            "X-MoMo-Language" to currentAppLanguageHeader(),
            "Content-Type" to "application/json",
        )

    private fun currentAppLanguageHeader(): String = when (Locale.getDefault().language.lowercase(Locale.ROOT)) {
        "zh" -> "zh-Hans"
        "ja" -> "ja"
        "ko" -> "ko"
        else -> "en"
    }

    private inline fun <reified T> executeJson(
        method: String,
        fullUrl: String,
        headers: Map<String, String>,
        body: ByteArray? = null,
        connection: AgentConnection,
        timeoutMs: Long = 30_000L,
    ): T = executeJson(
        method = method,
        fullUrl = fullUrl,
        headers = headers,
        body = body,
        network = connection.network,
        endpoint = connection.baseURL,
        relayCode = connection.relayCode,
        tlsSHA256 = connection.tlsSHA256,
        timeoutMs = timeoutMs,
    )

    private inline fun <reified T> executeJson(
        method: String,
        fullUrl: String,
        headers: Map<String, String>,
        body: ByteArray? = null,
        network: String?,
        endpoint: String,
        relayCode: String?,
        tlsSHA256: String?,
        timeoutMs: Long = 30_000L,
    ): T {
        val raw = executeBytes(
            method = method,
            fullUrl = fullUrl,
            headers = headers,
            body = body,
            network = network,
            endpoint = endpoint,
            relayCode = relayCode,
            tlsSHA256 = tlsSHA256,
            timeoutMs = timeoutMs,
        )
        return json.decodeFromString(raw.toString(Charsets.UTF_8))
    }

    private fun executeIgnoringBody(
        method: String,
        fullUrl: String,
        headers: Map<String, String>,
        body: ByteArray? = null,
        connection: AgentConnection,
        timeoutMs: Long = 30_000L,
    ) {
        executeBytes(
            method = method,
            fullUrl = fullUrl,
            headers = headers,
            body = body,
            connection = connection,
            timeoutMs = timeoutMs,
        )
    }

    private fun executeBytes(
        method: String,
        fullUrl: String,
        headers: Map<String, String>,
        body: ByteArray? = null,
        connection: AgentConnection,
        timeoutMs: Long = 30_000L,
        maxResponseBytes: Int = DEFAULT_MAX_RESPONSE_BYTES,
    ): ByteArray = executeBytes(
        method = method,
        fullUrl = fullUrl,
        headers = headers,
        body = body,
        network = connection.network,
        endpoint = connection.baseURL,
        relayCode = connection.relayCode,
        tlsSHA256 = connection.tlsSHA256,
        timeoutMs = timeoutMs,
        maxResponseBytes = maxResponseBytes,
    )

    private fun executeBytes(
        method: String,
        fullUrl: String,
        headers: Map<String, String>,
        body: ByteArray? = null,
        network: String?,
        endpoint: String,
        relayCode: String?,
        tlsSHA256: String?,
        timeoutMs: Long = 30_000L,
        maxResponseBytes: Int = DEFAULT_MAX_RESPONSE_BYTES,
    ): ByteArray {
        // Only synchronous RPC callers need a bridge. Route probes and streams suspend directly.
        if (network == "relay") return runBlocking {
            relayBytes(method, fullUrl, headers, body, endpoint, relayCode, timeoutMs, maxResponseBytes)
        }
        val request = buildOkHttpRequest(method, fullUrl, headers, body)
        val call = clientFor(tlsSHA256, timeoutMs).newCall(request)
        synchronousCalls.add(call)
        try {
            if (transportsClosed) throw IOException("Pairing session closed")
            return call.execute().readBytesOrThrow(maxResponseBytes)
        } finally {
            synchronousCalls.remove(call)
        }
    }

    private suspend inline fun <reified T> executeProbe(
        method: String,
        fullUrl: String,
        headers: Map<String, String>,
        network: String?,
        endpoint: String,
        relayCode: String?,
        tlsSHA256: String?,
        timeoutMs: Long,
    ): T {
        val bytes = if (network == "relay") {
            relayBytes(method, fullUrl, headers, null, endpoint, relayCode, timeoutMs)
        } else {
            val request = buildOkHttpRequest(method, fullUrl, headers, null)
            val call = clientFor(tlsSHA256, timeoutMs).newCall(request)
            suspendCancellableCoroutine<ByteArray> { continuation ->
                continuation.invokeOnCancellation { call.cancel() }
                call.enqueue(object : Callback {
                    override fun onFailure(call: Call, e: IOException) = continuation.resumeWithException(e)
                    override fun onResponse(call: Call, response: Response) {
                        continuation.resumeWith(runCatching { response.readBytesOrThrow() })
                    }
                })
            }
        }
        return json.decodeFromString(bytes.toString(Charsets.UTF_8))
    }

    private suspend fun relayBytes(
        method: String,
        fullUrl: String,
        headers: Map<String, String>,
        body: ByteArray?,
        endpoint: String,
        relayCode: String?,
        timeoutMs: Long,
        maxResponseBytes: Int = DEFAULT_MAX_RESPONSE_BYTES,
    ): ByteArray {
        val response = relay.execute(
            endpoint = endpoint,
            relayCode = relayCode ?: throw IOException("Missing relay code"),
            method = method,
            path = relativePathAndQuery(fullUrl),
            headers = headers,
            body = body,
            timeoutMs = timeoutMs,
            maxResponseBytes = maxResponseBytes,
        )
        if (response.status !in 200..299) {
            throw AgentHttpException(response.status, response.body.toString(Charsets.UTF_8).take(512))
        }
        return response.body
    }

    private fun Response.readBytesOrThrow(maxBytes: Int = DEFAULT_MAX_RESPONSE_BYTES): ByteArray = use {
        if (!isSuccessful) {
            val errBody = body?.byteStream()?.use { stream ->
                val buf = ByteArray(512)
                var total = 0
                while (total < buf.size) {
                    val n = stream.read(buf, total, buf.size - total)
                    if (n < 0) break
                    total += n
                }
                if (total > 0) String(buf, 0, total, Charsets.UTF_8) else ""
            }.orEmpty()
            throw AgentHttpException(code, errBody)
        }
        val responseBody = body ?: return ByteArray(0)
        val declared = responseBody.contentLength()
        if (declared > maxBytes.toLong()) {
            throw IOException("Response exceeds ${maxBytes / 1_048_576} MiB limit")
        }
        val out = ByteArrayOutputStream(if (declared in 1..65_536) declared.toInt() else 8_192)
        val buffer = ByteArray(32 * 1024)
        val stream = responseBody.byteStream()
        while (true) {
            val read = stream.read(buffer)
            if (read < 0) break
            if (read == 0) continue
            if (out.size().toLong() + read.toLong() > maxBytes.toLong()) {
                throw IOException("Response exceeds ${maxBytes / 1_048_576} MiB limit")
            }
            out.write(buffer, 0, read)
        }
        out.toByteArray()
    }

    private fun openSse(
        method: String,
        fullUrl: String,
        headers: Map<String, String>,
        body: ByteArray?,
        connection: AgentConnection,
    ): Flow<String> {
        if (connection.network == "relay") {
            val relayCode = connection.relayCode ?: throw IOException("Missing relay code")
            return callbackFlow {
                var stream: RelayStream? = null
                val worker = launch(Dispatchers.IO) {
                    try {
                        val opened = relay.openStream(
                            endpoint = connection.baseURL,
                            relayCode = relayCode,
                            method = method,
                            path = relativePathAndQuery(fullUrl),
                            headers = headers,
                            body = body,
                        )
                        stream = opened
                        if (opened.status !in 200..299) {
                            val err = collectStreamText(opened)
                            throw AgentHttpException(opened.status, err.take(512))
                        }
                        val parser = SseLineParser { data -> trySend(data) }
                        while (true) {
                            parser.feed(opened.nextStreamChunk() ?: break)
                        }
                        parser.finish()
                        close()
                    } catch (error: CancellationException) {
                        close()
                    } catch (error: Exception) {
                        close(error)
                    } finally {
                        stream?.close()
                    }
                }
                awaitClose {
                    stream?.close()
                    worker.cancel()
                }
            }
        }
        val request = buildOkHttpRequest(method, fullUrl, headers, body)
        val client = streamClientFor(connection.tlsSHA256)
        return callbackFlow {
            val listener = object : EventSourceListener() {
                override fun onEvent(eventSource: EventSource, id: String?, type: String?, data: String) {
                    trySend(data)
                }

                override fun onFailure(eventSource: EventSource, t: Throwable?, response: Response?) {
                    val failure = if (response != null && !response.isSuccessful) {
                        val raw = response.use { res ->
                            runCatching { res.body?.string()?.take(512).orEmpty() }.getOrDefault("")
                        }
                        AgentHttpException(response.code, raw)
                    } else {
                        response?.close()
                        t ?: AgentHttpException(0, "Stream failed")
                    }
                    close(failure)
                }

                override fun onClosed(eventSource: EventSource) {
                    close()
                }
            }
            val source = EventSources.createFactory(client).newEventSource(request, listener)
            awaitClose { source.cancel() }
        }
    }

    private fun buildOkHttpRequest(
        method: String,
        fullUrl: String,
        headers: Map<String, String>,
        body: ByteArray?,
    ): Request {
        val builder = Request.Builder().url(fullUrl)
            .header("X-MoMo-Connection-Attempt", UUID.randomUUID().toString())
        headers.forEach { (key, value) -> builder.header(key, value) }
        val mediaType = (headers["Content-Type"] ?: "application/json; charset=utf-8").toMediaType()
        when (method.uppercase()) {
            "GET" -> builder.get()
            "POST" -> builder.post((body ?: ByteArray(0)).toRequestBody(mediaType))
            "PATCH" -> builder.patch((body ?: ByteArray(0)).toRequestBody(mediaType))
            "DELETE" -> if (body != null) builder.delete(body.toRequestBody(mediaType)) else builder.delete()
            else -> builder.method(method, body?.toRequestBody(mediaType))
        }
        return builder.build()
    }

    private fun clientFor(fingerprint: String?, timeoutMs: Long = 30_000L): OkHttpClient {
        val base = if (fingerprint == null) {
            http
        } else {
            clients.getOrPut(fingerprint) { pinnedClient(http, fingerprint) }
        }
        return if (timeoutMs == 30_000L) {
            base
        } else {
            base.newBuilder()
                .readTimeout(timeoutMs, TimeUnit.MILLISECONDS)
                .writeTimeout(timeoutMs, TimeUnit.MILLISECONDS)
                .build()
        }
    }

    private fun streamClientFor(fingerprint: String?): OkHttpClient =
        clientFor(fingerprint).newBuilder()
            .readTimeout(STREAM_IDLE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            .build()

    private suspend fun collectStreamText(stream: RelayStream): String {
        val sb = StringBuilder()
        while (true) {
            val chunk = stream.nextStreamChunk() ?: break
            if (sb.length < 1_024) sb.append(chunk.toString(Charsets.UTF_8))
        }
        return sb.toString()
    }

    private fun relativePathAndQuery(fullUrl: String): String {
        val uri = URI(fullUrl)
        val path = uri.rawPath.orEmpty().ifEmpty { "/" }
        val query = uri.rawQuery
        return if (query.isNullOrEmpty()) path else "$path?$query"
    }

    private fun extractMultipartBoundary(contentType: String?): String? {
        if (contentType.isNullOrBlank()) return null
        val match = Regex("""boundary=([^;\s]+)""", RegexOption.IGNORE_CASE).find(contentType) ?: return null
        return match.groupValues[1].trim('"')
    }

    private fun encodeSegment(value: String): String =
        URLEncoder.encode(value, "UTF-8").replace("+", "%20")

    private fun join(base: String, path: String): String =
        base.trimEnd('/') + "/" + path.trimStart('/')
}

private const val STREAM_IDLE_TIMEOUT_MS = 45_000L
private const val DEFAULT_MAX_RESPONSE_BYTES = 8 * 1_048_576

internal suspend fun RelayStream.nextStreamChunk(timeoutMs: Long = STREAM_IDLE_TIMEOUT_MS): ByteArray? {
    val result = withTimeoutOrNull(timeoutMs) { chunks.receiveCatching() }
        ?: throw SocketTimeoutException("Relay stream idle timeout")
    result.exceptionOrNull()?.let { throw it }
    return result.getOrNull()
}

internal class SseLineParser(private val onData: (String) -> Unit) {
    private val lineBytes = java.io.ByteArrayOutputStream()
    private val dataLines = mutableListOf<String>()

    fun feed(chunk: ByteArray) {
        for (byte in chunk) {
            if (byte == '\n'.code.toByte()) {
                val raw = lineBytes.toByteArray().toString(Charsets.UTF_8).removeSuffix("\r")
                lineBytes.reset()
                processLine(raw)
            } else {
                lineBytes.write(byte.toInt() and 0xFF)
            }
        }
    }

    fun finish() {
        if (lineBytes.size() > 0) {
            val raw = lineBytes.toByteArray().toString(Charsets.UTF_8).removeSuffix("\r")
            lineBytes.reset()
            processLine(raw)
        }
        flushEvent()
    }

    private fun processLine(line: String) {
        if (line.isEmpty()) {
            flushEvent()
            return
        }
        if (line.startsWith(":")) return
        if (line.startsWith("data:")) {
            val value = line.substring(5).let { if (it.startsWith(" ")) it.substring(1) else it }
            dataLines += value
        }
    }

    private fun flushEvent() {
        if (dataLines.isEmpty()) return
        val payload = dataLines.joinToString("\n")
        dataLines.clear()
        onData(payload)
    }
}

class AgentHttpException(
    val status: Int,
    val rawBody: String,
    val errorCode: String? = extractErrorCode(rawBody),
    val errorMessage: String? = extractErrorMessage(rawBody),
) : IOException("HTTP $status: $rawBody") {
    val isDomainNotFound: Boolean
        get() = status == 404 && errorCode == "not_found"

    companion object {
        internal fun extractErrorCode(body: String): String? {
            val trimmed = body.trim()
            if (!trimmed.startsWith("{")) return null
            return runCatching {
                val root = Json.parseToJsonElement(trimmed) as? JsonObject ?: return null
                val errObj = root["error"] as? JsonObject ?: return null
                (errObj["code"] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotEmpty() }
            }.getOrNull()
        }

        internal fun extractErrorMessage(body: String): String? {
            val trimmed = body.trim()
            if (!trimmed.startsWith("{")) return null
            return runCatching {
                val root = Json.parseToJsonElement(trimmed) as? JsonObject ?: return null
                val nested = (root["error"] as? JsonObject)?.get("message")?.let { it as? JsonPrimitive }?.contentOrNull
                val directErr = (root["error"] as? JsonPrimitive)?.contentOrNull
                val topMsg = (root["message"] as? JsonPrimitive)?.contentOrNull
                (nested ?: directErr ?: topMsg)?.trim()?.takeIf { it.isNotEmpty() }
            }.getOrNull()
        }
    }
}

/**
 * Enforces strict transport encryption in both Debug and Release builds while still
 * allowing WireGuard-encrypted Tailscale routes (`http://100.64.0.0/10:8767`) and
 * loopback (`127.0.0.1`, `localhost`, `::1`).
 */
internal object StrictCleartextGuardInterceptor : Interceptor {
    fun isCleartextAllowed(scheme: String, host: String, port: Int): Boolean {
        if (!scheme.equals("http", ignoreCase = true)) return true
        return PairingCode.isLoopback(host) || (PairingCode.isTailnetHost(host) && port == 8767)
    }

    override fun intercept(chain: Interceptor.Chain): Response {
        val url = chain.request().url
        if (!isCleartextAllowed(url.scheme, url.host, url.port)) {
            throw IOException("Cleartext HTTP blocked for ${url.host}:${url.port} (only loopback or Tailscale :8767 permitted)")
        }
        return chain.proceed(chain.request())
    }
}
