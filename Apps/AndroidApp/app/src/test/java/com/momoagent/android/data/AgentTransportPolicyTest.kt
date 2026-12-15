package com.momoagent.android.data

import java.net.SocketTimeoutException
import java.util.UUID
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentTransportPolicyTest {
    @Test
    fun tailscaleLabelCannotAuthorizeAnArbitraryCleartextEndpoint() {
        for (authority in listOf("100.64.0.1", "100.64.0.1:80", "example.com:8767", "127.0.0.1:8767")) {
            assertNull(ConnectionRoute.from("http://$authority", network = "tailscale"))
            assertNull(ConnectionRoute.from("http://100.64.0.2:8767", "http://$authority/context", "tailscale"))
        }
    }

    @Test
    fun directProbeRejectsRedirectsAndSendsFreshAttemptIds() = runBlocking {
        MockWebServer().use { server ->
            val route = ConnectionRoute.from(server.url("/").toString())!!
            val api = AgentApi()
            val attempts = List(2) {
                server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", server.url("/other")))
                val error = runCatching { api.pairIdentity(route) }.exceptionOrNull()
                assertEquals(302, (error as AgentHttpException).status)
                val request = server.takeRequest()
                assertEquals("/pair/identity", request.path)
                UUID.fromString(request.getHeader("X-MoMo-Connection-Attempt"))
            }
            assertNotEquals(attempts.first(), attempts.last())
        }
    }

    @Test
    fun mutationSuccessRequiresExplicitServerConfirmation() {
        MockWebServer().use { server ->
            val base = server.url("/").toString().trimEnd('/')
            val connection = AgentConnection(
                workspaceID = "w", assistantID = "a", instanceID = "i",
                baseURL = base, dataURL = "$base/context", eventTransport = "sse",
            )
            val api = AgentApi()
            server.enqueue(MockResponse().setBody("""{"revoked":false}"""))
            assertTrue(runCatching { api.revoke(connection, "token") }.exceptionOrNull() is java.io.IOException)
            server.enqueue(MockResponse().setBody("""{"revoked":true}"""))
            api.revoke(connection, "token")
            server.enqueue(MockResponse().setBody("""{"requeued_chunks":0}"""))
            val error = runCatching { api.requestRetranscribe(connection, "token", "source") }.exceptionOrNull()
            assertTrue(error is java.io.IOException)
            server.enqueue(MockResponse().setBody("""{"requeued_chunks":1}"""))
            api.requestRetranscribe(connection, "token", "source")
        }
    }

    @Test
    fun streamDistinguishesIdleTimeoutFromEndOfInput() = runBlocking {
        val channel = Channel<ByteArray>(1)
        val stream = RelayStream(200, emptyMap(), channel) {}
        channel.send(": keepalive\n\n".encodeToByteArray())
        assertTrue(stream.nextStreamChunk()!!.isNotEmpty())
        assertTrue(runCatching { stream.nextStreamChunk(20L) }.exceptionOrNull() is SocketTimeoutException)
        channel.close()
        assertNull(stream.nextStreamChunk())
    }
}
