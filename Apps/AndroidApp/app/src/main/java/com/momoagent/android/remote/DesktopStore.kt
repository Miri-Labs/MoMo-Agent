package com.momoagent.android.remote

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.DesktopControlBody
import com.momoagent.android.data.DesktopInputBody
import com.momoagent.android.data.DesktopInputEvent
import com.momoagent.android.data.DesktopStatus
import com.momoagent.android.data.DesktopVideoSignal
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableJob
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import org.webrtc.EglBase
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

enum class DesktopFailure { Revoked, Permissions, Busy, Ownership, Unavailable, Network }

internal fun DesktopVideoSignal.validatedAnswerSdp(offer: DesktopVideoSignal): String {
    require(version == 1 && nonce == offer.nonce) { "Unexpected desktop video answer" }
    return sdp
}

internal fun desktopShortcut(value: String, modifiers: Set<String>): DesktopInputEvent? {
    val char = value.singleOrNull() ?: return null
    if (modifiers.isEmpty() || char !in ' '..'~') return null
    val shifted = "~!@#\$%^&*()_+{}|:\"<>?".indexOf(char)
    val key = when {
        shifted >= 0 -> "`1234567890-=[]\\;',./"[shifted].toString()
        char == ' ' -> "space"
        else -> value.lowercase()
    }
    val flags = if (shifted >= 0) modifiers + "shift" else modifiers
    return DesktopInputEvent(kind = "key", key = key, modifiers = flags.sorted())
}

private const val MAX_TEXT_UNITS = 1024

internal fun desktopTextEvents(raw: String): Sequence<DesktopInputEvent> = sequence {
    raw.lineSequence().forEachIndexed { index, line ->
        if (index > 0) yield(DesktopInputEvent(kind = "key", key = "return"))
        var start = 0
        while (start < line.length) {
            var end = minOf(start + MAX_TEXT_UNITS, line.length)
            if (end < line.length && line[end - 1].isHighSurrogate() && line[end].isLowSurrogate()) end--
            yield(DesktopInputEvent(kind = "text", text = line.substring(start, end)))
            start = end
        }
    }
}

data class DesktopState(
    val status: DesktopStatus? = null,
    val picture: Bitmap? = null,
    val videoTrack: DesktopVideoFeed? = null,
    val eglBaseContext: EglBase.Context? = null,
    val videoWidth: Int = 0,
    val videoHeight: Int = 0,
    val telemetry: DesktopTelemetry? = null,
    val loading: Boolean = true,
    val streaming: Boolean = false,
    val claiming: Boolean = false,
    val failure: DesktopFailure? = null,
) {
    val hasLivePicture: Boolean get() = streaming && (videoTrack != null || picture != null)
    val permitted: Boolean get() = status?.approved == true && status.screen && status.input
    val controlling: Boolean get() = status?.owner == "you" && status.active
    val otherDevice: Boolean get() = status?.owner == "other"
    val canClaim: Boolean get() = hasLivePicture && permitted && !otherDevice && !controlling && !claiming && failure == null
}

@Serializable
private data class FastDesktopInputBody(
    val session: String,
    val event: DesktopInputEvent,
)

internal data class QueuedDesktopInput(
    val event: DesktopInputEvent,
    val generation: Int,
    val session: String,
)

/** Inputs belong to the frame generation and control session they were produced for. */
internal class DesktopInputQueue {
    private val entries = ArrayDeque<QueuedDesktopInput>()

    @Synchronized
    fun enqueue(entry: QueuedDesktopInput) {
        val last = entries.lastOrNull()
        if (entry.event.kind == "mouse_move" && last?.event?.kind == "mouse_move" &&
            last.generation == entry.generation && last.session == entry.session
        ) {
            entries.removeLast()
        } else if (entry.event.kind == "scroll" && last?.event?.kind == "scroll" &&
            last.generation == entry.generation && last.session == entry.session
        ) {
            val prev = entries.removeLast()
            val merged = entry.event.copy(
                delta = ((prev.event.delta ?: 0) + (entry.event.delta ?: 0)).coerceIn(-1_000, 1_000),
                deltaX = ((prev.event.deltaX ?: 0) + (entry.event.deltaX ?: 0)).coerceIn(-1_000, 1_000),
            )
            entries.addLast(entry.copy(event = merged))
            return
        } else if (entries.size >= 128) {
            entries.removeFirst()
        }
        entries.addLast(entry)
    }

    @Synchronized
    fun poll(generation: Int, session: String): QueuedDesktopInput? {
        while (true) {
            val entry = entries.pollFirst() ?: return null
            if (entry.generation == generation && entry.session == session) return entry
        }
    }

    @Synchronized
    fun isEmpty(): Boolean = entries.isEmpty()

    @Synchronized
    fun clear() = entries.clear()
}

private enum class WebRtcAttemptOutcome {
    ActiveEnded,
    NotPermittedOrBusy,
    UnavailableFallback,
}

/**
 * Dual-mode Remote Desktop session:
 * 1. Prefers Mac v0.8.38 `desktop/v2` WebRTC (HEVC/H.264 hardware stream + `"momo-desktop-v1"`
 *    ordered control channel + `"momo-desktop-fast-v1"` unordered zero-retransmit pointer/scroll channel).
 * 2. Automatically falls back to `desktop/v1` MJPEG HTTP stream + HTTP control/input whenever
 *    WebRTC UDP ICE is unreachable or `/desktop/v2/offer` is unavailable.
 */
class DesktopStore(
    private val api: AgentApi,
    private val connectionProvider: () -> AgentConnection,
    private val credential: String,
    private val appContext: Context? = null,
) {
    constructor(
        api: AgentApi,
        connection: AgentConnection,
        credential: String,
        appContext: Context? = null,
    ) : this(api, { connection }, credential, appContext)

    private val connection: AgentConnection get() = connectionProvider()
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }
    private var sessionJob: CompletableJob = SupervisorJob()
    private var scope = CoroutineScope(sessionJob + Dispatchers.IO)
    private val _state = MutableStateFlow(DesktopState())
    val state: StateFlow<DesktopState> = _state
    private var pollJob: Job? = null
    private var streamJob: Job? = null
    private var heartbeatJob: Job? = null
    private var inputJob: Job? = null
    private var watchdogJob: Job? = null
    @Volatile
    private var activeRtc: DesktopRtcClient? = null
    @Volatile
    private var tryWebRtcFirst: Boolean = appContext != null
    @Volatile
    private var lastFrameAt = 0L
    @Volatile
    private var pointerButtonsDown = 0
    private val inputGeneration = AtomicInteger(0)
    private val inputSignal = Channel<Unit>(Channel.CONFLATED)
    private val inputQueue = DesktopInputQueue()
    private val inputSequence = AtomicInteger(0)
    private val fastInputSequence = AtomicInteger(0)

    fun open() {
        if (pollJob?.isActive == true) return
        if (sessionJob.isCancelled) {
            sessionJob = SupervisorJob()
            scope = CoroutineScope(sessionJob + Dispatchers.IO)
        }
        lastFrameAt = 0L
        tryWebRtcFirst = appContext != null
        invalidateInputs()
        _state.value = DesktopState()
        pollJob = scope.launch { pollLoop() }
        streamJob = scope.launch { streamLoop() }
        watchdogJob = scope.launch { frameWatchdog() }
        if (inputJob?.isActive != true) inputJob = scope.launch { inputLoop() }
    }

    @Synchronized
    fun retry() {
        if (sessionJob.isCancelled) {
            open()
            return
        }
        pollJob?.cancel()
        streamJob?.cancel()
        closeRtc()
        _state.update { it.copy(picture = null, streaming = false, telemetry = null, loading = true, failure = null) }
        tryWebRtcFirst = appContext != null
        invalidateInputs()
        pollJob = scope.launch { pollLoop() }
        streamJob = scope.launch { streamLoop() }
        if (watchdogJob?.isActive != true) watchdogJob = scope.launch { frameWatchdog() }
        if (inputJob?.isActive != true) inputJob = scope.launch { inputLoop() }
    }

    @Synchronized
    fun close() {
        val status = _state.value.status
        val controlling = _state.value.controlling
        val rtc = activeRtc
        val currentConnection = runCatching { connection }.getOrNull()
        invalidateInputs()
        pollJob?.cancel(); streamJob?.cancel(); heartbeatJob?.cancel(); inputJob?.cancel(); watchdogJob?.cancel()
        pollJob = null; streamJob = null; heartbeatJob = null; inputJob = null; watchdogJob = null
        sessionJob.cancel()
        rtc?.let(::detachRtc)
        rtc?.close()
        if (controlling && status?.session != null && currentConnection != null) {
            val session = status.session
            CoroutineScope(Dispatchers.IO).launch {
                kotlinx.coroutines.withTimeoutOrNull(2_500L) {
                    runCatching {
                        val reset = DesktopInputEvent(kind = "reset", sequence = inputSequence.incrementAndGet())
                        try {
                            api.desktopInput(currentConnection, credential, session, reset, UUID.randomUUID().toString())
                        } finally {
                            api.desktopControl(currentConnection, credential, "release", session = session)
                        }
                    }
                }
            }
        }
        _state.value = DesktopState()
    }

    fun claim() {
        if (!_state.value.canClaim) return
        _state.update { it.copy(claiming = true, failure = null) }
        scope.launch {
            try {
                val next = performControl("claim", requestID = UUID.randomUUID().toString())
                applyStatus(next)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                fail(error)
            } finally {
                _state.update { it.copy(claiming = false) }
            }
        }
    }

    fun release() {
        val session = _state.value.status?.session ?: return
        if (_state.value.claiming) return
        _state.update { it.copy(claiming = true) }
        scope.launch {
            try {
                applyStatus(performControl("release", session = session))
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                fail(error)
            } finally {
                _state.update { it.copy(claiming = false) }
            }
        }
    }

    fun sendText(rawText: String) {
        desktopTextEvents(rawText).forEach(::send)
    }

    fun send(event: DesktopInputEvent) {
        val state = _state.value
        val status = state.status ?: return
        val session = status.session ?: return
        if (!state.hasLivePicture) return
        if (!state.controlling || !status.screen || !status.input) return

        when (event.kind) {
            "mouse_down" -> pointerButtonsDown += 1
            "mouse_up" -> pointerButtonsDown = (pointerButtonsDown - 1).coerceAtLeast(0)
            "reset" -> pointerButtonsDown = 0
        }

        // Fast-path: fire continuous hover mouse_move / scroll over unordered zero-retransmit DataChannel
        // ONLY when no pointer button is currently pressed and no reliable events are pending in-order.
        // This guarantees mouse_move never overtakes mouse_down/mouse_up during drags.
        val rtc = activeRtc
        val canUseFastPath = (event.kind == "scroll" && inputQueue.isEmpty()) ||
            (event.kind == "mouse_move" && pointerButtonsDown == 0 && inputQueue.isEmpty())
        if (rtc != null && rtc.isFastInputReady && canUseFastPath) {
            val fastSeq = fastInputSequence.incrementAndGet()
            val payload = json.encodeToString(
                FastDesktopInputBody(session = session, event = event.copy(sequence = fastSeq)),
            ).toByteArray(Charsets.UTF_8)
            if (rtc.sendFastInput(payload)) {
                return
            }
        }

        val seq = inputSequence.incrementAndGet()
        inputQueue.enqueue(
            QueuedDesktopInput(
                event = event.copy(sequence = seq),
                generation = inputGeneration.get(),
                session = session,
            ),
        )
        inputSignal.trySend(Unit)
    }

    private suspend fun pollLoop() {
        while (scope.isActive) {
            try {
                val next = performControl("status")
                applyStatus(next)
                _state.update {
                    it.copy(loading = false, failure = if (it.hasLivePicture) null else it.failure)
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                fail(error)
            }
            delay(if (activeRtc?.isControlReady == true) 4_000 else 2_000)
        }
    }

    private suspend fun streamLoop() = kotlinx.coroutines.coroutineScope {
        val receipts = DesktopFrameAcks(this) { route, receipt ->
            api.desktopFrameAck(route, credential, receipt.streamID, receipt.sequence)
        }
        var backoff = 700L
        while (isActive) {
            val ctx = appContext
            if (tryWebRtcFirst && ctx != null) {
                val outcome = runCatching { runWebRtcSession(ctx) }
                    .onFailure {
                        currentCoroutineContext().ensureActive()
                    }
                    .getOrDefault(WebRtcAttemptOutcome.UnavailableFallback)
                currentCoroutineContext().ensureActive()
                when (outcome) {
                    WebRtcAttemptOutcome.ActiveEnded -> {
                        backoff = 700L
                        delay(backoff)
                        continue
                    }
                    WebRtcAttemptOutcome.NotPermittedOrBusy -> {
                        // Do not permanently downgrade WebRTC when Mac lacks permissions or another device is active.
                        delay(1_500L)
                        continue
                    }
                    WebRtcAttemptOutcome.UnavailableFallback -> {
                        // Fall back to MJPEG for the remainder of this open cycle (re-tried on explicit retry()).
                        tryWebRtcFirst = false
                    }
                }
            }

            try {
                val streamRoute = connection
                api.desktopFrames(streamRoute, credential).collect { frame ->
                    val bitmap = BitmapFactory.decodeByteArray(frame.jpeg, 0, frame.jpeg.size)
                    if (bitmap != null) {
                        currentCoroutineContext().ensureActive()
                        lastFrameAt = System.currentTimeMillis()
                        _state.update {
                            it.copy(
                                picture = bitmap,
                                videoTrack = null,
                                videoWidth = bitmap.width,
                                videoHeight = bitmap.height,
                                telemetry = DesktopTelemetry(routeLabel = "MJPEG", resolution = "${minOf(bitmap.width, bitmap.height)}p"),
                                streaming = true,
                                loading = false,
                                failure = null,
                            )
                        }
                        receipts.offer(streamRoute, frame.streamID, frame.sequence)
                    }
                }
                backoff = 700L
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                loseFrames(error)
            }
            if (_state.value.streaming) loseFrames(null)
            delay(backoff)
            backoff = (backoff * 2).coerceAtMost(4_000)
        }
    }

    /**
     * Attempts a `desktop/v2` WebRTC session. Returns `true` if at least one video frame was rendered
     * (indicating WebRTC worked on this network path), or `false` if negotiation/ICE timed out and
     * caller should immediately fall back to `desktop/v1` MJPEG.
     */
    private suspend fun runWebRtcSession(context: Context): WebRtcAttemptOutcome {
        val status = try {
            api.desktopStatus(connection, credential)
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            fail(error)
            return if (classifyDesktopFailure(error) in setOf(DesktopFailure.Revoked, DesktopFailure.Permissions, DesktopFailure.Busy)) {
                WebRtcAttemptOutcome.NotPermittedOrBusy
            } else {
                WebRtcAttemptOutcome.UnavailableFallback
            }
        }
        applyStatus(status)
        if (!status.approved || !status.screen || status.owner == "other") {
            return WebRtcAttemptOutcome.NotPermittedOrBusy
        }

        var deliveredAnyFrame = false
        val peer = DesktopRtcClient(context, onClosed = ::detachRtc)
        try {
            val job = currentCoroutineContext()
            synchronized(this) {
                job.ensureActive()
                activeRtc = peer
                _state.update { it.copy(eglBaseContext = peer.eglBaseContext) }
            }
            val offerSdp = peer.createSanitizedOffer()
            val signal = DesktopVideoSignal(
                version = 1,
                nonce = UUID.randomUUID().toString().lowercase(),
                sdp = offerSdp,
            )
            val answer = api.desktopVideoOffer(connection, credential, signal)
            val answerSdp = answer.validatedAnswerSdp(signal)
            peer.applyRemoteAnswer(answerSdp)
            peer.waitForControlReady(timeoutMs = 8_000L)

            val firstFrameDeadline = System.currentTimeMillis() + 10_000L
            var lastTelemetryAt = 0L
            while (scope.isActive && activeRtc === peer && peer.isControlReady) {
                val now = System.currentTimeMillis()
                val frames = peer.framesReceived
                if (frames > 0) {
                    deliveredAnyFrame = true
                    lastFrameAt = peer.lastFrameMillis.takeIf { it > 0L } ?: now
                    _state.update {
                        if (activeRtc !== peer) return@update it
                        it.copy(
                            videoTrack = peer.videoTrack,
                            videoWidth = peer.videoWidth,
                            videoHeight = peer.videoHeight,
                            picture = null,
                            streaming = true,
                            loading = false,
                            failure = null,
                        )
                    }
                    if (now - lastFrameAt > 12_000L) break
                    if (now - lastTelemetryAt >= 2_000L) {
                        lastTelemetryAt = now
                        peer.collectTelemetry()?.let { stats ->
                            _state.update { if (activeRtc === peer) it.copy(telemetry = stats) else it }
                        }
                    }
                } else if (now > firstFrameDeadline) {
                    break
                }
                delay(100L)
            }
        } finally {
            detachRtc(peer)
            peer.close()
        }
        return if (deliveredAnyFrame) {
            WebRtcAttemptOutcome.ActiveEnded
        } else {
            WebRtcAttemptOutcome.UnavailableFallback
        }
    }

    @Synchronized
    private fun detachRtc(peer: DesktopRtcClient) {
        if (activeRtc !== peer) return
        activeRtc = null
        _state.update { it.copy(videoTrack = null, eglBaseContext = null, streaming = false, telemetry = null) }
    }

    private fun closeRtc() {
        val peer = activeRtc ?: return
        detachRtc(peer)
        peer.close()
    }

    private suspend fun performControl(
        operation: String,
        session: String? = null,
        requestID: String? = null,
    ): DesktopStatus {
        val rtc = activeRtc
        if (rtc != null && rtc.isControlReady) {
            return runCatching { controlOverRtc(rtc, operation, session, requestID) }.getOrElse { err ->
                if (err is AgentHttpException || err is CancellationException) throw err
                if (operation == "status") api.desktopStatus(connection, credential)
                else api.desktopControl(connection, credential, operation, session, requestID)
            }
        }
        return if (operation == "status") {
            api.desktopStatus(connection, credential)
        } else {
            api.desktopControl(connection, credential, operation, session, requestID)
        }
    }

    private suspend fun controlOverRtc(
        rtc: DesktopRtcClient,
        operation: String,
        session: String? = null,
        requestID: String? = null,
    ): DesktopStatus {
        val body = json.encodeToString(DesktopControlBody(session = session, requestID = requestID))
            .toByteArray(Charsets.UTF_8)
        val reply = rtc.request(operation, body)
        return json.decodeFromString(reply.toString(Charsets.UTF_8))
    }

    private suspend fun sendInputOverRtc(
        rtc: DesktopRtcClient,
        session: String,
        event: DesktopInputEvent,
    ) {
        val body = json.encodeToString(
            DesktopInputBody(session = session, eventID = UUID.randomUUID().toString(), event = event),
        ).toByteArray(Charsets.UTF_8)
        rtc.request("input", body)
    }

    private suspend fun inputLoop() {
        while (true) {
            inputSignal.receive()
            while (true) {
                val state = _state.value
                val status = state.status ?: break
                val session = status.session ?: break
                if (!state.hasLivePicture || !state.controlling) {
                    inputQueue.clear()
                    break
                }
                val queued = inputQueue.poll(inputGeneration.get(), session) ?: break
                try {
                    val rtc = activeRtc
                    if (rtc != null && rtc.isControlReady) {
                        sendInputOverRtc(rtc, session, queued.event)
                    } else {
                        api.desktopInput(connection, credential, session, queued.event, UUID.randomUUID().toString())
                    }
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    fail(error)
                    break
                }
            }
        }
    }

    private fun applyStatus(next: DesktopStatus) {
        val previous = _state.value.status
        if (previous != null && next.epoch < previous.epoch) {
            return
        }
        if (previous != null && (
                previous.session != next.session ||
                    previous.owner != next.owner ||
                    previous.active != next.active ||
                    previous.epoch != next.epoch
                )
        ) {
            invalidateInputs()
        }
        if (previous != null && previous.epoch != next.epoch) {
            inputSequence.set(next.inputSequence ?: 0)
            fastInputSequence.set(0)
        } else {
            val reported = next.inputSequence ?: 0
            inputSequence.updateAndGet { maxOf(it, reported) }
        }
        _state.update { it.copy(status = next, loading = false) }
        if (next.owner == "you" && next.active && next.session != null && _state.value.hasLivePicture) {
            startHeartbeat()
        } else {
            stopHeartbeat()
        }
    }

    private fun startHeartbeat() {
        if (heartbeatJob?.isActive == true) return
        heartbeatJob = scope.launch {
            while (isActive) {
                delay(5_000)
                val status = _state.value.status ?: break
                val session = status.session ?: break
                if (!_state.value.controlling || !_state.value.hasLivePicture) break
                try {
                    applyStatus(performControl("heartbeat", session = session))
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    fail(error)
                    break
                }
            }
            heartbeatJob = null
        }
    }

    private fun stopHeartbeat() {
        heartbeatJob?.cancel()
        heartbeatJob = null
    }

    private fun loseFrames(error: Throwable?) {
        invalidateInputs()
        stopHeartbeat()
        _state.update {
            it.copy(
                picture = null,
                videoTrack = null,
                streaming = false,
                loading = true,
                failure = error?.let(::classifyDesktopFailure) ?: DesktopFailure.Network,
            )
        }
    }

    private fun invalidateInputs() {
        pointerButtonsDown = 0
        inputGeneration.incrementAndGet()
        inputQueue.clear()
    }

    private suspend fun frameWatchdog() {
        while (scope.isActive) {
            delay(2_000)
            val stallBudgetMs = if (activeRtc != null) 12_000L else 4_000L
            if (_state.value.streaming && System.currentTimeMillis() - lastFrameAt > stallBudgetMs) {
                loseFrames(null)
            }
        }
    }

    private fun fail(error: Throwable) {
        _state.update { it.copy(loading = false, failure = classifyDesktopFailure(error)) }
    }

    fun pause() {
        close()
    }

}

internal fun classifyDesktopFailure(error: Throwable): DesktopFailure {
    if (error !is AgentHttpException) return DesktopFailure.Network
    val code = error.errorCode.orEmpty()
    val body = error.rawBody
    return when {
        code == "device_revoked" || body.contains("device_revoked") || error.status == 401 -> DesktopFailure.Revoked
        code == "desktop_permissions" || body.contains("desktop_permissions") -> DesktopFailure.Permissions
        code == "capture_busy" || body.contains("capture_busy") -> DesktopFailure.Busy
        code == "ownership_changed" || body.contains("ownership_changed") -> DesktopFailure.Ownership
        error.status == 403 -> DesktopFailure.Permissions
        else -> DesktopFailure.Unavailable
    }
}
