package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.ContextMemory
import com.momoagent.android.ui.groupMemoriesByFolder
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class MemoryTreeAndDesktopSdpTest {
    @get:Rule
    val tempDir = TemporaryFolder()

    @Test
    fun groupsMemoriesIntoCanonicalFolderHierarchy() {
        val memories = listOf(
            ContextMemory(id = "1", kind = "note", path = "journal/2026-10-30.md", text = "Day note"),
            ContextMemory(id = "2", kind = "note", path = "MEMORY.md", text = "Root memory"),
            ContextMemory(id = "3", kind = "note", path = "people/lin.md", text = "Lin prefers concise briefs"),
            ContextMemory(id = "4", kind = "note", path = "projects/android.md", text = "v0.8.38 parity"),
            ContextMemory(id = "5", kind = "note", path = "topics/webrtc.md", text = "Dual DataChannels"),
        )
        val groups = groupMemoriesByFolder(memories)
        assertEquals(listOf("root", "projects", "people", "topics", "journal"), groups.map { it.id })
        assertEquals(listOf("MEMORY.md"), groups[0].notes.map { it.path })
        assertEquals(listOf("projects/android.md"), groups[1].notes.map { it.path })
    }

    @Test
    fun contextStoreSupportsIncrementalSinceRevisionDeltaAndDiskCache() = runBlocking {
        val cacheFile = File(tempDir.root, "context-cache.json")
        var callCount = 0
        var sawSinceRevision = false

        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                if (path.contains("/v1/memories")) {
                    callCount += 1
                    return if (path.contains("since_revision=10")) {
                        sawSinceRevision = true
                        MockResponse().setBody(
                            """
                            {
                              "base_revision": 10,
                              "revision": 12,
                              "items": [
                                {"id":"m-new","path":"projects/apk.md","text":"Shipped v0.8.38","revision":12}
                              ],
                              "removed_ids": ["m-old"],
                              "has_more": false
                            }
                            """.trimIndent(),
                        )
                    } else {
                        MockResponse().setBody(
                            """
                            {
                              "revision": 10,
                              "items": [
                                {"id":"m-keep","path":"MEMORY.md","text":"Keep me","revision":9},
                                {"id":"m-old","path":"topics/obsolete.md","text":"Remove me","revision":10}
                              ],
                              "has_more": false
                            }
                            """.trimIndent(),
                        )
                    }
                }
                return MockResponse().setBody("""{"items":[],"has_more":false}""")
            }
        }
        server.start()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val base = server.url("").toString().trimEnd('/')
            val conn = AgentConnection(
                baseURL = base,
                dataURL = "$base/context",
                workspaceID = "ws-1",
                assistantID = "asst-1",
                instanceID = "inst-1",
            )
            val store = ContextStore(AgentApi(), scope, conn, "cred", cacheFile = cacheFile)
            store.loadMemories()
            waitUntil { !store.state.value.memoriesLoading && store.state.value.memoriesRevision == 10L }
            assertEquals(setOf("m-keep", "m-old"), store.state.value.memories.map { it.id }.toSet())

            // Second load uses since_revision=10, merges m-new and deletes m-old!
            store.loadMemories()
            waitUntil { !store.state.value.memoriesLoading && store.state.value.memoriesRevision == 12L }
            assertTrue("Expected incremental since_revision=10 query", sawSinceRevision)
            assertEquals(setOf("m-keep", "m-new"), store.state.value.memories.map { it.id }.toSet())
            assertTrue(cacheFile.exists())
        } finally {
            scope.cancel()
            server.shutdown()
        }
    }

    @Test
    fun desktopSdpSanitizerValidatesEnvelopeAndStripsInvalidCandidates() {
        val rawSdp = listOf(
            "v=0",
            "o=- 1 2 IN IP4 127.0.0.1",
            "s=-",
            "a=group:BUNDLE 0 1",
            "m=video 9 UDP/TLS/RTP/SAVPF 96",
            "a=fingerprint:sha-256 AA:BB:CC:DD",
            "a=rtcp-mux",
            "a=candidate:1 1 udp 2122260223 192.168.1.50 50000 typ host",
            "a=candidate:2 1 tcp 1518280447 192.168.1.50 9 typ host tcptype active",
            "a=candidate:3 1 udp 2122194687 198.18.0.42 50001 typ host",
            "a=candidate:4 1 udp 2122129151 169.254.1.2 50002 typ host",
            "a=candidate:5 1 udp 2122063615 127.0.0.1 50003 typ host",
            "a=candidate:6 1 udp 2122000000 100.64.12.34 50004 typ host",
            "a=candidate:7 1 udp 1686052607 203.0.113.9 50005 typ srflx raddr 192.168.1.50 rport 50000",
            "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
            "a=fingerprint:sha-256 AA:BB:CC:DD",
            "a=candidate:1 1 udp 2122260223 192.168.1.50 50000 typ host",
        ).joinToString("\r\n")

        assertTrue(DesktopSdpSanitizer.hasUsableUdpCandidate(rawSdp))
        val sanitized = DesktopSdpSanitizer.sanitize(rawSdp)
        assertTrue(sanitized.contains("192.168.1.50 50000 typ host"))
        assertTrue(sanitized.contains("100.64.12.34 50004 typ host"))
        assertTrue(sanitized.contains("203.0.113.9 50005 typ srflx"))
        assertFalse("TCP candidate must be stripped", sanitized.contains(" tcp "))
        assertFalse("Clash Fake-IP must be stripped", sanitized.contains("198.18.0.42"))
        assertFalse("Link-local IP must be stripped", sanitized.contains("169.254.1.2"))
        assertFalse("Loopback candidate must be stripped", sanitized.contains(" 127.0.0.1 50003"))
        assertTrue(sanitized.contains("a=end-of-candidates"))
    }

    @Test(expected = IllegalArgumentException::class)
    fun desktopSdpSanitizerRejectsUnexpectedAudioMediaSection() {
        val badSdp = """
            v=0
            a=group:BUNDLE 0 1 2
            m=video 9 UDP/TLS/RTP/SAVPF 96
            a=fingerprint:sha-256 AA:BB
            a=rtcp-mux
            m=audio 9 UDP/TLS/RTP/SAVPF 111
            m=application 9 UDP/DTLS/SCTP webrtc-datachannel
        """.trimIndent()
        DesktopSdpSanitizer.validateMediaEnvelope(badSdp)
    }

    private suspend fun waitUntil(predicate: () -> Boolean) {
        repeat(60) {
            if (predicate()) return
            delay(50)
        }
        assertTrue("Condition timed out", predicate())
    }
}
