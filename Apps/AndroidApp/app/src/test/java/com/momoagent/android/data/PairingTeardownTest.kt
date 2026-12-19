package com.momoagent.android.data

import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Call
import okhttp3.EventListener
import okhttp3.OkHttpClient
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingTeardownTest {
    private fun connection(server: MockWebServer): AgentConnection {
        val base = server.url("/").toString().trimEnd('/')
        return AgentConnection("w", "a", "i", base, "$base/context")
    }

    @Test
    fun onlyUnauthorizedCountsAsAlreadyRevoked() {
        MockWebServer().use { server ->
            val api = AgentApi()
            val connection = connection(server)
            server.enqueue(MockResponse().setResponseCode(401))
            api.revoke(connection, "token")
            for (status in listOf(403, 404, 500)) {
                server.enqueue(MockResponse().setResponseCode(status))
                assertEquals(status, assertThrows(AgentHttpException::class.java) {
                    api.revoke(connection, "token")
                }.status)
            }
        }
    }

    @Test
    fun legacyFailureStillClearsCurrentVault() {
        var attempts = 0
        assertFalse(clearPairingPreferences({ false }, { attempts++; true }))
        assertThrows(IOException::class.java) {
            clearPairingPreferences({ throw IOException() }, { attempts++; true })
        }
        assertEquals(2, attempts)
        assertFalse(clearPairingPreferences({ true }, { false }))
        assertTrue(clearPairingPreferences({ true }, { true }))
    }

    @Test
    fun closeInterruptsPinnedBodyReadAndAllowsNewPairingAfterWipe() = runBlocking {
        MockWebServer().use { server ->
            val reading = CountDownLatch(1)
            val api = AgentApi(OkHttpClient.Builder().eventListener(object : EventListener() {
                override fun responseBodyStart(call: Call) { reading.countDown() }
            }).build())
            val connection = connection(server).copy(tlsSHA256 = "00".repeat(32))
            server.enqueue(MockResponse().setBody("{").setHeader("Content-Length", "100"))
            val rpc = async(Dispatchers.IO) {
                runCatching { api.revoke(connection, "token") }.exceptionOrNull()
            }
            try {
                assertTrue(reading.await(5, TimeUnit.SECONDS))
            } finally {
                api.closeTransports()
            }
            assertTrue(withTimeout(2_000L) { rpc.await() } is IOException)
            assertThrows(IOException::class.java) { api.revoke(connection, "token") }
            api.resumeTransports()
            server.enqueue(MockResponse().setBody("""{"revoked":true}"""))
            api.revoke(connection, "new-token")
            assertEquals(2, server.requestCount)
        }
    }

    @Test
    fun handshakeReservationsReleaseOnCancellationAndCloseFencesRetries() = runBlocking {
        MockWebServer().use { server ->
            val hellos = CountDownLatch(2)
            repeat(2) {
                server.enqueue(MockResponse().withWebSocketUpgrade(object : WebSocketListener() {
                    override fun onMessage(webSocket: WebSocket, text: String) { hellos.countDown() }
                    override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                        webSocket.close(1000, null)
                    }
                }))
            }
            val relay = RelayTransport()
            val endpoint = server.url("/").toString()
            fun pending() = async(start = CoroutineStart.UNDISPATCHED) {
                try {
                    val code = java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32))
                    relay.execute(endpoint, code, "GET", "/pending", emptyMap())
                    false
                } catch (_: IOException) {
                    true
                }
            }
            try {
                val calls = MutableList(24) { pending() }
                calls.removeAt(0).cancelAndJoin()
                calls.add(pending())
                calls.add(pending())
                assertTrue(hellos.await(5, TimeUnit.SECONDS))
                relay.closeAll()
                withTimeout(2_000L) { calls.forEach { assertTrue(it.await()) } }
                assertEquals(2, server.requestCount)
            } finally {
                relay.closeAll()
            }
        }
    }
}
