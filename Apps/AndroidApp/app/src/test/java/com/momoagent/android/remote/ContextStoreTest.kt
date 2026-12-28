package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.ContextSource
import com.momoagent.android.data.ContextSpan
import com.momoagent.android.data.ContextWindow
import com.momoagent.android.data.VoiceprintRejectRequest
import java.time.LocalDateTime
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class ContextStoreTest {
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
            workspaceID = "w",
            assistantID = "a",
            instanceID = "i",
            baseURL = base,
            dataURL = base,
            eventTransport = "sse",
        )
    }

    private fun source(id: String, revision: String = "r-$id"): String =
        """{"id":"$id","revision":"$revision","recorded_at":1794540000.0,"total_characters":10,"preview":"preview $id","windows":[{"id":"w-$id","source_id":"$id","source_revision":"$revision","recorded_at":1794540000.0,"end_at":1794540060.0,"offset":0,"end":5,"total_characters":5,"preview":"window $id","summary":"summary $id"}]}"""

    private fun summaryDetail() = TranscriptDetail(
        source = ContextSource("95c8544c-d3ec-481c-a192-2571b07184f6/session", revision = "unrelated"),
        window = ContextWindow("session#span", recordedAt = 1000.75, timezoneOffset = -18000, offset = 2, end = 12),
        spans = listOf(
            ContextSpan("a", text = "\uD800\uDC00"), ContextSpan("b", text = "alpha"),
            ContextSpan("c", text = "beta"), ContextSpan("d", text = "excluded"),
        ),
        text = "Never send the whole source",
        complete = true,
    )

    @Test
    fun summariesUseMacWindowFingerprintAndStopPollingOnCompletion() = runBlocking {
        val fingerprint = "67c7f39a47ef6ce0009b2dfe644d6f1625530f95a7a030d05ce8e5eb90921566"
        val detail = summaryDetail()
        val store = ContextStore(api, this, connection(), "token")
        server.enqueue(MockResponse().setBody("""{"$fingerprint":{"id":"job","text":"cached"}}"""))
        store.lookupWindowSummary(detail.copy(complete = false))
        store.lookupWindowSummary(detail)
        withTimeout(5000) { store.state.first { it.windowSummaries[detail.summaryKey] == "cached" } }
        assertTrue(server.takeRequest().body.readUtf8().contains("\"$fingerprint\":\"$fingerprint\""))
        server.enqueue(MockResponse().setBody("""{"id":"job","state":"pending"}"""))
        server.enqueue(MockResponse().setBody("""{"id":"job","state":"done","text":"done"}"""))
        server.enqueue(MockResponse().setBody("""{"items":[]}"""))
        assertEquals("done", withTimeout(5000) { store.requestWindowSummary(detail).getOrThrow() })
        val body = server.takeRequest().body.readUtf8()
        assertTrue(body.contains("\"window_id\":\"1000--18000\""))
        assertTrue(body.contains("\"revision\":\"$fingerprint\""))
        assertTrue(body.contains("\"text\":\"alpha\\n\\nbeta\""))
        assertEquals("/v1/summaries?id=job", server.takeRequest().path)
    }

    @Test
    fun terminalSummaryFailuresNeverPoll() = runBlocking {
        val store = ContextStore(api, this, connection(), "token")
        for (state in listOf("needs_review", "superseded")) {
            server.enqueue(MockResponse().setBody("""{"id":"job","state":"$state"}"""))
            assertTrue(withTimeout(1500) { store.requestWindowSummary(summaryDetail()).isFailure })
        }
        assertEquals(2, server.requestCount)
    }

    @Test
    fun forgetUsesItemRevisionAndKeepsCachedListOnConflict() = runBlocking {
        server.enqueue(MockResponse().setBody("""{"revision":900,"items":[{"id":"m","text":"note","revision":7}]}"""))
        server.enqueue(MockResponse().setResponseCode(409))
        val store = ContextStore(api, this, connection(), "token")
        store.loadMemories()
        val memory = withTimeout(5000) { store.state.first { !it.memoriesLoading }.memories.single() }
        store.forgetMemory(memory)
        val state = withTimeout(5000) { store.state.first { it.memoriesFailure == ContextFailure.Mutation } }
        assertEquals(memory, state.memories.single())
        server.takeRequest()
        assertTrue(server.takeRequest().body.readUtf8().contains("\"base_revision\":7"))
    }

    @Test
    fun everyDeltaPageUsesOriginalManifestRevision() = runBlocking {
        server.enqueue(MockResponse().setBody("""{"revision":42,"items":[{"id":"old","text":"remove"}]}"""))
        server.enqueue(MockResponse().setBody("""{"revision":43,"base_revision":42,"items":[{"id":"a","text":"a"}],"next_cursor":"a"}"""))
        server.enqueue(MockResponse().setBody("""{"revision":43,"base_revision":42,"removed_ids":["old"],"items":[{"id":"b","text":"b"}]}"""))
        val store = ContextStore(api, this, connection(), "token")
        store.loadMemories()
        withTimeout(5000) { store.state.first { it.memoriesRevision == 42L } }
        store.loadMemories()
        val state = withTimeout(5000) { store.state.first { it.memoriesRevision == 43L } }
        assertEquals(listOf("a", "b"), state.memories.map { it.id })
        server.takeRequest()
        repeat(2) { assertEquals("42", server.takeRequest().requestUrl?.queryParameter("since_revision")) }
    }

    @Test
    fun rejectingSpeakerReopensFreshRevisionAfterManifestRefresh() = runBlocking {
        val store = ContextStore(api, this, connection(), "token")
        server.enqueue(MockResponse().setBody("""{"source_id":"s","source_revision":"r1","text":"old"}"""))
        server.enqueue(MockResponse().setBody("""{"success":true}"""))
        server.enqueue(MockResponse().setBody("""{"items":[${source("s", "r2")}]}"""))
        server.enqueue(MockResponse().setBody("""{"source_id":"s","source_revision":"r2","text":"fresh"}"""))
        store.openSource(ContextSource("s", "r1"), ContextWindow("w-s"))
        withTimeout(5000) { store.state.first { it.detail?.complete == true } }
        store.rejectTranscriptSpeaker(VoiceprintRejectRequest("s")).getOrThrow()
        val detail = withTimeout(5000) { store.state.first { it.detail?.text == "fresh" }.detail!! }
        assertEquals("r2", detail.source.revision)
        assertEquals("r2", detail.window?.sourceRevision)
    }

    @Test
    fun stickerRequestsCoalesceAndIntervalsMatchMac() = runBlocking {
        assertEquals(listOf(2, 3, 4, 6), illustrationIntervals)
        val store = ContextStore(api, this, connection(), "token")
        server.enqueue(MockResponse().setBody("asset"))
        val requests = List(2) { async { store.loadIllustrationImage("a".repeat(64)) } }
        requests.forEach { assertEquals("asset", it.await()?.decodeToString()) }
        assertEquals(1, server.requestCount)
    }

    @Test
    fun exportUsesLocalWindowClockAndRejectsPreviewFallback() = runBlocking {
        val store = ContextStore(api, this, connection(), "token")
        val source = ContextSource("s", "r", preview = "partial", windows = listOf(
            ContextWindow("w", recordedAt = 0.0, endAt = 60.0, timezoneOffset = 3600, end = 100),
        ))
        server.enqueue(MockResponse().setBody("""{"source_id":"s","source_revision":"r","spans":[
            {"id":"a","recorded_at":0,"text":"!!!"},
            {"id":"b","recorded_at":59.9,"text":"yes"},
            {"id":"c","recorded_at":60,"text":"outside"},
            {"id":"d","recorded_at":0,"timezone_offset":0,"text":"different zone"}]}"""))
        val start = LocalDateTime.of(1970, 1, 1, 1, 0)
        val markdown = store.buildRangeTranscriptMarkdown("range", null, null, listOf(source), "Me", start, start.plusMinutes(1))
        assertTrue(markdown.contains("01:00:59` yes"))
        assertTrue(listOf("!!!", "outside", "different zone").none { markdown.contains(it) })
        server.enqueue(MockResponse().setResponseCode(404))
        val failure = runCatching { store.buildRangeTranscriptMarkdown("range", null, null, listOf(source.copy(id = "missing")), "Me") }
        assertTrue(failure.isFailure)
    }

    @Test
    fun sourcesConsumeEveryCursorPage() = runBlocking {
        server.enqueue(MockResponse().setBody("""{"revision":1,"items":[${source("s1")}],"next_cursor":"s1"}"""))
        server.enqueue(MockResponse().setBody("""{"revision":1,"items":[${source("s2")}],"next_cursor":null}"""))
        val store = ContextStore(api, this, connection(), "token")
        store.loadSources()
        val state = withTimeout(5_000) { store.state.first { !it.sourcesLoading } }
        assertEquals(listOf("s1", "s2"), state.sources.map { it.id })
        assertEquals("w-s1", state.sources.first().windows.single().id)
        val first = server.takeRequest()
        val second = server.takeRequest()
        assertTrue(first.path.orEmpty().contains("/v1/sources?limit=200"))
        assertTrue(second.path.orEmpty().contains("after=s1"))
    }

    @Test
    fun memoriesReuseTheFirstRevisionWhilePaging() = runBlocking {
        server.enqueue(MockResponse().setBody("""{"revision":42,"items":[{"id":"m1","text":"one","kind":"note","path":"projects/atlas/brief.md"}],"next_cursor":"m1"}"""))
        server.enqueue(MockResponse().setBody("""{"revision":42,"items":[{"id":"m2","text":"two","kind":"note"}],"next_cursor":null}"""))
        val store = ContextStore(api, this, connection(), "token")
        store.loadMemories()
        val state = withTimeout(5_000) { store.state.first { !it.memoriesLoading } }
        assertEquals(listOf("m1", "m2"), state.memories.map { it.id })
        server.takeRequest()
        val second = server.takeRequest()
        assertTrue(second.path.orEmpty().contains("after=m1"))
        assertTrue(second.path.orEmpty().contains("revision=42"))
    }

    @Test
    fun searchesTheHostIndexWithoutDownloadingSources() = runBlocking {
        server.enqueue(MockResponse().setBody("""{"matches":[{"source_id":"lib/s1","source_revision":"r1","span_id":"p2","source_offset":6,"source_end":10,"speaker":"Alex","text":"beta"}]}"""))
        val store = ContextStore(api, this, connection(), "token")
        store.search("Alex")
        val hit = withTimeout(5_000) { store.state.first { !it.searchLoading }.searchHits.single() }
        assertEquals("r1", hit.source.revision)
        assertEquals("p2", hit.window.id)
        assertEquals(6, hit.window.offset)
        assertTrue(hit.snippet.contains("beta"))
        assertEquals("/v1/recordings/search", server.takeRequest().path)
        assertEquals(1, server.requestCount)
    }

    @Test
    fun olderHostsSearchEveryWindow() = runBlocking {
        val multiWindow = """{"id":"s1","revision":"r-s1","recorded_at":1794540000.0,"total_characters":10,"windows":[
            {"id":"w1","source_id":"s1","source_revision":"r-s1","recorded_at":1794540000.0,"end_at":1794540030.0,"offset":0,"end":5,"total_characters":5},
            {"id":"w2","source_id":"s1","source_revision":"r-s1","recorded_at":1794543600.0,"end_at":1794543630.0,"offset":6,"end":10,"total_characters":4}]}"""
        server.enqueue(MockResponse().setBody("""{"revision":1,"items":[$multiWindow],"next_cursor":null}"""))
        server.enqueue(MockResponse().setResponseCode(404))
        server.enqueue(
            MockResponse().setBody(
                """{"source_id":"s1","source_revision":"r-s1","text":"alpha\nbeta","offset":0,"end":10,"total_characters":10,"next_offset":null,"spans":[
                    {"id":"p1","recorded_at":1794540000.0,"text":"alpha","citation_url":"momoagent://source/x/p1?version=1&generation=1"},
                    {"id":"p2","recorded_at":1794543600.0,"text":"beta","citation_url":"momoagent://source/x/p2?version=1&generation=1"}]}""",
            ),
        )
        val store = ContextStore(api, this, connection(), "token")
        store.loadSources()
        withTimeout(5_000) { store.state.first { !it.sourcesLoading } }
        store.search("beta")
        val state = withTimeout(5_000) { store.state.first { !it.searchLoading && it.searchQuery == "beta" } }
        assertEquals(listOf("w2"), state.searchHits.map { it.window.id })
        assertTrue(state.searchHits.single().snippet.contains("beta"))
    }

    @Test
    fun detailLoadsEveryOffsetAndMergesSpans() = runBlocking {
        server.enqueue(
            MockResponse().setBody(
                """{"source_id":"s1","source_revision":"r-s1","text":"hello ","offset":0,"end":6,"total_characters":11,"truncated":true,"next_offset":6,"spans":[{"id":"p1","recorded_at":1794540000.0,"text":"hello ","citation_url":"momoagent://source/x/p1?version=1&generation=1"}]}""",
            ),
        )
        server.enqueue(
            MockResponse().setBody(
                """{"source_id":"s1","source_revision":"r-s1","text":"world","offset":6,"end":11,"total_characters":11,"truncated":false,"next_offset":null,"spans":[{"id":"p2","recorded_at":1794540001.0,"text":"world","citation_url":"momoagent://source/x/p2?version=1&generation=1"}]}""",
            ),
        )
        val store = ContextStore(api, this, connection(), "token")
        val source = com.momoagent.android.data.ContextSource(
            id = "s1",
            revision = "r-s1",
            recordedAt = 1794540000.0,
            totalCharacters = 11,
        )
        store.openSource(source)
        val state = withTimeout(5_000) { store.state.first { it.detail?.complete == true } }
        assertEquals("hello world", state.detail?.text)
        assertEquals(listOf("p1", "p2"), state.detail?.spans?.map { it.id })
        val first = server.takeRequest()
        val second = server.takeRequest()
        assertTrue(first.path.orEmpty().contains("offset=0"))
        assertTrue(second.path.orEmpty().contains("offset=6"))
    }

    @Test
    fun recordingLinkMatchesVersionAndWindow() = runBlocking {
        val session = "11111111-2222-3333-4444-555555555555"
        val span = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        server.enqueue(
            MockResponse().setBody(
                """{"revision":1,"items":[{"id":"lib/$session","revision":"r-source","recorded_at":1794540000.0,"total_characters":12,
                    "windows":[{"id":"w1","source_id":"lib/$session","source_revision":"r-source","recorded_at":1794540000.0,"end_at":1794540060.0,"offset":0,"end":6,"total_characters":12}]}],"next_cursor":null}""",
            ),
        )
        server.enqueue(
            MockResponse().setBody(
                """{"source_id":"lib/$session","source_revision":"r-source","text":"hello\nworld","offset":0,"end":12,"total_characters":12,"next_offset":null,"spans":[
                    {"id":"$span","recorded_at":1794540000.0,"text":"hello","citation_url":"momoagent://source/$session/$span?version=2&generation=0"}]}""",
            ),
        )
        val store = ContextStore(api, this, connection(), "token")
        val result = store.resolveRecordingLink(
            com.momoagent.android.data.RecordingLink(session, span, 2, 0),
        )
        assertTrue(result is RecordingLinkResult.Found)
        val found = result as RecordingLinkResult.Found
        assertEquals("w1", found.window?.id)
        server.enqueue(
            MockResponse().setBody(
                """{"source_id":"lib/$session","source_revision":"r-source","text":"hello\nworld","offset":0,"end":12,"total_characters":12,"next_offset":null,"spans":[
                    {"id":"$span","recorded_at":1794540000.0,"text":"hello","citation_url":"momoagent://source/$session/$span?version=2&generation=0"}]}""",
            ),
        )
        val stale = store.resolveRecordingLink(
            com.momoagent.android.data.RecordingLink(session, span, 1, 0),
        )
        assertEquals(RecordingLinkResult.Changed, stale)
    }

    @Test
    fun recordingLinkRefreshesAChangedSourceAndAcceptsTheNewVersion() = runBlocking {
        val session = "11111111-2222-3333-4444-555555555555"
        val span = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        fun sourceList(revision: String) =
            """{"revision":1,"items":[{"id":"lib/$session","revision":"$revision","recorded_at":1794540000.0,"total_characters":5,
                "windows":[{"id":"w1","source_id":"lib/$session","source_revision":"$revision","recorded_at":1794540000.0,"end_at":1794540060.0,"offset":0,"end":5,"total_characters":5}]}],"next_cursor":null}"""
        fun sourceText(revision: String, version: Int) =
            """{"source_id":"lib/$session","source_revision":"$revision","text":"hello","offset":0,"end":5,"total_characters":5,"next_offset":null,"spans":[
                {"id":"$span","recorded_at":1794540000.0,"text":"hello","citation_url":"momoagent://source/$session/$span?version=$version&generation=0"}]}"""

        server.enqueue(MockResponse().setBody(sourceList("r1")))
        server.enqueue(MockResponse().setBody(sourceText("r1", 2)))
        val store = ContextStore(api, this, connection(), "token")
        assertTrue(
            store.resolveRecordingLink(com.momoagent.android.data.RecordingLink(session, span, 2, 0))
                is RecordingLinkResult.Found,
        )

        server.enqueue(MockResponse().setResponseCode(409).setBody("""{"code":"source_changed"}"""))
        server.enqueue(MockResponse().setBody(sourceList("r2")))
        server.enqueue(MockResponse().setBody(sourceText("r2", 3)))
        assertEquals(
            RecordingLinkResult.Changed,
            store.resolveRecordingLink(com.momoagent.android.data.RecordingLink(session, span, 2, 0)),
        )

        server.enqueue(MockResponse().setBody(sourceText("r2", 3)))
        assertTrue(
            store.resolveRecordingLink(com.momoagent.android.data.RecordingLink(session, span, 3, 0))
                is RecordingLinkResult.Found,
        )
    }

    @Test
    fun searchReportsABodyReadFailure() = runBlocking {
        server.enqueue(MockResponse().setBody("""{"revision":1,"items":[${source("s1")}],"next_cursor":null}"""))
        server.enqueue(MockResponse().setResponseCode(503).setBody("temporarily unavailable"))
        val store = ContextStore(api, this, connection(), "token")
        store.loadSources()
        withTimeout(5_000) { store.state.first { !it.sourcesLoading } }
        store.search("needle")
        val state = withTimeout(5_000) {
            store.state.first { it.searchQuery == "needle" && !it.searchLoading }
        }
        assertNotNull(state.searchFailure)
        assertTrue(state.searchHits.isEmpty())
    }

    @Test
    fun learnedPreferenceMutationSurfacesStructuredHttpError() = runBlocking {
        server.enqueue(
            MockResponse()
                .setResponseCode(400)
                .setBody("""{"error":{"code":"invalid_request","message":"An identical preference rule already exists"}}"""),
        )
        val store = ContextStore(api, this, connection(), "token")
        var doneResult: Boolean? = null
        store.editLearnedPreference("rule_1", "重复规则") { doneResult = it }
        val state = withTimeout(5_000) {
            store.state.first { it.learnedPreferencesActionError != null && "rule_1" !in it.busyPreferenceIDs }
        }
        assertEquals("An identical preference rule already exists", state.learnedPreferencesActionError)
        assertEquals(false, doneResult)
        store.clearLearnedPreferenceError()
        assertEquals(null, store.state.value.learnedPreferencesActionError)
    }

    @Test
    fun sourcesCacheHydratesOfflineOnRestartAndRejectsForeignWorkspace() = runBlocking {
        val cacheDir = kotlin.io.path.createTempDirectory("momo-context-cache-test").toFile()
        try {
            server.enqueue(MockResponse().setBody("""{"revision":1,"items":[${source("s1")}],"next_cursor":null}"""))
            val warm = ContextStore(api, this, connection(), "token", cacheDir = cacheDir)
            warm.loadSources()
            val loaded = withTimeout(5_000) { warm.state.first { !it.sourcesLoading && it.sources.isNotEmpty() } }
            assertEquals("summary s1", loaded.sources.single().windows.single().summary)
            assertTrue(java.io.File(cacheDir, "sources-cache-v1.json").isFile)

            // Restart against an offline/failing server: cached transcripts & summaries hydrate from disk immediately.
            val cold = ContextStore(api, this, connection(), "token", cacheDir = cacheDir)
            val hydrated = withTimeout(5_000) { cold.state.first { !it.sourcesLoading } }
            assertEquals(listOf("s1"), hydrated.sources.map { it.id })
            assertEquals("summary s1", hydrated.sources.single().windows.single().summary)

            // A connection for a different workspace must ignore the previous workspace's disk cache.
            val foreignConn = connection().copy(workspaceID = "other-workspace")
            val foreign = ContextStore(api, this, foreignConn, "token", cacheDir = cacheDir)
            server.enqueue(MockResponse().setResponseCode(503).setBody("offline"))
            foreign.loadSources()
            val foreignState = withTimeout(5_000) { foreign.state.first { !it.sourcesLoading } }
            assertTrue(foreignState.sources.isEmpty())
        } finally {
            cacheDir.deleteRecursively()
        }
    }

    @Test
    fun speakerPrefixedWindowMatchesSpeakerIndependentSummaryFingerprint() {
        val plain = summaryDetail()
        val speakerPrefixed = plain.copy(
            window = plain.window!!.copy(offset = 2, end = 26),
            spans = listOf(
                ContextSpan("a", text = "\uD800\uDC00"),
                ContextSpan("b", speaker = "Alice", text = "[Alice] alpha"),
                ContextSpan("c", speaker = "Bob", text = "[Bob] beta"),
                ContextSpan("d", speaker = "Alice", text = "[Alice] excluded"),
            ),
        )
        val plainInput = plain.summaryInput()
        val prefixedInput = speakerPrefixed.summaryInput()
        assertEquals("67c7f39a47ef6ce0009b2dfe644d6f1625530f95a7a030d05ce8e5eb90921566", prefixedInput.fingerprint)
        assertEquals(plainInput.fingerprint, prefixedInput.fingerprint)
        assertEquals("[Alice] alpha\n\n[Bob] beta", prefixedInput.text)
        // Full-width space after speaker tag strips cleanly, while whitespace-only brackets stay literal.
        assertEquals(plainInput.fingerprint, canonicalSummaryFingerprint("[Alice]\u3000alpha\n\n[Bob]\u00A0beta"))
        assertTrue(canonicalSummaryFingerprint("[   ] alpha") != canonicalSummaryFingerprint("alpha"))
    }

    @Test
    fun enteringAndExitingLearnedPreferencesPanePrunesRevokedRows() = runBlocking {
        server.enqueue(
            MockResponse().setBody(
                """{"pending_proposals":[],"items":[{"id":"rule_1","rule_text":"Always concise","status":"active"},{"id":"rule_2","rule_text":"Use dark mode","status":"active"}],"counts":{"pending":0,"active":2,"observing":0}}""",
            ),
        )
        server.enqueue(
            MockResponse().setBody(
                """{"ok":true,"item":{"id":"rule_1","rule_text":"Always concise","status":"revoked"}}""",
            ),
        )
        val store = ContextStore(api, this, connection(), "token")
        store.enterLearnedPreferencesPane()
        store.loadLearnedPreferences()
        withTimeout(5_000) { store.state.first { it.learnedPreferencesLoaded && !it.learnedPreferencesLoading } }
        assertEquals(listOf("rule_1", "rule_2"), store.state.value.learnedPreferences.items.map { it.id })

        store.revokeLearnedPreference("rule_1", restore = false)
        val whileOpen = withTimeout(5_000) {
            store.state.first { "rule_1" in it.locallyRevokedPreferenceIDs && "rule_1" !in it.busyPreferenceIDs }
        }
        assertEquals(2, whileOpen.learnedPreferences.items.size)
        assertEquals(1, whileOpen.learnedPreferences.counts.active)

        store.exitLearnedPreferencesPane()
        val afterExit = store.state.value
        assertEquals(listOf("rule_2"), afterExit.learnedPreferences.items.map { it.id })
        assertTrue(afterExit.locallyRevokedPreferenceIDs.isEmpty())
    }

    @Test
    fun requestWindowSummaryForwardsEventMetadataMatchingMacContract() = runBlocking {
        val libraryID = "95c8544c-d3ec-481c-a192-2571b07184f6"
        val sessionID = "11111111-2222-3333-4444-555555555555"
        val firstSpanID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        val secondSpanID = "22222222-3333-4444-5555-666666666666"
        val detail = TranscriptDetail(
            source = ContextSource("$libraryID/${sessionID.uppercase()}", revision = "rev-1"),
            window = ContextWindow(
                id = "$libraryID/$sessionID#${firstSpanID.lowercase()}",
                recordedAt = 1_798_250_000.0,
                endAt = 1_798_253_700.5,
                timezoneOffset = 28_800,
                offset = 0,
                end = 11,
            ),
            spans = listOf(
                ContextSpan(firstSpanID, recordedAt = 1_798_250_000.0, endAt = 1_798_250_030.0, text = "alpha"),
                ContextSpan(secondSpanID, recordedAt = 1_798_250_040.0, endAt = 1_798_253_700.5, text = "beta"),
            ),
            text = "alpha\nbeta",
            complete = true,
        )
        val store = ContextStore(api, this, connection(), "token")
        // Lookup decoding accepts the PR #496 metadata fields without breaking older payloads.
        server.enqueue(
            MockResponse().setBody(
                """{"fp1":{"id":"job-1","text":"cached","finished":1798253800.0,"session_id":"$sessionID","first_span_id":"${firstSpanID.lowercase()}","window_id":"1798250000-28800","window_end_at":1798253700.5}}""",
            ),
        )
        val lookedUp = api.lookupRecordingSummaries(connection(), "token", libraryID, mapOf("fp1" to "fp1"))
        val item = lookedUp.getValue("fp1")
        assertEquals(sessionID, item.sessionID)
        assertEquals(firstSpanID.lowercase(), item.firstSpanID)
        assertEquals("1798250000-28800", item.windowID)
        assertEquals(1_798_253_700.5, item.windowEndAt)
        assertEquals(1_798_253_800.0, item.finished)
        server.takeRequest()

        server.enqueue(MockResponse().setBody("""{"id":"job-1","state":"done","text":"summary ready"}"""))
        server.enqueue(MockResponse().setBody("""{"items":[]}"""))
        assertEquals("summary ready", withTimeout(5_000) { store.requestWindowSummary(detail).getOrThrow() })
        val body = server.takeRequest().body.readUtf8()
        assertTrue(body.contains("\"session_id\":\"$sessionID\""))
        assertTrue(body.contains("\"first_span_id\":\"${firstSpanID.lowercase()}\""))
        assertTrue(body.contains("\"window_end_at\":1.7982537005E9") || body.contains("\"window_end_at\":1798253700.5"))
        withTimeout(5_000) { store.state.first { !it.sourcesLoading } }

        // When window.id has no embedded UUID and window.endAt is absent, fall back to the first readable span and span endAt.
        val fallbackDetail = detail.copy(
            window = detail.window!!.copy(id = "legacy-window", firstSpanID = null, endAt = null),
            spans = listOf(
                ContextSpan("00000000-0000-0000-0000-000000000001", recordedAt = 1_798_250_000.0, text = "..."),
                ContextSpan(secondSpanID, recordedAt = 1_798_250_010.0, endAt = 1_798_250_099.0, text = "alpha beta"),
            ),
        )
        val fallbackInput = fallbackDetail.summaryInput()
        assertEquals(sessionID, fallbackInput.sessionID)
        assertEquals(secondSpanID, fallbackInput.firstSpanID)
        assertEquals(1_798_250_099.0, fallbackInput.windowEndAt)

        // Legacy/non-UUID synthetic IDs omit session_id and first_span_id cleanly.
        val syntheticInput = summaryDetail().summaryInput()
        assertEquals(null, syntheticInput.sessionID)
        assertEquals(null, syntheticInput.firstSpanID)
        assertEquals(null, syntheticInput.windowEndAt)
    }
}
