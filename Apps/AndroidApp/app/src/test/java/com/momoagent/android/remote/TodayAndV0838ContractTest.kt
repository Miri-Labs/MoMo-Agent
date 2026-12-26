package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentAttachment
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.ContextWindow
import com.momoagent.android.data.TodayTodoItem
import com.momoagent.android.ui.naturalDayFor
import java.io.File
import java.time.LocalDate
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class TodayAndV0838ContractTest {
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

    private fun connection(): AgentConnection {
        val base = server.url("/").toString().trimEnd('/')
        return AgentConnection(
            workspaceID = "w",
            assistantID = "a",
            instanceID = "i",
            baseURL = base,
            dataURL = "$base/context",
            eventTransport = "sse",
        )
    }

    @Test
    fun parsesTodayBriefingMarkdownAndStripsDuplicateTodos() {
        val md = """
            # 2026-12-11
            ## 状态与节律
            - 昨晚睡眠 7.4 小时，HRV 高于 7 日均值，精力充沛。
            ## 今日脉络与最新进展
            - **Android 对齐**：同步上游 616 个提交并补齐 Relay 加密中继。
            - 项目评审：下午 3 点确认发布清单。
            ## 今日待办
            - 这一段应被剥离，不重复渲染。
            ## 建议：
            - 卡片段落应被剥离。
        """.trimIndent()

        val parsed = TodayStore.parseBriefingMarkdown(md)
        assertEquals("昨晚睡眠 7.4 小时，HRV 高于 7 日均值，精力充沛。", parsed.rhythmLead)
        assertEquals(2, parsed.pulseItems.size)
        assertEquals("Android 对齐", parsed.pulseItems[0].lead)
        assertEquals("同步上游 616 个提交并补齐 Relay 加密中继。", parsed.pulseItems[0].body)
        assertEquals("项目评审", parsed.pulseItems[1].lead)
        assertEquals("下午 3 点确认发布清单。", parsed.pulseItems[1].body)
        assertNull(parsed.extraNarrative)
    }

    @Test
    fun parsesWorthNotingSectionAcrossAllFourLocales() {
        val headings = listOf(
            "## \u7559\u610f",
            "## Worth Noting",
            "## \u7559\u610f\u70b9",
            "## \uc0b4\ud3b4\ubcfc \uc810",
        )
        for (heading in headings) {
            // 1) Rich-context two-stage format produced by Mac normalize_generated_briefing (headline + detail + evidence)
            val bulletMd = """
                # Briefing
                $heading
                - **Schedule tension**
                  Two afternoon reviews overlap by 30 minutes.
                  > Evidence: Calendar 15:00-16:00
            """.trimIndent()
            val parsedBullets = TodayStore.parseBriefingMarkdown(bulletMd)
            assertEquals(1, parsedBullets.pulseItems.size)
            assertEquals("Schedule tension", parsedBullets.pulseItems.single().lead)
            assertEquals(
                "Two afternoon reviews overlap by 30 minutes.\nEvidence: Calendar 15:00-16:00",
                parsedBullets.pulseItems.single().body,
            )

            // 2) Prose-only fallback under Worth Noting preserves extraNarrative without polluting earlier pulse items
            val proseMd = """
                ## Status & Rhythm
                Steady energy today.
                ## Today's Pulse & Latest Updates
                - **Build**: Green across modules.
                $heading
                Watch memory pressure on older devices.
            """.trimIndent()
            val parsedProse = TodayStore.parseBriefingMarkdown(proseMd)
            assertEquals("Steady energy today.", parsedProse.rhythmLead)
            assertEquals(1, parsedProse.pulseItems.size)
            assertEquals("Build", parsedProse.pulseItems.single().lead)
            assertEquals("Green across modules.", parsedProse.pulseItems.single().body)
            assertEquals("Watch memory pressure on older devices.", parsedProse.extraNarrative)
        }
    }

    @Test
    fun delegatePromptIncludesDetailWhenPresent() {
        val withDetail = TodayTodoItem(id = "t1", title = "更新 APK", detail = "补齐 Relay")
        val withoutDetail = TodayTodoItem(id = "t2", title = "回复邮件")
        assertEquals("帮我推进这项待办：「更新 APK」（补齐 Relay）", TodayStore.buildDelegatePrompt(withDetail))
        assertEquals("帮我推进这项待办：「回复邮件」", TodayStore.buildDelegatePrompt(withoutDetail))
    }

    @Test
    fun todayStoreLoadsSingleRttEditionAndCachesToDisk() = runBlocking {
        server.enqueue(
            MockResponse()
                .setHeader("Content-Type", "application/json")
                .setBody(
                    """
                    {
                      "day": "2026-12-11",
                      "briefing_markdown": "## 状态与节律\n精力充沛\n## 今日脉络与最新进展\n- **同步**: 完成上游合并",
                      "updated_at": 1796990000.0,
                      "todos": [
                        {"id":"td_1","day":"2026-12-11","category":"work","title":"构建 APK","status":"confirmed","completed":false,"carried_days":0},
                        {"id":"td_old","day":"2026-12-11","category":"life","title":"旧待办","status":"confirmed","completed":false,"carried_days":5}
                      ],
                      "reading": {
                        "day": "2026-12-11",
                        "status": "ready",
                        "items": [{"id":"ir_1","title":"Deep Dive","source":"Blog","url":"https://example.com","hook":"Worth reading","reason":"Matches work","minutes":5}]
                      },
                      "available_days": ["2026-12-11", "2026-12-10"],
                      "edition_summaries": [{"day":"2026-12-11","has_briefing":true,"reading_count":1,"preview":"完成上游合并"}]
                    }
                    """.trimIndent(),
                ),
        )
        server.enqueue(
            MockResponse()
                .setHeader("Content-Type", "application/json")
                .setBody("""{"day":"2026-12-10","available_days":["2026-12-11","2026-12-10"],"todos":[]}"""),
        )
        val cache = File.createTempFile("today-cache-", ".json")
        cache.delete()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val conn = connection()
            val store = TodayStore(AgentApi(), scope, { conn }, "token", cacheFile = cache)
            store.refresh(force = true)
            repeat(40) {
                if (store.state.value.edition != null && !store.state.value.loading) return@repeat
                delay(25)
            }
            val state = store.state.value
            assertEquals("2026-12-11", state.selectedDay)
            assertEquals(2, state.edition?.todos?.size)
            val carried = state.edition!!.todos.last()
            assertEquals("td_old", carried.id)
            assertEquals("life", carried.category)
            assertEquals(5, carried.carriedDays)
            assertEquals(1, state.edition?.reading?.items?.size)
            val req = server.takeRequest(2, TimeUnit.SECONDS)!!
            assertEquals("/momo/v1/briefing/edition", req.path)
            assertEquals(null, req.getHeader("X-MoMo-Prefetch"))
        } finally {
            scope.cancel()
            cache.delete()
        }
    }

    @Test
    fun waitingForReplyOnlyShowsOnReadReceiptAndPaginationLoadsBefore() = runBlocking {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                return when {
                    path == "/momo/v1/conversation/snapshot" -> MockResponse()
                        .setHeader("Content-Type", "application/json")
                        .setBody(
                            """
                            {
                              "conversation_id": "c1",
                              "cursor": 10,
                              "messages": {
                                "data": [
                                  {"id":"u10","seq":10,"role":"user","content":"hello","delivery_state":"delivered"}
                                ],
                                "next_cursor": 10,
                                "has_more": true
                              },
                              "runs": [],
                              "message_states": {"u10": "delivered"}
                            }
                            """.trimIndent(),
                        )
                    path.startsWith("/momo/v1/conversation/messages?before=10") -> MockResponse()
                        .setHeader("Content-Type", "application/json")
                        .setBody(
                            """
                            {
                              "data": [
                                {"id":"u9","seq":9,"role":"user","content":"older"}
                              ],
                              "next_cursor": 9,
                              "has_more": false
                            }
                            """.trimIndent(),
                        )
                    path.startsWith("/momo/v1/conversation/subscribe") -> MockResponse()
                        .setHeader("Content-Type", "text/event-stream")
                        .setBody(
                            "data: {\"conversation_id\":\"c1\",\"kind\":\"ready\",\"head_cursor\":10}\n\n" +
                                "data: {\"conversation_id\":\"c1\",\"kind\":\"resource.changed\",\"resource\":\"today\"}\n\n",
                        )
                    path == "/v1/capabilities" -> MockResponse()
                        .setHeader("Content-Type", "application/json")
                        .setBody("""{"features":{"run_submission":true},"momo_connection":{"runtime_epoch":"abcd1234abcd1234"}}""")
                    path == "/momo/v1/conversation/mode" -> MockResponse()
                        .setHeader("Content-Type", "application/json")
                        .setBody("""{"mode":"creator"}""")
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        val invalidated = mutableListOf<String>()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val store = ConversationStore(
                api = AgentApi(),
                scope = scope,
                connection = connection(),
                credential = "token",
                loadReadingPosition = { null },
                saveReadingPosition = {},
                onDomainInvalidation = { invalidated += it },
            )
            store.refresh()
            repeat(60) {
                if (!store.state.value.loading && store.state.value.messages.isNotEmpty() && "today" in invalidated) {
                    return@repeat
                }
                delay(25)
            }
            val rendered = Json.parseToJsonElement(store.renderPayload(false, 1.0, false)).jsonObject
            // Receipt is "delivered" -> waitingForReply MUST be false per v0.8.38 contract!
            assertFalse(rendered["waitingForReply"]!!.jsonPrimitive.boolean)
            assertTrue(rendered["hasOlderMessages"]!!.jsonPrimitive.boolean)
            assertTrue("today" in invalidated)
            // Domain invalidation must NOT advance durable cursor.
            assertEquals(10, store.state.value.cursor)

            store.loadOlderMessages()
            repeat(60) {
                if (store.state.value.messages.size == 2) return@repeat
                delay(25)
            }
            assertEquals(listOf("u9", "u10"), store.state.value.messages.map { it.id })
            assertFalse(store.state.value.hasOlderMessages)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun immersiveStoryAndNaturalDayBucketingMatchV0838() {
        val story = AgentAttachment(
            id = "att-1",
            name = "MoMo-周记-12.05_12.11.html",
            kind = "document",
            mediaType = "text/html",
            byteCount = 128,
            text = """<!doctype html><html><head><meta name="momo-presentation" content="story"></head><body>Hi</body></html>""",
        )
        assertTrue(story.isHTMLDocument)
        assertTrue(story.isImmersiveStory)

        // 02:30 UTC+8 on 2026-12-11 must stay 2026-12-11 (no legacy -8h day shift).
        val earlyMorning = ContextWindow(
            id = "w1",
            recordedAt = 1796927400.0,
            naturalDay = "2026-12-11",
            timezoneOffset = 28_800,
        )
        assertEquals(LocalDate.of(2026, 12, 11), naturalDayFor(earlyMorning, 1796927400.0))

        // Without naturalDay, timezoneOffset still yields natural calendar date (no -8h shift).
        val offsetOnly = ContextWindow(
            id = "w2",
            recordedAt = 1765401000.0, // 2025-12-11T05:10:00+08:00
            timezoneOffset = 28_800,
        )
        assertEquals(LocalDate.of(2025, 12, 11), naturalDayFor(offsetOnly, 1765401000.0))
    }
}
