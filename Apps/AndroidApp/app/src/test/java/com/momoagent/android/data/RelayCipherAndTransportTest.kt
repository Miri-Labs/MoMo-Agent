package com.momoagent.android.data

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class RelayCipherAndTransportTest {
    private val testCode = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    private lateinit var server: MockWebServer

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
    }

    @After
    fun tearDown() {
        server.shutdown()
    }

    @Test
    fun routingTokenMatchesPythonRelayCryptoGoldenVector() {
        assertTrue(RelayCipher.isValidRelayCode(testCode))
        assertFalse(RelayCipher.isValidRelayCode("short"))
        assertFalse(RelayCipher.isValidRelayCode("a".repeat(44)))
        assertEquals("vzbvVADkpwvtGy9smuRm7g", RelayCipher.routingToken(testCode))
    }

    @Test
    fun handshakeSealOpenAndReplayProtectionWork() {
        val initiator = RelayCipher(testCode)
        val responder = TestRelayResponder(testCode)

        val clientHi = initiator.startHandshake()
        val serverHi = responder.acceptClientHi(clientHi)
        val clientOk = initiator.finishHandshake(serverHi)
        responder.verifyClientOk(clientOk)

        val c2sWire = initiator.seal("""{"t":"hreq","id":"1"}""".toByteArray(Charsets.UTF_8))
        assertEquals("""{"t":"hreq","id":"1"}""", responder.openFromClient(c2sWire).toString(Charsets.UTF_8))

        val s2cWire = responder.sealToClient("""{"t":"hend","id":"1"}""".toByteArray(Charsets.UTF_8))
        assertEquals("""{"t":"hend","id":"1"}""", initiator.open(s2cWire).toString(Charsets.UTF_8))

        assertThrows(SecurityException::class.java) {
            initiator.open(s2cWire)
        }
    }

    @Test
    fun wrongRelayCodeFailsHandshakeAuthentication() {
        val initiator = RelayCipher(testCode)
        val wrongCode = "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA"
        val responder = TestRelayResponder(wrongCode)

        val clientHi = initiator.startHandshake()
        val serverHi = responder.acceptClientHi(clientHi)
        assertThrows(SecurityException::class.java) {
            initiator.finishHandshake(serverHi)
        }
    }

    @Test
    fun agentApiRoutesSnapshotAndSseThroughRelayTransport() = runBlocking {
        val responder = TestRelayResponder(testCode)
        val json = Json { ignoreUnknownKeys = true; encodeDefaults = false; explicitNulls = false }
        server.enqueue(
            MockResponse().withWebSocketUpgrade(object : WebSocketListener() {
                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(1000, null)
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (!responder.ready) {
                        val reply = responder.handleHandshakeText(text)
                        if (reply != null) webSocket.send(reply)
                    }
                }

                override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                    val plain = responder.openFromClient(bytes.toByteArray()).toString(Charsets.UTF_8)
                    val req = json.decodeFromString(RelayFrame.serializer(), plain)
                    when {
                        req.t == "hreq" && req.path == "/momo/v1/conversation/snapshot" -> {
                            sendRelayResponse(
                                webSocket,
                                responder,
                                json,
                                req.id!!,
                                200,
                                mapOf("content-type" to "application/json"),
                                listOf("""{"conversation_id":"conv-relay","cursor":5,"messages":{"data":[{"id":"m1","seq":1,"role":"user","content":"你好"}],"has_more":true},"runs":[]}""".toByteArray(Charsets.UTF_8)),
                            )
                        }
                        req.t == "hreq" && req.path?.startsWith("/momo/v1/conversation/subscribe") == true -> {
                            // Deliberately split a multi-byte UTF-8 Chinese string across two chunks!
                            val event1 = "data: {\"conversation_id\":\"conv-relay\",\"kind\":\"ready\",\"head_cursor\":5}\n\n"
                            val event2 = "data: {\"conversation_id\":\"conv-relay\",\"kind\":\"resource.changed\",\"resource\":\"today\"}\n\n"
                            val event3 = "data: {\"conversation_id\":\"conv-relay\",\"cursor\":6,\"kind\":\"message.created\",\"message\":{\"id\":\"m2\",\"seq\":2,\"role\":\"assistant\",\"content\":\"中文分片测试\"}}\n\n"
                            val allBytes = (event1 + event2 + event3).toByteArray(Charsets.UTF_8)
                            val splitIdx = allBytes.size - 12
                            sendRelayResponse(
                                webSocket,
                                responder,
                                json,
                                req.id!!,
                                200,
                                mapOf("content-type" to "text/event-stream"),
                                listOf(
                                    allBytes.copyOfRange(0, splitIdx),
                                    allBytes.copyOfRange(splitIdx, allBytes.size),
                                ),
                            )
                        }
                    }
                }
            }),
        )

        val api = AgentApi()
        val base = server.url("/").toString().trimEnd('/')
        val conn = AgentConnection(
            workspaceID = "w",
            assistantID = "a",
            instanceID = "i",
            baseURL = base,
            dataURL = "$base/context",
            eventTransport = "sse",
            network = "relay",
            relayCode = testCode,
        )

        val snapshot = api.conversationSnapshot(conn, "secret-token")
        assertEquals("conv-relay", snapshot.conversationID)
        assertEquals(5, snapshot.cursor)
        assertTrue(snapshot.messages.hasMore)
        assertEquals("你好", snapshot.messages.data.single().content)

        val events = api.subscribe(conn, "secret-token", after = 5).take(3).toList()
        assertEquals("ready", events[0].kind)
        assertEquals(5, events[0].headCursor)
        assertEquals("resource.changed", events[1].kind)
        assertEquals("today", events[1].resource)
        assertEquals("message.created", events[2].kind)
        assertEquals("中文分片测试", events[2].message?.content)

        val req = server.takeRequest()
        assertEquals("/c/vzbvVADkpwvtGy9smuRm7g/__alma_e2e__", req.path)
        api.closeTransports()
    }

    @Test
    fun timedOutLargeUploadAndCancelledProbeLeaveLiveStreamIntact() = runBlocking {
        val responder = TestRelayResponder(testCode)
        val json = Json { ignoreUnknownKeys = true; explicitNulls = false }
        val requests = java.util.concurrent.LinkedBlockingQueue<RelayFrame>()
        val probeSeen = kotlinx.coroutines.CompletableDeferred<Unit>()
        var streamID: String? = null
        server.enqueue(MockResponse().withWebSocketUpgrade(object : WebSocketListener() {
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                responder.handleHandshakeText(text)?.let { webSocket.send(it) }
            }

            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                val frame = json.decodeFromString(RelayFrame.serializer(), responder.openFromClient(bytes.toByteArray()).decodeToString())
                requests.add(frame)
                fun send(response: RelayFrame) {
                    webSocket.send(responder.sealToClient(json.encodeToString(response).encodeToByteArray()).toByteString())
                }
                when {
                    frame.path == "/events" -> {
                        streamID = frame.id
                        send(RelayFrame(t = "hres", id = streamID, status = 200))
                    }
                    frame.path == "/probe" -> probeSeen.complete(Unit)
                    frame.t == "hcancel" && frame.id != streamID ->
                        send(RelayFrame(t = "hchunk", id = streamID, b = "b2s="))
                }
            }
        }))
        val relay = RelayTransport()
        val base = server.url("/").toString()
        try {
            relay.openStream(base, testCode, "GET", "/events", emptyMap()).use { stream ->
                val error = runCatching {
                    relay.execute(base, testCode, "POST", "/upload", mapOf("Idempotency-Key" to "test"),
                        ByteArray(32 * 1024 + 1), timeoutMs = 250L)
                }.exceptionOrNull()
                assertTrue(error is java.net.SocketTimeoutException)
                assertEquals("ok", stream.nextStreamChunk(2_000L)!!.decodeToString())
                val probe = launch { relay.execute(base, testCode, "GET", "/probe", emptyMap()) }
                kotlinx.coroutines.withTimeout(2_000L) {
                    probeSeen.await()
                    probe.cancelAndJoin()
                }
                assertEquals("ok", stream.nextStreamChunk(2_000L)!!.decodeToString())
                val calls = requests.filter { it.t == "hreq" }
                assertEquals(listOf("/events", "/upload", "/probe"), calls.map { it.path })
                assertEquals(3, calls.map { java.util.UUID.fromString(it.headers!!["X-MoMo-Connection-Attempt"]) }.distinct().size)
                assertEquals(1, server.requestCount)
            }
        } finally {
            relay.closeAll()
        }
    }

    @Test
    fun attachmentUploadAndDownloadWorkOverEncryptedRelayAndEnforcePerRouteBodyCaps() = runBlocking {
        assertEquals(50 * 1024 * 1024, RelayTransport.maxRequestBodyBytes("POST", "/momo/v1/conversation/attachments"))
        assertEquals(50 * 1024 * 1024, RelayTransport.maxRequestBodyBytes("post", "/momo/v1/conversation/attachments?foo=1"))
        assertEquals(8 * 1024 * 1024, RelayTransport.maxRequestBodyBytes("POST", "/momo/v1/conversation/messages"))
        assertEquals(8 * 1024 * 1024, RelayTransport.maxRequestBodyBytes("GET", "/momo/v1/conversation/attachments/abc"))

        val responder = TestRelayResponder(testCode)
        val json = Json { ignoreUnknownKeys = true; encodeDefaults = false; explicitNulls = false }
        // Exceed SINGLE_FRAME_BODY_LIMIT (256 KiB) to exercise multi-frame hreq_start -> hreq_chunk -> hreq_end path.
        val rawBytes = ByteArray(320 * 1024) { idx -> ((idx * 31 + 7) and 0xff).toByte() }
        val digest = MessageDigest.getInstance("SHA-256").digest(rawBytes)
            .joinToString("") { "%02x".format(java.util.Locale.ROOT, it) }
        val chunkedUploads = java.util.concurrent.ConcurrentHashMap<String, java.io.ByteArrayOutputStream>()
        val uploadHeaders = java.util.concurrent.atomic.AtomicReference<Map<String, String>>()
        val chunkFramesSeen = java.util.concurrent.atomic.AtomicInteger(0)

        server.enqueue(
            MockResponse().withWebSocketUpgrade(object : WebSocketListener() {
                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(1000, null)
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (!responder.ready) {
                        responder.handleHandshakeText(text)?.let(webSocket::send)
                    }
                }

                override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                    val frame = json.decodeFromString(
                        RelayFrame.serializer(),
                        responder.openFromClient(bytes.toByteArray()).toString(Charsets.UTF_8),
                    )
                    when (frame.t) {
                        "hreq_start" -> {
                            val id = frame.id!!
                            if (frame.method == "POST" && frame.path == "/momo/v1/conversation/attachments") {
                                uploadHeaders.set(frame.headers.orEmpty())
                                chunkedUploads[id] = java.io.ByteArrayOutputStream()
                            }
                        }
                        "hreq_chunk" -> {
                            val buf = chunkedUploads[frame.id!!]
                            if (buf != null && frame.b != null) {
                                chunkFramesSeen.incrementAndGet()
                                buf.write(Base64.getDecoder().decode(frame.b))
                            }
                        }
                        "hreq_end" -> {
                            val id = frame.id!!
                            val buf = chunkedUploads.remove(id)
                            if (buf != null) {
                                val received = buf.toByteArray()
                                val gotSha = MessageDigest.getInstance("SHA-256").digest(received)
                                    .joinToString("") { "%02x".format(java.util.Locale.ROOT, it) }
                                sendRelayResponse(
                                    webSocket,
                                    responder,
                                    json,
                                    id,
                                    200,
                                    mapOf("content-type" to "application/json"),
                                    listOf("""{"asset_sha256":"$gotSha","byte_count":${received.size},"media_type":"image/png"}""".toByteArray()),
                                )
                            }
                        }
                        "hreq" -> {
                            val id = frame.id!!
                            if (frame.method == "GET" && frame.path == "/momo/v1/conversation/attachments/$digest") {
                                val mid = rawBytes.size / 2
                                sendRelayResponse(
                                    webSocket,
                                    responder,
                                    json,
                                    id,
                                    200,
                                    mapOf("content-type" to "image/png"),
                                    listOf(rawBytes.copyOfRange(0, mid), rawBytes.copyOfRange(mid, rawBytes.size)),
                                )
                            }
                        }
                    }
                }
            }),
        )

        val api = AgentApi()
        val base = server.url("/").toString().trimEnd('/')
        val conn = AgentConnection(
            workspaceID = "w",
            assistantID = "a",
            instanceID = "i",
            baseURL = base,
            dataURL = "$base/context",
            eventTransport = "sse",
            network = "relay",
            relayCode = testCode,
        )
        try {
            val receipt = api.uploadConversationAttachment(conn, "secret-token", rawBytes, "image/png", "photo.png", "idem-up-1")
            assertEquals(digest, receipt.assetSha256)
            assertEquals(rawBytes.size, receipt.byteCount)
            assertTrue("Expected multi-frame chunked upload (>= 7 chunks), got ${chunkFramesSeen.get()}", chunkFramesSeen.get() >= 7)
            val headers = uploadHeaders.get()!!
            assertEquals("image/png", headers["Content-Type"])
            assertEquals("photo.png", headers["X-MoMo-Filename"])
            assertEquals("idem-up-1", headers["Idempotency-Key"])

            val downloaded = api.downloadConversationAttachment(conn, "secret-token", digest)
            assertTrue(downloaded.contentEquals(rawBytes))
        } finally {
            api.closeTransports()
        }
    }

    private fun sendRelayResponse(
        ws: WebSocket,
        responder: TestRelayResponder,
        json: Json,
        id: String,
        status: Int,
        headers: Map<String, String>,
        chunks: List<ByteArray>,
    ) {
        val hres = json.encodeToString(RelayFrame(t = "hres", id = id, status = status, headers = headers))
        ws.send(responder.sealToClient(hres.toByteArray(Charsets.UTF_8)).toByteString())
        for (chunk in chunks) {
            val hchunk = json.encodeToString(
                RelayFrame(t = "hchunk", id = id, b = Base64.getEncoder().encodeToString(chunk)),
            )
            ws.send(responder.sealToClient(hchunk.toByteArray(Charsets.UTF_8)).toByteString())
        }
        val hend = json.encodeToString(RelayFrame(t = "hend", id = id))
        ws.send(responder.sealToClient(hend.toByteArray(Charsets.UTF_8)).toByteString())
    }
}

/** Minimal responder mirroring `Apps/MacApp/Access/relay_crypto.py` for JVM tests. */
private class TestRelayResponder(private val code: String) {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = false; explicitNulls = false }
    private val random = SecureRandom()
    private var c2s: SecretKeySpec? = null
    private var s2c: SecretKeySpec? = null
    private var confirmI: ByteArray? = null
    private var sent = 0L
    private var received = -1L
    var ready = false
        private set

    fun handleHandshakeText(text: String): String? =
        if (c2s == null) acceptClientHi(text) else {
            verifyClientOk(text)
            null
        }

    fun acceptClientHi(clientHiText: String): String {
        val frame = json.decodeFromString(RelayHandshakeMessage.serializer(), clientHiText)
        require(frame.t == "hi")
        val peerPubRaw = RelayCipher.b64uDecode(frame.epk!!)
        val peerNonce = RelayCipher.b64uDecode(frame.n!!)
        val gen = KeyPairGenerator.getInstance("EC")
        gen.initialize(ECGenParameterSpec("secp256r1"), random)
        val pair = gen.generateKeyPair()
        val ownPubRaw = RelayCipher.encodeUncompressedPoint(pair.public as ECPublicKey)
        val ownNonce = ByteArray(16).also(random::nextBytes)
        val peerPub = RelayCipher.decodeUncompressedPoint(peerPubRaw, (pair.public as ECPublicKey).params)
        val ka = KeyAgreement.getInstance("ECDH")
        ka.init(pair.private)
        ka.doPhase(peerPub, true)
        val shared = ka.generateSecret()
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update(RelayCipher.PROTOCOL)
        digest.update(peerPubRaw)
        digest.update(ownPubRaw)
        digest.update(peerNonce)
        digest.update(ownNonce)
        val transcript = digest.digest()
        val salt = code.toByteArray(Charsets.UTF_8)
        c2s = SecretKeySpec(RelayCipher.hkdfSha256(shared, salt, "c2s|".toByteArray() + transcript, 32), "AES")
        s2c = SecretKeySpec(RelayCipher.hkdfSha256(shared, salt, "s2c|".toByteArray() + transcript, 32), "AES")
        val confirmR = RelayCipher.hkdfSha256(shared, salt, "confirm-r|".toByteArray() + transcript, 32)
        confirmI = RelayCipher.hkdfSha256(shared, salt, "confirm-i|".toByteArray() + transcript, 32)
        return json.encodeToString(
            RelayHandshakeMessage(
                t = "hi",
                epk = RelayCipher.b64uEncode(ownPubRaw),
                n = RelayCipher.b64uEncode(ownNonce),
                cr = RelayCipher.b64uEncode(confirmR),
            ),
        )
    }

    fun verifyClientOk(clientOkText: String) {
        val frame = json.decodeFromString(RelayHandshakeMessage.serializer(), clientOkText)
        require(frame.t == "ok")
        val ci = RelayCipher.b64uDecode(frame.ci!!)
        if (!MessageDigest.isEqual(ci, confirmI)) throw SecurityException("Bad ci")
        ready = true
    }

    @Synchronized
    fun sealToClient(plain: ByteArray): ByteArray {
        val iv = ByteBuffer.allocate(12).order(ByteOrder.BIG_ENDIAN).putInt(0).putLong(sent++).array()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, s2c, GCMParameterSpec(128, iv))
        val sealed = cipher.doFinal(plain)
        return iv + sealed
    }

    @Synchronized
    fun openFromClient(wire: ByteArray): ByteArray {
        val counter = ByteBuffer.wrap(wire, 4, 8).order(ByteOrder.BIG_ENDIAN).long
        require(counter > received)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, c2s, GCMParameterSpec(128, wire.copyOfRange(0, 12)))
        val plain = cipher.doFinal(wire, 12, wire.size - 12)
        received = counter
        return plain
    }
}
