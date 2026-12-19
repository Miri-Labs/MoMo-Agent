package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentControl
import com.momoagent.android.data.ConnectionRoute
import com.momoagent.android.data.ConnectionRouteCatalog
import com.momoagent.android.data.ContextSource
import com.momoagent.android.data.ContextWindow
import com.momoagent.android.data.DeviceTelemetrySnapshot
import com.momoagent.android.data.MacSpeechSettings
import com.momoagent.android.data.ReportedDirectEndpoint
import com.momoagent.android.data.StrictCleartextGuardInterceptor
import com.momoagent.android.data.VoiceprintBindRequest
import com.momoagent.android.ui.validAuthorizationUrl
import java.io.IOException
import java.util.UUID
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class V0838ParityHardeningTest {
    private lateinit var server: MockWebServer
    private lateinit var api: AgentApi

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        api = AgentApi()
    }

    @After
    fun tearDown() {
        server.shutdown()
    }

    private fun connection(): AgentConnection {
        val base = server.url("/").toString().trimEnd('/')
        return AgentConnection(
            workspaceID = "ws-1",
            assistantID = "asst-1",
            instanceID = "inst-1",
            baseURL = base,
            dataURL = "$base/context",
            eventTransport = "sse",
        )
    }

    @Test
    fun strictCleartextGuardAllowsLoopbackAndTailscale8767AndBlocksOtherHttp() {
        assertTrue(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "127.0.0.1", 8767))
        assertTrue(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "localhost", 51234))
        assertTrue(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "::1", 8767))
        assertTrue(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "100.64.0.1", 8767))
        assertTrue(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "100.127.255.254", 8767))
        assertTrue(StrictCleartextGuardInterceptor.isCleartextAllowed("https", "example.com", 443))

        // Must reject non-Tailscale cleartext and wrong-port Tailscale cleartext.
        assertFalse(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "example.com", 80))
        assertFalse(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "192.168.1.20", 8767))
        assertFalse(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "100.64.0.1", 8080))
        assertFalse(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "100.63.255.254", 8767))
        assertFalse(StrictCleartextGuardInterceptor.isCleartextAllowed("http", "100.128.0.1", 8767))

        // Network interceptors run after TCP connect. Resolve a forbidden hostname locally
        // and verify no bearer-bearing request is written to the socket.
        val localApi = AgentApi(okhttp3.OkHttpClient.Builder().dns(object : okhttp3.Dns {
            override fun lookup(hostname: String) = listOf(java.net.InetAddress.getByName("127.0.0.1"))
        }).proxy(java.net.Proxy.NO_PROXY).build())
        val base = "http://forbidden.invalid:${server.port}"
        val badConn = connection().copy(baseURL = base, dataURL = "$base/context")
        server.enqueue(MockResponse().setBody("{}"))
        val result = runCatching { localApi.snapshot(badConn, "cred") }
        assertEquals(0, server.requestCount)
        assertTrue(result.isFailure)
        assertTrue(result.exceptionOrNull() is IOException)
        assertTrue(result.exceptionOrNull()?.message.orEmpty().contains("Cleartext HTTP blocked"))
    }

    @Test
    fun connectionRouteCatalogPreservesReportedTlsFingerprint() {
        val primary = ConnectionRoute.from(
            baseURL = "http://100.64.0.2:8767",
            dataURL = "http://100.64.0.2:8767/context",
            network = "tailscale",
        )!!
        val catalog = ConnectionRouteCatalog(primary)
        val lanPin = "a".repeat(64)
        val changed = catalog.learn(
            reported = listOf(
                ReportedDirectEndpoint(
                    baseURL = "https://192.168.1.42:8767",
                    dataURL = "https://192.168.1.42:8767/context",
                    network = "lan",
                    tlsSHA256 = lanPin,
                ),
            ),
            backupRelayEnabled = false,
        )
        assertTrue(changed)
        val learnedLan = catalog.routes.first { it.baseURL.contains("192.168.1.42") }
        assertEquals(lanPin, learnedLan.tlsSHA256)
    }

    @Test
    fun controlsAndSpeechAndVoiceprintsAndConnectorsAndTelemetryEndpointsMatchMacWireContract() {
        val conn = connection()

        // 1. Interactive control response (approval + clarify)
        server.enqueue(MockResponse().setBody("""{"status":"ok"}"""))
        api.respondControl(
            conn,
            "cred",
            runID = "run-1",
            control = AgentControl(kind = "approval", promptID = "req-1", prompt = "Allow tool?"),
            executionGeneration = 2,
            answer = "once",
        )
        val ctrlReq = server.takeRequest(2, TimeUnit.SECONDS)!!
        assertEquals("POST", ctrlReq.method)
        assertEquals("/v1/runs/run-1/approval", ctrlReq.path)
        val ctrlBody = ctrlReq.body.readUtf8()
        assertTrue(ctrlBody.contains("\"request_id\":\"req-1\""))
        assertTrue(ctrlBody.contains("\"choice\":\"once\""))

        // 2. Resolve unknown run & retry work report
        server.enqueue(MockResponse().setBody("""{"status":"ok"}"""))
        api.resolveUnknownRun(conn, "cred", runID = "run-7", admissionID = "adm-1", executionGeneration = 3)
        val resolveReq = server.takeRequest(2, TimeUnit.SECONDS)!!
        assertEquals("/v1/runs/run-7/resolve-unknown", resolveReq.path)
        assertTrue(resolveReq.body.readUtf8().contains("\"admission_id\":\"adm-1\""))

        server.enqueue(MockResponse().setBody("""{"status":"ok"}"""))
        api.retryWorkReport(conn, "cred", workID = "work-9", operationID = "op-9")
        val retryReq = server.takeRequest(2, TimeUnit.SECONDS)!!
        assertEquals("/momo/v1/conversation/work/work-9/report-retry", retryReq.path)
        assertEquals("op-9", retryReq.getHeader("Idempotency-Key"))

        // 3. Mac Speech Settings GET + PATCH
        server.enqueue(
            MockResponse().setBody(
                """{"paused":false,"language_hint":"zh","custom_hotwords":["MoMo","Antigravity"],"audio_retention_days":30,"vad_threshold":0.45,"speaker_lock_threshold":0.72}""",
            ),
        )
        val speech = api.speechSettings(conn, "cred")
        assertEquals("zh", speech.languageHint)
        assertEquals(listOf("MoMo", "Antigravity"), speech.customHotwords)
        assertEquals(30, speech.audioRetentionDays)
        assertEquals("/context/v1/speech/settings", server.takeRequest(2, TimeUnit.SECONDS)!!.path)

        server.enqueue(
            MockResponse().setBody(
                """{"paused":true,"language_hint":"auto","custom_hotwords":[],"audio_retention_days":0,"vad_threshold":0.5,"speaker_lock_threshold":0.75}""",
            ),
        )
        val updated = api.updateSpeechSettings(conn, "cred", MacSpeechSettings(paused = true, languageHint = "auto"))
        assertTrue(updated.paused)
        val patchReq = server.takeRequest(2, TimeUnit.SECONDS)!!
        assertEquals("PATCH", patchReq.method)
        assertEquals("/context/v1/speech/settings", patchReq.path)

        // 4. Voiceprints list & bind speaker
        server.enqueue(
            MockResponse().setBody(
                """{"profiles":[{"id":"vp-1","name":"Alice","is_owner":false,"sample_count":3,"total_clean_seconds":14.5,"samples":[]}]}""",
            ),
        )
        val profiles = api.voiceprintProfiles(conn, "cred")
        assertEquals(1, profiles.size)
        assertEquals("Alice", profiles.first().name)
        assertEquals("/context/v1/voiceprints/profiles", server.takeRequest(2, TimeUnit.SECONDS)!!.path)

        server.enqueue(
            MockResponse().setBody(
                """{"success":true,"source_id":"transcript/sess-1","profile_id":"vp-1","target_name":"Alice","updated_span_count":4}""",
            ),
        )
        val bound = api.bindTranscriptSpeaker(
            conn,
            "cred",
            VoiceprintBindRequest(
                sourceID = "transcript/sess-1",
                spanIDs = listOf("span-2"),
                targetName = "Alice",
                enrollVoiceprint = true,
                scope = "cluster",
            ),
        )
        assertTrue(bound.success)
        assertEquals(4, bound.updatedSpanCount)
        val bindReq = server.takeRequest(2, TimeUnit.SECONDS)!!
        assertEquals("/context/v1/voiceprints/bind-transcript", bindReq.path)
        val bindBody = bindReq.body.readUtf8()
        assertTrue(bindBody.contains("\"enroll_voiceprint\":true"))

        // 5. Connectors status
        server.enqueue(
            MockResponse().setBody(
                """{"connectors":{"email":{"connected":true,"provider":"gmail","account_label":"me@example.com","item_count":42},"feishu":{"connected":false}}}""",
            ),
        )
        val connectors = api.connectorsStatus(conn, "cred")
        assertTrue(connectors.connectors.email.connected)
        assertEquals(42, connectors.connectors.email.itemCount)
        assertFalse(connectors.connectors.feishu.connected)
        assertEquals("/context/v1/connectors", server.takeRequest(2, TimeUnit.SECONDS)!!.path)

        // 6. Device telemetry sync
        val deviceID = UUID.randomUUID().toString()
        server.enqueue(MockResponse().setBody("""{"device_id":"$deviceID","revision":5}"""))
        val receipt = api.syncDeviceTelemetry(
            conn,
            "cred",
            DeviceTelemetrySnapshot(
                deviceID = deviceID,
                revision = 5L,
                state = "enabled",
                observedAt = 1730000000.0,
                timezone = "Asia/Shanghai",
                phone = DeviceTelemetrySnapshot.PhoneTelemetry(
                    batteryLevel = 0.85,
                    batteryState = "charging",
                    lowPowerMode = false,
                    thermalState = 0,
                    freeStorageBytes = 8_000_000_000L,
                ),
            ),
        )
        assertEquals(deviceID, receipt.deviceID)
        assertEquals(5L, receipt.revision)
        val telReq = server.takeRequest(2, TimeUnit.SECONDS)!!
        assertEquals("/context/v1/device-telemetry", telReq.path)
        assertTrue(telReq.body.readUtf8().contains("\"battery_state\":\"charging\""))
    }

    @Test
    fun telemetryConflictUsesNewerRevisionAndRespectsDisableDuringSend() = runBlocking {
        val deviceID = UUID.randomUUID().toString()
        val conn = connection()
        server.enqueue(MockResponse().setResponseCode(409))
        server.enqueue(MockResponse().setBody("""{"device_id":"$deviceID","revision":2}"""))
        var enabled = true
        val publisher = TelemetryPublisher(deviceID, { DeviceTelemetrySnapshot.PhoneTelemetry() }) {
            enabled = false
            api.syncDeviceTelemetry(conn, "cred", it)
        }
        publisher.publish { enabled }
        val first = server.takeRequest(2, TimeUnit.SECONDS)!!.body.readUtf8()
        val retry = server.takeRequest(2, TimeUnit.SECONDS)!!.body.readUtf8()
        assertTrue(first.contains("\"state\":\"enabled\""))
        assertTrue(first.contains("\"phone\":"))
        assertTrue(retry.contains("\"state\":\"disabled\""))
        assertFalse(retry.contains("\"phone\":"))
        val revision = Regex("\"revision\":([0-9]+)")
        assertTrue(revision.find(retry)!!.groupValues[1].toLong() > revision.find(first)!!.groupValues[1].toLong())
    }

    @Test
    fun mobileOAuthUsesNonLoopbackClientAndOnlyLaunchesHttps() {
        val url = "https://auth.example.com/authorize?state=123"
        server.enqueue(MockResponse().setBody("""{"authorize_url":"$url"}"""))
        assertTrue(validAuthorizationUrl(api.startEmailConnectorOAuth(connection(), "cred", "gmail")))
        val start = server.takeRequest(2, TimeUnit.SECONDS)!!
        assertEquals("/context/v1/connectors/email/oauth/start", start.path)
        assertTrue(start.body.readUtf8().contains("\"client\":\"ios\""))
        for (unsafe in listOf("", "http://127.0.0.1/", "javascript:alert(1)", "intent://example.org", "https:///no-host", "https://a@b/")) {
            assertFalse(validAuthorizationUrl(unsafe))
        }
    }

    @Test
    fun contextStoreBuildsCrossDayRangeMarkdownExport() = runBlocking {
        val zone = ZoneId.systemDefault()
        val day1Sec = LocalDateTime.of(2026, 10, 29, 22, 0).atZone(zone).toInstant().epochSecond.toDouble()
        val day2Sec = LocalDateTime.of(2026, 10, 30, 9, 0).atZone(zone).toInstant().epochSecond.toDouble()
        val day3Sec = LocalDateTime.of(2026, 10, 31, 14, 0).atZone(zone).toInstant().epochSecond.toDouble()

        val source1 = ContextSource(
            id = "transcript/s1",
            revision = "r1",
            recordedAt = day1Sec,
            windows = listOf(
                ContextWindow(
                    id = "w1",
                    sourceID = "transcript/s1",
                    sourceRevision = "r1",
                    recordedAt = day1Sec,
                    endAt = day1Sec + 900.0,
                    naturalDay = "2026-10-29",
                    offset = 0,
                    end = 22,
                    preview = "Evening notes",
                ),
            ),
        )
        val source2 = ContextSource(
            id = "transcript/s2",
            revision = "r2",
            recordedAt = day2Sec,
            windows = listOf(
                ContextWindow(
                    id = "w2",
                    sourceID = "transcript/s2",
                    sourceRevision = "r2",
                    recordedAt = day2Sec,
                    endAt = day2Sec + 1200.0,
                    naturalDay = "2026-10-30",
                    offset = 0,
                    end = 23,
                    preview = "Morning standup",
                ),
            ),
        )
        val source3 = ContextSource(
            id = "transcript/s3",
            revision = "r3",
            recordedAt = day3Sec,
            windows = listOf(
                ContextWindow(
                    id = "w3",
                    sourceID = "transcript/s3",
                    sourceRevision = "r3",
                    recordedAt = day3Sec,
                    endAt = day3Sec + 600.0,
                    naturalDay = "2026-10-31",
                    offset = 0,
                    end = 18,
                    preview = "Should be excluded",
                ),
            ),
        )

        server.enqueue(
            MockResponse().setBody(
                """{"source_revision":"r1","text":"Late night discussion.","spans":[{"id":"sp1","recorded_at":$day1Sec,"text":"Late night discussion.","speaker":"Me"}]}""",
            ),
        )
        server.enqueue(
            MockResponse().setBody(
                """{"source_revision":"r2","text":"Ship Android APK today.","spans":[{"id":"sp2","recorded_at":$day2Sec,"text":"Ship Android APK today.","speaker":"Alice"}]}""",
            ),
        )

        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val store = ContextStore(api, scope, connection(), "cred")
            val rangeStart = LocalDateTime.of(2026, 10, 29, 21, 0).atZone(zone).toInstant().epochSecond.toDouble()
            val rangeEnd = LocalDateTime.of(2026, 10, 30, 12, 0).atZone(zone).toInstant().epochSecond.toDouble()
            val md = store.buildRangeTranscriptMarkdown(
                titleLabel = "2026-10-29 → 2026-10-30",
                startEpochSec = rangeStart,
                endEpochSec = rangeEnd,
                sources = listOf(source1, source2, source3),
                meLabel = "Me",
            )

            assertTrue(md.contains("Late night discussion."))
            assertTrue(md.contains("Ship Android APK today."))
            assertTrue(md.contains("Alice"))
            assertFalse(md.contains("Should be excluded"))
        } finally {
            scope.cancel()
        }
    }
}
