package com.momoagent.android.data

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.URI
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.CookieJar
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString

data class RelayResponse(
    val status: Int,
    val headers: Map<String, String>,
    val body: ByteArray,
)

class RelayStream(
    val status: Int,
    val headers: Map<String, String>,
    val chunks: ReceiveChannel<ByteArray>,
    private val onCancel: () -> Unit,
) : AutoCloseable {
    private val closed = AtomicBoolean(false)

    override fun close() {
        if (closed.compareAndSet(false, true)) {
            chunks.cancel()
            onCancel()
        }
    }
}

/**
 * Persistent multiplexed `relay-e2e/v1` WebSocket transport matching `RelayTransport.swift`
 * and `Apps/MacApp/Access/relay_access.py`.
 *
 * All application HTTP, SSE, and MJPEG requests share an authenticated E2E WebSocket
 * room at `wss://<host>/c/<routingToken>/__alma_e2e__` with serialized AES-256-GCM framing.
 */
class RelayTransport(
    private val baseClient: OkHttpClient = OkHttpClient.Builder().build(),
) {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = false
        explicitNulls = false
    }
    private val wsClient: OkHttpClient = baseClient.newBuilder()
        .connectTimeout(HANDSHAKE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .writeTimeout(CONTROL_SEND_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        .pingInterval(PING_INTERVAL_SECONDS, TimeUnit.SECONDS)
        .followRedirects(false)
        .followSslRedirects(false)
        .cookieJar(CookieJar.NO_COOKIES)
        .build()

    private val sessions = ConcurrentHashMap<SessionKey, RelaySession>()
    private val overflowSessions = ConcurrentHashMap.newKeySet<RelaySession>()
    private val idleReaper = java.util.concurrent.Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "momo-relay-reaper").apply { isDaemon = true }
    }

    init {
        idleReaper.scheduleAtFixedRate(
            {
                val now = System.currentTimeMillis()
                sessions.entries.forEach { (key, session) ->
                    if (session.isIdleExpired(now, IDLE_ROOM_TIMEOUT_MS)) {
                        if (sessions.remove(key, session)) {
                            session.close()
                        }
                    }
                }
                overflowSessions.forEach { session ->
                    if (session.isIdleExpired(now, OVERFLOW_IDLE_TIMEOUT_MS) || !session.isAlive()) {
                        if (overflowSessions.remove(session)) {
                            session.close()
                        }
                    }
                }
            },
            30L,
            30L,
            TimeUnit.SECONDS,
        )
    }

    fun execute(
        endpoint: String,
        relayCode: String,
        method: String,
        path: String,
        headers: Map<String, String>,
        body: ByteArray? = null,
        timeoutMs: Long = DEFAULT_HEADER_TIMEOUT_MS,
        idempotent: Boolean = method.equals("GET", ignoreCase = true) ||
            method.equals("HEAD", ignoreCase = true) ||
            headers.keys.any { it.equals("Idempotency-Key", ignoreCase = true) },
    ): RelayResponse {
        var attempt = 0
        var lastError: Exception? = null
        val maxAttempts = if (idempotent) 2 else 1
        while (attempt < maxAttempts) {
            attempt += 1
            val session = getOrCreateSession(endpoint, relayCode)
            try {
                return session.execute(method, path, headers, body, timeoutMs)
            } catch (error: RelayPreHeaderException) {
                evictSession(endpoint, relayCode, session)
                lastError = error.cause as? Exception ?: IOException(error.message, error)
                if (attempt >= maxAttempts) throw lastError
            } catch (error: Exception) {
                throw error
            }
        }
        throw lastError ?: IOException("Relay request failed")
    }

    fun openStream(
        endpoint: String,
        relayCode: String,
        method: String,
        path: String,
        headers: Map<String, String>,
        body: ByteArray? = null,
        headerTimeoutMs: Long = DEFAULT_HEADER_TIMEOUT_MS,
        idempotent: Boolean = method.equals("GET", ignoreCase = true) ||
            method.equals("HEAD", ignoreCase = true) ||
            headers.keys.any { it.equals("Idempotency-Key", ignoreCase = true) },
    ): RelayStream {
        val session = getOrCreateSession(endpoint, relayCode)
        return try {
            session.openStream(method, path, headers, body, headerTimeoutMs)
        } catch (error: RelayPreHeaderException) {
            evictSession(endpoint, relayCode, session)
            if (!idempotent) {
                throw error.cause as? Exception ?: IOException(error.message, error)
            }
            val retrySession = getOrCreateSession(endpoint, relayCode)
            try {
                retrySession.openStream(method, path, headers, body, headerTimeoutMs)
            } catch (second: RelayPreHeaderException) {
                evictSession(endpoint, relayCode, retrySession)
                throw second.cause as? Exception ?: IOException(second.message, second)
            }
        }
    }

    fun closeAll() {
        sessions.values.forEach { it.close() }
        sessions.clear()
        overflowSessions.forEach { it.close() }
        overflowSessions.clear()
    }

    private fun getOrCreateSession(endpoint: String, relayCode: String): RelaySession {
        val key = SessionKey(normalizeOrigin(endpoint), relayCode)
        while (true) {
            val existing = sessions[key]
            if (existing != null && existing.isAlive()) {
                if (existing.canAcceptCall()) return existing
                // Overflow beyond 24 concurrent calls: open a tracked short-lived room that self-closes when idle.
                lateinit var overflow: RelaySession
                overflow = RelaySession(wsClient, json, key.origin, relayCode, closeWhenEmpty = true) {
                    overflowSessions.remove(overflow)
                }
                overflowSessions.add(overflow)
                overflow.connect()
                return overflow
            }
            val created = RelaySession(wsClient, json, key.origin, relayCode) { dead ->
                sessions.remove(key, dead)
            }
            val raced = if (existing == null) {
                sessions.putIfAbsent(key, created)
            } else {
                if (sessions.replace(key, existing, created)) null else sessions[key]
            }
            if (raced == null) {
                created.connect()
                return created
            }
            if (raced.isAlive() && raced.canAcceptCall()) return raced
        }
    }

    private fun evictSession(endpoint: String, relayCode: String, session: RelaySession) {
        val key = SessionKey(normalizeOrigin(endpoint), relayCode)
        sessions.remove(key, session)
        session.close()
    }

    private data class SessionKey(val origin: String, val relayCode: String)

    companion object {
        private const val HANDSHAKE_TIMEOUT_MS = 15_000L
        private const val CONTROL_SEND_TIMEOUT_MS = 10_000L
        private const val DEFAULT_HEADER_TIMEOUT_MS = 30_000L
        private const val BODY_IDLE_TIMEOUT_MS = 75_000L
        private const val IDLE_ROOM_TIMEOUT_MS = 90_000L
        private const val OVERFLOW_IDLE_TIMEOUT_MS = 10_000L
        private const val PING_INTERVAL_SECONDS = 20L
        private const val MAX_REQUEST_BODY_BYTES = 8 * 1024 * 1024
        private const val SINGLE_FRAME_BODY_LIMIT = 256 * 1024
        private const val CHUNKED_REQUEST_SIZE = 48 * 1024
        private const val STREAM_BUFFER_CAPACITY = 256
        private const val MAX_CONCURRENT_CALLS = 24

        fun relayWebSocketUrl(endpoint: String, relayCode: String): String {
            val uri = URI(endpoint.trim())
            val wsScheme = when (uri.scheme?.lowercase()) {
                "https" -> "wss"
                "http" -> {
                    if (!PairingCode.isLoopback(uri.host)) {
                        throw IOException("Relay requires HTTPS")
                    }
                    "ws"
                }
                else -> throw IOException("Unsupported relay scheme: ${uri.scheme}")
            }
            val host = uri.host ?: throw IOException("Missing relay host")
            val portPart = if (uri.port != -1) ":${uri.port}" else ""
            val token = RelayCipher.routingToken(relayCode)
            return "$wsScheme://$host$portPart/c/$token/__alma_e2e__"
        }

        private fun normalizeOrigin(endpoint: String): String {
            val uri = URI(endpoint.trim())
            val portPart = if (uri.port != -1) ":${uri.port}" else ""
            return "${uri.scheme?.lowercase()}://${uri.host?.lowercase()}$portPart"
        }
    }

    private class RelaySession(
        private val client: OkHttpClient,
        private val json: Json,
        private val origin: String,
        private val relayCode: String,
        private val closeWhenEmpty: Boolean = false,
        private val onDead: (RelaySession) -> Unit,
    ) {
        private val cipher = RelayCipher(relayCode)
        private val sendLock = Any()
        private val handshakeReady = CompletableDeferred<Unit>()
        private val closed = AtomicBoolean(false)
        private val calls = ConcurrentHashMap<String, InFlightCall>()
        @Volatile
        private var socket: WebSocket? = null
        @Volatile
        private var lastActivityAtMs: Long = System.currentTimeMillis()

        fun isAlive(): Boolean = !closed.get()

        fun canAcceptCall(): Boolean = calls.size < MAX_CONCURRENT_CALLS

        fun isIdleExpired(nowMs: Long, maxIdleMs: Long): Boolean =
            isAlive() && calls.isEmpty() && nowMs - lastActivityAtMs >= maxIdleMs

        fun connect() {
            val wsUrl = relayWebSocketUrl(origin, relayCode)
            val request = Request.Builder().url(wsUrl).build()
            socket = client.newWebSocket(request, object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    try {
                        val hello = cipher.startHandshake()
                        if (!webSocket.send(hello)) {
                            failSession(IOException("Failed to send relay handshake"))
                        }
                    } catch (error: Exception) {
                        failSession(error)
                    }
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (handshakeReady.isCompleted) {
                        failSession(IOException("Unexpected text frame after relay handshake"))
                        return
                    }
                    try {
                        val okFrame = cipher.finishHandshake(text)
                        val sent = synchronized(sendLock) { webSocket.send(okFrame) }
                        if (!sent) {
                            failSession(IOException("Failed to complete relay handshake"))
                            return
                        }
                        handshakeReady.complete(Unit)
                    } catch (error: Exception) {
                        failSession(error)
                    }
                }

                override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                    lastActivityAtMs = System.currentTimeMillis()
                    if (!handshakeReady.isCompleted) {
                        failSession(IOException("Unexpected binary frame before relay handshake"))
                        return
                    }
                    try {
                        val plain = cipher.open(bytes.toByteArray()).toString(Charsets.UTF_8)
                        val frame = json.decodeFromString(RelayFrame.serializer(), plain)
                        handleIncomingFrame(frame)
                    } catch (error: Exception) {
                        failSession(error)
                    }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(1000, null)
                    failSession(IOException("Relay closed ($code)"))
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    failSession(IOException("Relay closed ($code)"))
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    failSession(t)
                }
            })
        }

        fun execute(
            method: String,
            path: String,
            headers: Map<String, String>,
            body: ByteArray?,
            timeoutMs: Long,
        ): RelayResponse {
            val stream = openStream(method, path, headers, body, timeoutMs)
            return stream.use { active ->
                val buffer = ByteArrayOutputStream()
                runBlocking {
                    while (true) {
                        val chunk = withTimeout(BODY_IDLE_TIMEOUT_MS) {
                            active.chunks.receiveCatching()
                        }
                        if (chunk.isClosed) {
                            val cause = chunk.exceptionOrNull()
                            if (cause != null) throw cause
                            break
                        }
                        buffer.write(chunk.getOrThrow())
                    }
                }
                RelayResponse(active.status, active.headers, buffer.toByteArray())
            }
        }

        fun openStream(
            method: String,
            path: String,
            headers: Map<String, String>,
            body: ByteArray?,
            headerTimeoutMs: Long,
        ): RelayStream {
            if (body != null && body.size > MAX_REQUEST_BODY_BYTES) {
                throw IOException("Request body exceeds 8 MiB relay limit")
            }
            if (calls.size >= MAX_CONCURRENT_CALLS) {
                throw RelayPreHeaderException(IOException("Relay room concurrency limit reached"))
            }
            val handshakeBudget = headerTimeoutMs.coerceIn(3_000L, HANDSHAKE_TIMEOUT_MS)
            try {
                runBlocking { withTimeout(handshakeBudget) { handshakeReady.await() } }
            } catch (error: Exception) {
                throw RelayPreHeaderException(error)
            }

            val id = UUID.randomUUID().toString().lowercase()
            val call = InFlightCall()
            lastActivityAtMs = System.currentTimeMillis()
            calls[id] = call

            try {
                sendRequestFrames(id, method, path, headers, body)
            } catch (error: Exception) {
                calls.remove(id)
                call.fail(error)
                if (closeWhenEmpty && calls.isEmpty()) close()
                throw RelayPreHeaderException(error)
            }

            val head = try {
                val boundedTimeout = headerTimeoutMs.coerceIn(3_000L, 120_000L)
                runBlocking { withTimeout(boundedTimeout) { call.head.await() } }
            } catch (error: Exception) {
                calls.remove(id)
                call.fail(error)
                sendCancel(id)
                if (closeWhenEmpty && calls.isEmpty()) close()
                if (!call.receivedServerError) {
                    throw RelayPreHeaderException(error)
                }
                throw error
            }

            return RelayStream(
                status = head.status,
                headers = head.headers,
                chunks = call.chunks,
                onCancel = {
                    val removed = calls.remove(id)
                    if (removed != null && !removed.finished) {
                        sendCancel(id)
                    }
                    if (closeWhenEmpty && calls.isEmpty()) close()
                },
            )
        }

        private fun sendRequestFrames(
            id: String,
            method: String,
            path: String,
            headers: Map<String, String>,
            body: ByteArray?,
        ) {
            val normalizedPath = if (path.startsWith("/")) path else "/$path"
            if (body == null || body.size <= SINGLE_FRAME_BODY_LIMIT) {
                sendEncrypted(
                    RelayFrame(
                        t = "hreq",
                        id = id,
                        method = method,
                        path = normalizedPath,
                        headers = headers,
                        b = body?.takeIf { it.isNotEmpty() }?.let { Base64.getEncoder().encodeToString(it) },
                    ),
                )
                return
            }
            sendEncrypted(
                RelayFrame(
                    t = "hreq_start",
                    id = id,
                    method = method,
                    path = normalizedPath,
                    headers = headers,
                ),
            )
            var offset = 0
            while (offset < body.size) {
                val end = minOf(body.size, offset + CHUNKED_REQUEST_SIZE)
                val slice = body.copyOfRange(offset, end)
                sendEncrypted(
                    RelayFrame(
                        t = "hreq_chunk",
                        id = id,
                        b = Base64.getEncoder().encodeToString(slice),
                    ),
                )
                offset = end
            }
            sendEncrypted(RelayFrame(t = "hreq_end", id = id))
        }

        private fun sendCancel(id: String) {
            if (!isAlive() || !handshakeReady.isCompleted) return
            runCatching { sendEncrypted(RelayFrame(t = "hcancel", id = id)) }
        }

        private fun sendEncrypted(frame: RelayFrame) {
            val encoded = json.encodeToString(RelayFrame.serializer(), frame).toByteArray(Charsets.UTF_8)
            synchronized(sendLock) {
                val ws = socket ?: throw IOException("Relay socket not open")
                if (closed.get()) throw IOException("Relay session closed")
                val wire = cipher.seal(encoded)
                if (!ws.send(wire.toByteString())) {
                    throw IOException("Failed to enqueue relay frame")
                }
            }
        }

        private fun handleIncomingFrame(frame: RelayFrame) {
            val id = frame.id ?: return
            val call = calls[id] ?: return
            when (frame.t) {
                "hres" -> {
                    val status = frame.status
                    if (status == null || status !in 100..599) {
                        calls.remove(id)
                        call.fail(IOException("Invalid relay response status"))
                        return
                    }
                    val loweredHeaders = frame.headers.orEmpty().entries.associate { (k, v) -> k.lowercase() to v }
                    call.head.complete(RelayResponseHead(status, loweredHeaders))
                }
                "hchunk" -> {
                    if (!call.head.isCompleted) {
                        calls.remove(id)
                        call.fail(IOException("Relay chunk arrived before headers"))
                        return
                    }
                    val encoded = frame.b.orEmpty()
                    val decoded = if (encoded.isEmpty()) ByteArray(0) else Base64.getDecoder().decode(encoded)
                    val sent = call.chunks.trySend(decoded)
                    if (sent.isFailure) {
                        calls.remove(id)
                        call.fail(IOException("Relay response buffer overflow"))
                        sendCancel(id)
                    }
                }
                "hend" -> {
                    calls.remove(id)
                    call.finished = true
                    if (!call.head.isCompleted) {
                        call.fail(IOException("Relay stream ended before headers"))
                    } else {
                        call.chunks.close()
                    }
                    if (closeWhenEmpty && calls.isEmpty()) close()
                }
                "herr" -> {
                    calls.remove(id)
                    call.finished = true
                    call.receivedServerError = true
                    call.fail(IOException(frame.message ?: "Relay request failed"))
                    if (closeWhenEmpty && calls.isEmpty()) close()
                }
            }
        }

        fun close() {
            failSession(IOException("Relay session closed"))
        }

        private fun failSession(cause: Throwable) {
            if (!closed.compareAndSet(false, true)) return
            val error = cause as? Exception ?: IOException(cause.message ?: "Relay failed", cause)
            handshakeReady.completeExceptionally(error)
            val pending = calls.values.toList()
            calls.clear()
            pending.forEach { it.fail(error) }
            runCatching { socket?.close(1000, null) }
            socket = null
            onDead(this)
        }
    }

    private data class RelayResponseHead(
        val status: Int,
        val headers: Map<String, String>,
    )

    private class InFlightCall {
        val head = CompletableDeferred<RelayResponseHead>()
        val chunks = Channel<ByteArray>(capacity = STREAM_BUFFER_CAPACITY)
        @Volatile
        var finished: Boolean = false
        @Volatile
        var receivedServerError: Boolean = false

        fun fail(cause: Throwable) {
            if (!head.isCompleted) {
                head.completeExceptionally(cause)
            }
            chunks.close(cause)
        }
    }

    private class RelayPreHeaderException(cause: Throwable) : IOException(cause.message, cause)
}

@Serializable
internal data class RelayFrame(
    val t: String,
    val id: String? = null,
    val method: String? = null,
    val path: String? = null,
    val headers: Map<String, String>? = null,
    val b: String? = null,
    val status: Int? = null,
    val message: String? = null,
)
