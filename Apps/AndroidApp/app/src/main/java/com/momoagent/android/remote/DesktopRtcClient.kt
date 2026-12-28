package com.momoagent.android.remote

import android.content.Context
import android.util.Base64
import com.momoagent.android.data.AgentHttpException
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import org.webrtc.DataChannel
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.DefaultVideoEncoderFactory
import org.webrtc.EglBase
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.MediaStreamTrack
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RtpReceiver
import org.webrtc.RtpTransceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.VideoFrame
import org.webrtc.VideoSink
import org.webrtc.VideoTrack

data class DesktopTelemetry(
    val routeLabel: String,
    val rttMs: Int? = null,
    val fps: Int? = null,
    val codec: String? = null,
    val resolution: String? = null,
) {
    val compactBadge: String
        get() = buildList {
            add(routeLabel)
            rttMs?.let { add("${it}ms") }
            resolution?.let { add(it) }
            fps?.takeIf { it > 0 }?.let { add("${it}fps") }
            codec?.let { add(it) }
        }.joinToString(" · ")
}

@Serializable
internal data class DesktopControlPacket(
    val id: String,
    val operation: String,
    val body: String,
)

@Serializable
internal data class DesktopControlReply(
    val id: String,
    val status: Int,
    val body: String,
)

/**
 * Pure-Kotlin SDP validator and candidate sanitizer matching Mac `DesktopSDP.swift`.
 * Validates encrypted bundled video+application sections and strips TCP / Clash Fake-IP /
 * link-local / loopback candidates while retaining real LAN, IPv6, STUN srflx, and native
 * Tailscale VPN (`100.64.0.0/10`) UDP candidates.
 */
object DesktopSdpSanitizer {
    private const val MAX_SDP_BYTES = 131_072

    fun validateMediaEnvelope(sdp: String) {
        val bytes = sdp.toByteArray(Charsets.UTF_8)
        require(bytes.size <= MAX_SDP_BYTES) { "SDP exceeds size limit" }
        val mediaSections = sdp.lineSequence()
            .map { it.trim() }
            .filter { it.startsWith("m=") }
            .map { it.substringBefore(' ') }
            .toList()
        require(mediaSections == listOf("m=video", "m=application")) {
            "Unexpected SDP media sections: $mediaSections"
        }
        require(sdp.contains("a=fingerprint:sha-256 ")) { "Missing DTLS SHA-256 fingerprint" }
        require(sdp.contains("a=group:BUNDLE ")) { "Missing BUNDLE group" }
        require(sdp.contains("a=rtcp-mux")) { "Missing rtcp-mux" }
    }

    fun hasUsableUdpCandidate(sdp: String): Boolean {
        for (raw in sdp.lineSequence()) {
            val line = raw.trim()
            if (!line.startsWith("a=candidate:")) continue
            if (isAllowedCandidateLine(line)) return true
        }
        return false
    }

    fun sanitize(sdp: String): String {
        validateMediaEnvelope(sdp)
        val out = mutableListOf<String>()
        var inMedia = false
        for (raw in sdp.lineSequence()) {
            val line = raw.trim()
            if (line.isEmpty() || line == "a=end-of-candidates" || line.startsWith("a=remote-candidates:")) {
                continue
            }
            if (line.startsWith("m=")) {
                if (inMedia) out += "a=end-of-candidates"
                inMedia = true
                out += line
                continue
            }
            if (line.startsWith("a=candidate:")) {
                if (isAllowedCandidateLine(line)) out += line
                continue
            }
            out += line
        }
        if (inMedia) out += "a=end-of-candidates"
        return out.joinToString("\r\n") + "\r\n"
    }

    private fun isAllowedCandidateLine(line: String): Boolean {
        val fields = line.split(' ').filter { it.isNotEmpty() }
        if (fields.size < 8) return false
        if (!fields[2].equals("udp", ignoreCase = true)) return false
        val ip = fields[4]
        val ipv4 = parseIPv4(ip)
        if (ipv4 != null) {
            if (isClashFakeIP(ipv4) || isLinkLocalIPv4(ipv4) || isLoopbackIPv4(ipv4)) return false
        } else {
            val lower = ip.lowercase()
            if (lower.startsWith("fe80:") || lower == "::1") return false
        }
        return true
    }

    private fun parseIPv4(text: String): IntArray? {
        val parts = text.split('.')
        if (parts.size != 4) return null
        val out = IntArray(4)
        for (i in 0 until 4) {
            val v = parts[i].toIntOrNull() ?: return null
            if (v !in 0..255) return null
            out[i] = v
        }
        return out
    }

    private fun isClashFakeIP(ip: IntArray): Boolean = ip[0] == 198 && (ip[1] == 18 || ip[1] == 19)
    private fun isLinkLocalIPv4(ip: IntArray): Boolean = ip[0] == 169 && ip[1] == 254
    private fun isLoopbackIPv4(ip: IntArray): Boolean = ip[0] == 127
}

// Compose may keep the previous frame's state after the peer has been disposed.
// Only the peer owns a native sink; the view binds to this Java-only relay.
class DesktopVideoFeed internal constructor() : VideoSink {
    private val renderer = AtomicReference<VideoSink?>()

    fun attach(view: VideoSink) = renderer.set(view)
    fun detach(view: VideoSink) { renderer.compareAndSet(view, null) }

    override fun onFrame(frame: VideoFrame) {
        renderer.get()?.onFrame(frame)
    }
}

internal fun desktopCodecPriority(mime: String, profile: String?): Int = when (mime.lowercase()) {
    "video/h265", "video/hevc" -> 0
    "video/h264" -> if (profile?.startsWith("64") == true) 1 else 2
    else -> 3
}

/**
 * Native WebRTC desktop/v2 client matching Mac `DesktopVideoHost.swift` and iOS `DesktopRTC.swift`:
 * - Unified-Plan, MAXBUNDLE, required RTCP-mux, UDP-only ICE with fast domestic+global STUN servers.
 * - Dual DataChannels: reliable ordered `"momo-desktop-v1"` for control/clicks/keys and
 *   unordered zero-retransmit `"momo-desktop-fast-v1"` for high-frequency pointer/scroll motion.
 * - Hardware-decoded `VideoTrack` bound to shared `EglBase` for `SurfaceViewRenderer`.
 */
class DesktopRtcClient(
    context: Context,
    private val onClosed: (DesktopRtcClient) -> Unit,
) {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val closed = AtomicBoolean(false)
    private val pending = ConcurrentHashMap<String, CompletableDeferred<ByteArray>>()
    private val frameCount = AtomicInteger(0)
    private val lastFrameAtMs = AtomicLong(0L)
    private val widthPx = AtomicInteger(0)
    private val heightPx = AtomicInteger(0)

    private var peerConnection: PeerConnection? = null
    private var controlChannel: DataChannel? = null
    private var fastChannel: DataChannel? = null
    private var remoteTrack: VideoTrack? = null
    @Volatile
    private var gatheringComplete = false

    val eglBaseContext: EglBase.Context
        get() = SharedWebRtc.eglBase(appContext).eglBaseContext

    private val appContext = context.applicationContext

    @Volatile private var controlOpen = false
    @Volatile private var fastOpen = false
    val isControlReady: Boolean get() = !closed.get() && controlOpen
    val isFastInputReady: Boolean get() = !closed.get() && fastOpen

    val framesReceived: Int
        get() = frameCount.get()

    val lastFrameMillis: Long
        get() = lastFrameAtMs.get()

    val videoTrack = DesktopVideoFeed()
    val videoWidth get() = widthPx.get()
    val videoHeight get() = heightPx.get()

    private val frameObserverSink = VideoSink { frame: VideoFrame ->
        val w = frame.rotatedWidth
        val h = frame.rotatedHeight
        widthPx.set(w)
        heightPx.set(h)
        lastFrameAtMs.set(System.currentTimeMillis())
        frameCount.incrementAndGet()
        videoTrack.onFrame(frame)
    }

    init {
        val factory = SharedWebRtc.factory(appContext)
        val iceServers = listOf(
            PeerConnection.IceServer.builder(DEFAULT_STUN_SERVERS).createIceServer(),
        )
        val config = PeerConnection.RTCConfiguration(iceServers).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            bundlePolicy = PeerConnection.BundlePolicy.MAXBUNDLE
            rtcpMuxPolicy = PeerConnection.RtcpMuxPolicy.REQUIRE
            tcpCandidatePolicy = PeerConnection.TcpCandidatePolicy.DISABLED
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
            iceCandidatePoolSize = 2
        }
        val pc = factory.createPeerConnection(config, PeerObserver())
            ?: throw IllegalStateException("Failed to create WebRTC PeerConnection")
        peerConnection = pc

        val transceiverInit = RtpTransceiver.RtpTransceiverInit(RtpTransceiver.RtpTransceiverDirection.RECV_ONLY)
        val transceiver = pc.addTransceiver(MediaStreamTrack.MediaType.MEDIA_TYPE_VIDEO, transceiverInit)
            ?: throw IllegalStateException("Failed to add recvonly video transceiver")
        preferDesktopVideoCodecs(factory, transceiver)

        val reliableInit = DataChannel.Init().apply { ordered = true }
        controlChannel = pc.createDataChannel(CONTROL_CHANNEL_LABEL, reliableInit)?.also { ch ->
            ch.registerObserver(ChannelObserver(ch, isFast = false))
        }
        val fastInit = DataChannel.Init().apply {
            ordered = false
            maxRetransmits = 0
        }
        pc.createDataChannel(FAST_CHANNEL_LABEL, fastInit)?.let { ch ->
            if (installFastChannel(ch)) ch.registerObserver(ChannelObserver(ch, isFast = true))
            else ch.dispose()
        }
    }

    private fun preferDesktopVideoCodecs(factory: PeerConnectionFactory, transceiver: RtpTransceiver) {
        runCatching {
            val caps = factory.getRtpReceiverCapabilities(MediaStreamTrack.MediaType.MEDIA_TYPE_VIDEO)
            val all = caps?.codecs.orEmpty()
            // Stable ordering retains RTX, RED, ULPFEC and every decoder fallback.
            val preferred = all.sortedBy { desktopCodecPriority(it.mimeType, it.parameters["profile-level-id"]) }
            if (preferred.isNotEmpty()) {
                transceiver.setCodecPreferences(preferred)
            }
        }
    }

    suspend fun createSanitizedOffer(): String = withContext(rtcDispatcher) {
        check(!closed.get())
        val pc = peerConnection ?: throw IllegalStateException("PeerConnection closed")
        val created = CompletableDeferred<SessionDescription>()
        pc.createOffer(
            object : SimpleSdpObserver() {
                override fun onCreateSuccess(sdp: SessionDescription) {
                    created.complete(sdp)
                }

                override fun onCreateFailure(error: String?) {
                    created.completeExceptionally(IllegalStateException(error ?: "createOffer failed"))
                }
            },
            MediaConstraints(),
        )
        val offer = withTimeout(5_000L) { created.await() }

        check(!closed.get())
        val setLocal = CompletableDeferred<Unit>()
        pc.setLocalDescription(
            object : SimpleSdpObserver() {
                override fun onSetSuccess() {
                    setLocal.complete(Unit)
                }

                override fun onSetFailure(error: String?) {
                    setLocal.completeExceptionally(IllegalStateException(error ?: "setLocalDescription failed"))
                }
            },
            offer,
        )
        withTimeout(5_000L) { setLocal.await() }

        // Wait for at least one usable UDP host candidate + brief bounded window (<= 650 ms) for STUN srflx.
        var hostSeenAtMs = 0L
        repeat(120) {
            if (closed.get()) throw IllegalStateException("Desktop WebRTC closed")
            val currentSdp = pc.localDescription?.description
            if (currentSdp != null && DesktopSdpSanitizer.hasUsableUdpCandidate(currentSdp)) {
                val now = System.currentTimeMillis()
                if (hostSeenAtMs == 0L) hostSeenAtMs = now
                val hasSrflx = currentSdp.contains(" typ srflx")
                if (gatheringComplete || (hasSrflx && now - hostSeenAtMs >= 40L) || now - hostSeenAtMs >= 650L) {
                    return@withContext DesktopSdpSanitizer.sanitize(currentSdp)
                }
            }
            delay(20L)
        }
        check(!closed.get())
        val finalSdp = pc.localDescription?.description
            ?: throw IllegalStateException("Timed out gathering ICE candidates")
        DesktopSdpSanitizer.sanitize(finalSdp)
    }

    suspend fun applyRemoteAnswer(answerSdp: String) = withContext(rtcDispatcher) {
        check(!closed.get())
        val pc = peerConnection ?: throw IllegalStateException("PeerConnection closed")
        val sanitized = DesktopSdpSanitizer.sanitize(answerSdp)
        val done = CompletableDeferred<Unit>()
        pc.setRemoteDescription(
            object : SimpleSdpObserver() {
                override fun onSetSuccess() {
                    done.complete(Unit)
                }

                override fun onSetFailure(error: String?) {
                    done.completeExceptionally(IllegalStateException(error ?: "setRemoteDescription failed"))
                }
            },
            SessionDescription(SessionDescription.Type.ANSWER, sanitized),
        )
        withTimeout(5_000L) { done.await() }
    }

    suspend fun waitForControlReady(timeoutMs: Long = 10_000L) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (closed.get()) throw IllegalStateException("Desktop WebRTC closed")
            if (isControlReady) return
            delay(25L)
        }
        throw IllegalStateException("Timed out waiting for WebRTC control channel")
    }

    suspend fun request(operation: String, bodyBytes: ByteArray = "{}".toByteArray(Charsets.UTF_8)): ByteArray = withContext(rtcDispatcher) {
        val channel = controlChannel
        if (!isControlReady || channel == null || channel.bufferedAmount() >= 65_536L || pending.size >= 32) {
            throw IllegalStateException("WebRTC control channel unavailable")
        }
        val id = UUID.randomUUID().toString().uppercase()
        val packet = DesktopControlPacket(
            id = id,
            operation = operation,
            body = Base64.encodeToString(bodyBytes, Base64.NO_WRAP),
        )
        val wire = json.encodeToString(packet).toByteArray(Charsets.UTF_8)
        if (wire.size > 32_768) throw IllegalArgumentException("Control payload too large")
        val deferred = CompletableDeferred<ByteArray>()
        pending[id] = deferred
        try {
            val sent = channel.send(DataChannel.Buffer(ByteBuffer.wrap(wire), false))
            if (!sent) {
                pending.remove(id)
                throw IllegalStateException("WebRTC control send failed")
            }
            withTimeoutOrNull(5_000L) { deferred.await() } ?: error("WebRTC control timeout")
        } finally {
            pending.remove(id)
        }
    }

    @Synchronized
    private fun installFastChannel(channel: DataChannel): Boolean {
        if (closed.get() || fastChannel != null) return false
        fastChannel = channel
        return true
    }

    @Synchronized
    fun sendFastInput(rawJsonBytes: ByteArray): Boolean {
        if (closed.get() || rawJsonBytes.size > 4_096) return false
        val ch = fastChannel ?: return false
        if (ch.state() != DataChannel.State.OPEN || ch.bufferedAmount() >= 16_384L) return false
        return ch.send(DataChannel.Buffer(ByteBuffer.wrap(rawJsonBytes), false))
    }

    suspend fun collectTelemetry(): DesktopTelemetry? = withContext(rtcDispatcher) {
        val pc = peerConnection ?: return@withContext null
        if (closed.get()) return@withContext null
        val deferred = CompletableDeferred<DesktopTelemetry>()
        pc.getStats { report ->
            var rttMs: Int? = null
            var fps: Int? = null
            var codec: String? = null
            var width: Int? = null
            var height: Int? = null
            var remoteIP = ""
            var remoteType = ""
            var localType = ""

            val statsMap = report.statsMap
            for (stat in statsMap.values) {
                when (stat.type) {
                    "inbound-rtp" -> {
                        (stat.members["framesPerSecond"] as? Number)?.let { fps = it.toInt() }
                        (stat.members["frameWidth"] as? Number)?.let { width = it.toInt() }
                        (stat.members["frameHeight"] as? Number)?.let { height = it.toInt() }
                    }
                    "codec" -> {
                        val mime = (stat.members["mimeType"] as? String).orEmpty().lowercase()
                        when {
                            mime.contains("265") || mime.contains("hevc") -> codec = "HEVC"
                            mime.contains("264") && codec == null -> codec = "H.264"
                        }
                    }
                    "transport" -> {
                        val pairID = stat.members["selectedCandidatePairId"] as? String
                        val pair = pairID?.let { statsMap[it] }
                        if (pair != null) {
                            (pair.members["currentRoundTripTime"] as? Number)?.let {
                                rttMs = (it.toDouble() * 1000.0).toInt()
                            }
                            val remoteID = pair.members["remoteCandidateId"] as? String
                            val remote = remoteID?.let { statsMap[it] }
                            remoteIP = (remote?.members?.get("address") as? String)
                                ?: (remote?.members?.get("ip") as? String)
                                ?: ""
                            remoteType = (remote?.members?.get("candidateType") as? String).orEmpty()
                            val localID = pair.members["localCandidateId"] as? String
                            val local = localID?.let { statsMap[it] }
                            localType = (local?.members?.get("candidateType") as? String).orEmpty()
                        }
                    }
                }
            }
            val routeLabel = when {
                remoteIP == "127.0.0.1" || remoteIP.startsWith("100.") -> "Tailnet"
                remoteType == "relay" || localType == "relay" -> "Relay"
                remoteType == "srflx" || localType == "srflx" || remoteType == "prflx" || localType == "prflx" -> "P2P"
                remoteType == "host" && remoteIP.isNotEmpty() -> "LAN"
                else -> "WebRTC"
            }
            val w = width
            val h = height
            val res = if (w != null && h != null && w > 0 && h > 0) {
                "${minOf(w, h)}p"
            } else {
                null
            }
            deferred.complete(DesktopTelemetry(routeLabel, rttMs, fps, codec, res))
        }
        withTimeoutOrNull(1_500L) { deferred.await() }
    }

    fun close() {
        if (!closed.compareAndSet(false, true)) return
        // Never dispose in a libwebrtc callback, or on the caller's cancellable scope.
        rtcExecutor.execute {
            onClosed(this)
            val err = IllegalStateException("Desktop WebRTC closed")
            pending.values.forEach { it.completeExceptionally(err) }
            pending.clear()
            runCatching { remoteTrack?.removeSink(frameObserverSink) }
            remoteTrack = null
            // Drain any synchronous fast send before releasing its native handle.
            val fast = synchronized(this) { fastChannel.also { fastChannel = null } }
            listOfNotNull(fast, controlChannel).forEach { channel ->
                runCatching { channel.unregisterObserver() }
                runCatching { channel.close() }
                runCatching { channel.dispose() }
            }
            controlChannel = null
            peerConnection?.dispose()
            peerConnection = null
        }
    }

    private fun handleControlMessage(bytes: ByteArray) {
        if (closed.get() || bytes.size > 32_768) {
            close()
            return
        }
        val reply = runCatching { json.decodeFromString<DesktopControlReply>(bytes.toString(Charsets.UTF_8)) }.getOrNull()
        if (reply == null) {
            close()
            return
        }
        val decodedBody = runCatching { Base64.decode(reply.body, Base64.DEFAULT) }.getOrDefault(ByteArray(0))
        val deferred = pending.remove(reply.id) ?: pending.remove(reply.id.uppercase()) ?: pending.remove(reply.id.lowercase())
        if (deferred != null) {
            if (reply.status == 200) {
                deferred.complete(decodedBody)
            } else {
                deferred.completeExceptionally(
                    AgentHttpException(reply.status, decodedBody.toString(Charsets.UTF_8).ifBlank { "HTTP ${reply.status}" }),
                )
            }
        }
    }

    private inner class ChannelObserver(
        private val channel: DataChannel,
        private val isFast: Boolean,
    ) : DataChannel.Observer {
        override fun onBufferedAmountChange(previousAmount: Long) = Unit

        override fun onStateChange() {
            if (closed.get()) return
            val state = channel.state()
            if (isFast) fastOpen = state == DataChannel.State.OPEN
            else controlOpen = state == DataChannel.State.OPEN
            if (!isFast && state == DataChannel.State.CLOSED) close()
        }

        override fun onMessage(buffer: DataChannel.Buffer) {
            if (isFast || closed.get() || buffer.binary) return
            if (buffer.data.remaining() > 32_768) return close()
            val data = ByteArray(buffer.data.remaining())
            buffer.data.get(data)
            handleControlMessage(data)
        }
    }

    private inner class PeerObserver : PeerConnection.Observer {
        override fun onSignalingChange(state: PeerConnection.SignalingState) = Unit
        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) {
            if (state == PeerConnection.IceConnectionState.FAILED || state == PeerConnection.IceConnectionState.CLOSED) {
                close()
            }
        }
        override fun onIceConnectionReceivingChange(receiving: Boolean) = Unit
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) {
            if (state == PeerConnection.IceGatheringState.COMPLETE) {
                gatheringComplete = true
            }
        }
        override fun onIceCandidate(candidate: IceCandidate) = Unit
        override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>) = Unit
        override fun onAddStream(stream: MediaStream) = Unit
        override fun onRemoveStream(stream: MediaStream) = Unit
        override fun onDataChannel(channel: DataChannel) {
            rtcExecutor.execute {
                if (closed.get()) {
                    channel.dispose()
                    return@execute
                }
                val fast = channel.label() == FAST_CHANNEL_LABEL
                val accepted = when {
                    fast -> installFastChannel(channel)
                    channel.label() == CONTROL_CHANNEL_LABEL && controlChannel == null -> {
                        controlChannel = channel
                        true
                    }
                    else -> false
                }
                if (!accepted) {
                    channel.dispose()
                    return@execute
                }
                val observer = ChannelObserver(channel, isFast = fast)
                channel.registerObserver(observer)
                observer.onStateChange()
            }
        }
        override fun onRenegotiationNeeded() = Unit
        override fun onAddTrack(receiver: RtpReceiver, mediaStreams: Array<out MediaStream>) {
            val track = receiver.track() as? VideoTrack ?: return
            if (closed.get()) return
            rtcExecutor.execute {
                if (closed.get()) return@execute
                remoteTrack?.removeSink(frameObserverSink)
                remoteTrack = track
                track.setEnabled(true)
                track.addSink(frameObserverSink)
            }
        }
    }

    private open class SimpleSdpObserver : SdpObserver {
        override fun onCreateSuccess(sdp: SessionDescription) = Unit
        override fun onSetSuccess() = Unit
        override fun onCreateFailure(error: String?) = Unit
        override fun onSetFailure(error: String?) = Unit
    }

    companion object {
        private val rtcExecutor = Executors.newSingleThreadExecutor { Thread(it, "DesktopRTC") }
        private val rtcDispatcher = rtcExecutor.asCoroutineDispatcher()
        const val CONTROL_CHANNEL_LABEL = "momo-desktop-v1"
        const val FAST_CHANNEL_LABEL = "momo-desktop-fast-v1"
        val DEFAULT_STUN_SERVERS = listOf(
            "stun:stun.miwifi.com:3478",
            "stun:stun.qq.com:3478",
            "stun:stun.cloudflare.com:3478",
        )
    }
}

private object SharedWebRtc {
    @Volatile
    private var initialized = false
    @Volatile
    private var egl: EglBase? = null
    @Volatile
    private var pcFactory: PeerConnectionFactory? = null

    @Synchronized
    fun eglBase(context: Context): EglBase {
        ensureInit(context)
        return egl ?: EglBase.create().also { egl = it }
    }

    @Synchronized
    fun factory(context: Context): PeerConnectionFactory {
        ensureInit(context)
        val base = eglBase(context)
        return pcFactory ?: PeerConnectionFactory.builder()
            .setVideoEncoderFactory(DefaultVideoEncoderFactory(base.eglBaseContext, true, true))
            .setVideoDecoderFactory(DefaultVideoDecoderFactory(base.eglBaseContext))
            .createPeerConnectionFactory()
            .also { pcFactory = it }
    }

    private fun ensureInit(context: Context) {
        if (initialized) return
        val options = PeerConnectionFactory.InitializationOptions.builder(context.applicationContext)
            .createInitializationOptions()
        PeerConnectionFactory.initialize(options)
        initialized = true
    }
}
