package com.momoagent.android.data

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.SocketTimeoutException
import java.net.URI
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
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

    private val roomLock = Any()
    @Volatile private var generation = 0L
    private var paused = false
    private val sessions = ConcurrentHashMap<SessionKey, RelaySession>()
    private val overflowSessions = ConcurrentHashMap.newKeySet<RelaySession>()
    private val idleReaper = java.util.concurrent.Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "momo-relay-reaper").apply { isDaemon = true }
    }

    init {
        idleReaper.scheduleAtFixedRate(
            {
                val now = System.currentTimeMillis()
                val expired = synchronized(roomLock) {
                    val primary = sessions.entries.mapNotNull { (key, session) ->
                        session.takeIf { it.isIdleExpired(now, IDLE_ROOM_TIMEOUT_MS) && sessions.remove(key, it) }
                    }
                    primary + overflowSessions.filter {
                        (it.isIdleExpired(now, OVERFLOW_IDLE_TIMEOUT_MS) || !it.isAlive()) && overflowSessions.remove(it)
                    }
                }
                expired.forEach { it.close() }
            },
            30L,
            30L,
            TimeUnit.SECONDS,
        )
    }

    suspend fun execute(
        endpoint: String,
        relayCode: String,
        method: String,
        path: String,
        headers: Map<String, String>,
        body: ByteArray? = null,
        timeoutMs: Long = DEFAULT_HEADER_TIMEOUT_MS,
        maxResponseBytes: Int = MAX_REQUEST_BODY_BYTES,
        idempotent: Boolean = method.equals("GET", ignoreCase = true) ||
            method.equals("HEAD", ignoreCase = true) ||
            headers.keys.any { it.equals("Idempotency-Key", ignoreCase = true) },
    ): RelayResponse {
        return openStream(endpoint, relayCode, method, path, headers, body, timeoutMs, idempotent).use { stream ->
            val buffer = ByteArrayOutputStream()
            while (true) {
                val chunk = withTimeoutOrNull(BODY_IDLE_TIMEOUT_MS) { stream.chunks.receiveCatching() }
                    ?: throw SocketTimeoutException("Relay response stalled")
                chunk.exceptionOrNull()?.let { throw it }
                val slice = chunk.getOrNull() ?: break
                if (buffer.size().toLong() + slice.size.toLong() > maxResponseBytes.toLong()) {
                    throw IOException("Relay response exceeds $maxResponseBytes byte limit")
                }
                buffer.write(slice)
            }
            RelayResponse(stream.status, stream.headers, buffer.toByteArray())
        }
    }

    suspend fun openStream(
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
        val requestGeneration = generation
        val maxBodyBytes = maxRequestBodyBytes(method, path)
        if (body != null && body.size > maxBodyBytes) {
            throw IOException("Request body exceeds ${maxBodyBytes / (1024 * 1024)} MiB relay limit")
        }
        val key = SessionKey(normalizeOrigin(endpoint), relayCode)
        var canRetry = idempotent
        while (true) {
            currentCoroutineContext().ensureActive()
            val id = UUID.randomUUID().toString()
            val call = InFlightCall()
            val attemptHeaders = headers + ("X-MoMo-Connection-Attempt" to UUID.randomUUID().toString())
            val session = reserveSession(key, requestGeneration, id, call)
            try {
                return session.openStream(id, call, method, path, attemptHeaders, body, headerTimeoutMs)
            } catch (error: RelayPreHeaderException) {
                // Socket failures retire themselves. A request-local timeout must not close sibling streams.
                val cause = error.cause ?: error
                val largeTimeout = cause is SocketTimeoutException && (body?.size ?: 0) > 32 * 1024
                if (!canRetry || largeTimeout) throw cause
                canRetry = false
            }
        }
    }

    fun closeAll(pause: Boolean = false) {
        val retiring = synchronized(roomLock) {
            generation++
            paused = pause
            val rooms = sessions.values.toMutableList().apply { addAll(overflowSessions) }
            sessions.clear()
            overflowSessions.clear()
            rooms
        }
        retiring.forEach { it.close() }
    }

    internal fun resume() = synchronized(roomLock) { paused = false }

    // Serialize selection and reservation, never the handshake or response wait.
    private fun reserveSession(key: SessionKey, epoch: Long, id: String, call: InFlightCall): RelaySession =
        synchronized(roomLock) {
            if (paused || generation != epoch) throw IOException("Relay transport closed")
            val existing = sessions[key]
            if (existing != null && existing.reserve(id, call)) return@synchronized existing
            val overflow = existing?.isAlive() == true
            val created = RelaySession(wsClient, json, key.origin, key.relayCode, closeWhenEmpty = overflow) { dead ->
                if (overflow) overflowSessions.remove(dead) else sessions.remove(key, dead)
            }
            check(created.reserve(id, call))
            if (overflow) overflowSessions.add(created) else sessions[key] = created
            try {
                created.connect()
            } catch (error: Exception) {
                created.close()
                throw error
            }
            created
        }

    private data class SessionKey(val origin: String, val relayCode: String)

    companion object {
        private const val HANDSHAKE_TIMEOUT_MS = 15_000L
        private const val CONTROL_SEND_TIMEOUT_MS = 10_000L
        private const val DEFAULT_HEADER_TIMEOUT_MS = 30_000L
        private const val MAX_HEADER_TIMEOUT_MS = 300_000L
        private const val BODY_IDLE_TIMEOUT_MS = 75_000L
        private const val IDLE_ROOM_TIMEOUT_MS = 90_000L
        private const val OVERFLOW_IDLE_TIMEOUT_MS = 10_000L
        private const val PING_INTERVAL_SECONDS = 20L
        private const val MAX_REQUEST_BODY_BYTES = 8 * 1024 * 1024
        private const val MAX_ATTACHMENT_REQUEST_BODY_BYTES = 50 * 1024 * 1024
        private const val SINGLE_FRAME_BODY_LIMIT = 256 * 1024
        private const val CHUNKED_REQUEST_SIZE = 48 * 1024
        private const val MAX_SEND_QUEUE_BYTES = 4L * 1024 * 1024
        private const val STREAM_BUFFER_CAPACITY = 1792
        private const val MAX_CONCURRENT_CALLS = 24

        internal fun maxRequestBodyBytes(method: String, path: String): Int {
            val cleanPath = (if (path.startsWith("/")) path else "/$path").substringBefore('?')
            if (method.equals("POST", ignoreCase = true) && cleanPath == "/momo/v1/conversation/attachments") {
                return MAX_ATTACHMENT_REQUEST_BODY_BYTES
            }
            return MAX_REQUEST_BODY_BYTES
        }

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

        fun reserve(id: String, call: InFlightCall): Boolean {
            if (!isAlive() || calls.size >= MAX_CONCURRENT_CALLS) return false
            lastActivityAtMs = System.currentTimeMillis()
            calls[id] = call
            // A socket failure may have drained calls concurrently with insertion.
            if (isAlive()) return true
            calls.remove(id)
            return false
        }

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

        suspend fun openStream(
            id: String,
            call: InFlightCall,
            method: String,
            path: String,
            headers: Map<String, String>,
            body: ByteArray?,
            headerTimeoutMs: Long,
        ): RelayStream {
            val handshakeBudget = headerTimeoutMs.coerceIn(1L, HANDSHAKE_TIMEOUT_MS)
            var ready = false
            val head = try {
                if (withTimeoutOrNull(handshakeBudget) { handshakeReady.await() } == null) {
                    val timeout = SocketTimeoutException("Relay handshake timed out")
                    if (handshakeBudget == HANDSHAKE_TIMEOUT_MS && handshakeReady.completeExceptionally(timeout)) {
                        failSession(timeout)
                    }
                    throw timeout
                }
                ready = true
                sendRequestFrames(id, method, path, headers, body)
                val boundedTimeout = headerTimeoutMs.coerceIn(1L, MAX_HEADER_TIMEOUT_MS)
                withTimeoutOrNull(boundedTimeout) { call.head.await() }
                    ?: throw SocketTimeoutException("Relay response headers timed out")
            } catch (error: Exception) {
                calls.remove(id)
                call.fail(error)
                if (ready) sendCancel(id)
                if (closeWhenEmpty && calls.isEmpty()) close()
                if (error is CancellationException) throw error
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

        private suspend fun sendRequestFrames(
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
                currentCoroutineContext().ensureActive()
                awaitSendBufferRoom()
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
            awaitSendBufferRoom()
            sendEncrypted(RelayFrame(t = "hreq_end", id = id))
        }

        // Pace chunked uploads well below OkHttp's 16 MiB WebSocket outbound queue ceiling
        // so concurrent multiplexed SSE/control frames never trigger a forced disconnect.
        private suspend fun awaitSendBufferRoom() {
            val deadline = System.currentTimeMillis() + BODY_IDLE_TIMEOUT_MS
            while (true) {
                currentCoroutineContext().ensureActive()
                val ws = socket ?: throw IOException("Relay socket not open")
                if (closed.get()) throw IOException("Relay session closed")
                if (ws.queueSize() <= MAX_SEND_QUEUE_BYTES) return
                if (System.currentTimeMillis() >= deadline) {
                    throw SocketTimeoutException("Relay upload queue stalled")
                }
                delay(15L)
            }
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
            calls.values.forEach { it.fail(error) }
            calls.clear()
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
