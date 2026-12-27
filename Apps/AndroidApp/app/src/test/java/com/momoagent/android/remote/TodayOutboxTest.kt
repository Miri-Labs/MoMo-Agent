package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.TodayTodoItem
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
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
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class TodayOutboxTest {
    @get:Rule
    val tempDir = TemporaryFolder()

    @Test
    fun offlineMutationsPersistAcrossRestartAndReplayInFifoOrderWhenOnline() = runBlocking {
        val cacheFile = File(tempDir.root, "today-cache.json")
        var online = true
        val replayOrder = CopyOnWriteArrayList<String>()
        val prefetchDays = CopyOnWriteArrayList<String>()

        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                if (!online) {
                    return MockResponse().setResponseCode(503).setBody("""{"error":"offline"}""")
                }
                if (request.getHeader("X-MoMo-Prefetch") == "1") {
                    val dayParam = Regex("day=([^&]+)").find(path)?.groupValues?.get(1).orEmpty()
                    prefetchDays += dayParam
                    return MockResponse().setBody(
                        """{"day":"$dayParam","available_days":["2026-10-30","2026-10-29"],"todos":[]}""",
                    )
                }
                return when {
                    path.startsWith("/momo/v1/briefing/edition") -> MockResponse().setBody(
                        """
                        {
                          "day": "2026-10-30",
                          "available_days": ["2026-10-30", "2026-10-29"],
                          "todos": [
                            {"id": "td-1", "day": "2026-10-30", "category": "work", "title": "Ship Android APK", "completed": false},
                            {"id": "td-stale", "day": "2026-10-30", "category": "life", "title": "Gone on Mac", "completed": false}
                          ]
                        }
                        """.trimIndent(),
                    )
                    path.contains("/todos/toggle") -> {
                        replayOrder += "toggle"
                        MockResponse().setBody("""{"status":"ok"}""")
                    }
                    path.contains("/todos/dismiss") -> {
                        replayOrder += "dismiss-404"
                        MockResponse().setResponseCode(404).setBody("""{"error":"not_found"}""")
                    }
                    path.contains("/todos/add") -> {
                        replayOrder += "add"
                        MockResponse().setBody("""{"status":"ok"}""")
                    }
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()
        val scope1 = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val scope2 = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val base = server.url("").toString().trimEnd('/')
            val conn = AgentConnection(
                baseURL = base,
                dataURL = "$base/context",
                workspaceID = "ws-1",
                assistantID = "asst-1",
                instanceID = "inst-1",
            )

            val store1 = TodayStore(AgentApi(), scope1, { conn }, "cred", cacheFile)
            store1.refresh(force = true)
            waitUntil { store1.state.value.edition?.day == "2026-10-30" && !store1.state.value.loading }
            waitUntil { "2026-10-29" in prefetchDays }

            // Go offline and perform 3 mutations: toggle, dismiss (will 404 on replay), add
            online = false
            val todo1 = store1.state.value.edition!!.todos.first { it.id == "td-1" }
            val todoStale = store1.state.value.edition!!.todos.first { it.id == "td-stale" }
            store1.toggleTodo(todo1)
            store1.dismissTodo(todoStale)
            store1.addTodo("work", "Verify Release APK")
            delay(250)
            assertEquals(3, store1.state.value.pendingOutboxCount)
            assertTrue(store1.state.value.hasDeferredSync)
            assertTrue(cacheFile.exists())

            // Simulate app restart with a fresh TodayStore loading asynchronously from disk cache while still offline
            val store2 = TodayStore(AgentApi(), scope2, { conn }, "cred", cacheFile)
            waitUntil { store2.state.value.pendingOutboxCount == 3 && store2.state.value.edition != null }
            assertEquals(3, store2.state.value.pendingOutboxCount)
            assertEquals(true, store2.state.value.edition?.todos?.first { it.id == "td-1" }?.completed)

            // Reconnect and flush outbox: toggle succeeds, stale 404 drops cleanly without wedging, add succeeds!
            online = true
            store2.flushOutbox()
            assertEquals(0, store2.state.value.pendingOutboxCount)
            assertEquals(listOf("toggle", "dismiss-404", "add"), replayOrder.toList())
        } finally {
            scope1.cancel()
            scope2.cancel()
            server.shutdown()
        }
    }

    @Test
    fun offlineAddThenToggleReconcilesServerIdBeforeReplayingToggle() = runBlocking {
        val cacheFile = File(tempDir.root, "today-reconcile-cache.json")
        var online = true
        val toggleBodies = CopyOnWriteArrayList<String>()

        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                if (!online) {
                    return MockResponse().setResponseCode(503).setBody("""{"error":"offline"}""")
                }
                return when {
                    path.startsWith("/momo/v1/briefing/edition") -> MockResponse().setBody(
                        """{"day":"2026-10-30","available_days":["2026-10-30"],"todos":[]}""",
                    )
                    path.contains("/todos/add") -> MockResponse().setBody(
                        """
                        {
                          "status": "ok",
                          "item": {
                            "id": "srv-99",
                            "day": "2026-10-30",
                            "category": "work",
                            "title": "Buy milk",
                            "completed": false
                          }
                        }
                        """.trimIndent(),
                    )
                    path.contains("/todos/toggle") -> {
                        toggleBodies += request.body.readUtf8()
                        MockResponse().setBody("""{"status":"ok"}""")
                    }
                    else -> MockResponse().setResponseCode(404)
                }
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
            val store = TodayStore(AgentApi(), scope, { conn }, "cred", cacheFile)
            store.refresh(force = true)
            waitUntil { store.state.value.edition?.day == "2026-10-30" && !store.state.value.loading }

            online = false
            store.addTodo("work", "Buy milk")
            waitUntil { store.state.value.edition?.todos?.size == 1 }
            val localTodo = store.state.value.edition!!.todos.single()
            assertTrue(localTodo.id.startsWith("tdm_local_"))
            store.toggleTodo(localTodo)
            waitUntil { store.state.value.pendingOutboxCount == 2 }

            online = true
            store.flushOutbox()
            assertEquals(0, store.state.value.pendingOutboxCount)
            assertEquals(1, toggleBodies.size)
            assertTrue("Expected server ID in toggle body, got: ${toggleBodies.first()}", toggleBodies.first().contains("\"srv-99\""))
            val finalTodo = store.state.value.edition!!.todos.single()
            assertEquals("srv-99", finalTodo.id)
            assertTrue(finalTodo.completed)
        } finally {
            scope.cancel()
            server.shutdown()
        }
    }

    @Test
    fun restoredYesterdayAdvancesAndEmptyTodaySharesNeighborFetchWithSelection() = runBlocking {
        val cache = File(tempDir.root, "today.json")
        cache.writeText("""{"todayDay":"2026-10-29","editions":{"2026-10-29":{"day":"2026-10-29"}}}""")
        val server = MockWebServer()
        val release = CountDownLatch(1)
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val day = request.requestUrl?.queryParameter("day")
                if (day != null) release.await(3, TimeUnit.SECONDS)
                return MockResponse().setBody(
                    """{"day":"${day ?: "2026-10-31"}","available_days":["2026-10-30","2026-10-29"]}""",
                )
            }
        }
        server.start()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val base = server.url("").toString().trimEnd('/')
            val conn = AgentConnection("ws", "asst", "inst", base, "$base/context")
            val store = TodayStore(AgentApi(), scope, { conn }, "cred", cache)
            waitUntil { store.state.value.selectedDay == "2026-10-29" }
            store.refresh()
            assertEquals("/momo/v1/briefing/edition", server.takeRequest(2, TimeUnit.SECONDS)?.path)
            waitUntil { store.state.value.todayDay == "2026-10-31" }
            assertEquals(listOf("2026-10-31", "2026-10-30", "2026-10-29"), store.state.value.pagerDays)
            val neighbor = server.takeRequest(2, TimeUnit.SECONDS)
            assertEquals("1", neighbor?.getHeader("X-MoMo-Prefetch"))
            assertEquals("2026-10-30", neighbor?.requestUrl?.queryParameter("day"))
            store.selectDay("2026-10-30")
            waitUntil { store.state.value.selectedDay == "2026-10-30" }
            release.countDown()
            waitUntil { store.state.value.edition?.day == "2026-10-30" }
            store.selectDay("2026-10-31")
            waitUntil { store.state.value.edition?.day == "2026-10-31" }
            assertEquals(2, server.requestCount)
        } finally {
            release.countDown()
            scope.cancel()
            server.shutdown()
        }
    }

    @Test
    fun earlyEditFollowsRestoredQueueAndPermanentFailuresDoNotBlockReplay() = runBlocking {
        val cache = File(tempDir.root, "queue.json")
        cache.writeText(
            """{"outbox":[{"kind":"toggle"},{"kind":"dismiss","itemID":"gone"},
                {"kind":"add","id":"stable-key","title":"Older"}]}""",
        )
        val server = MockWebServer()
        server.enqueue(MockResponse().setResponseCode(422))
        server.enqueue(MockResponse().setResponseCode(503))
        server.enqueue(MockResponse().setBody("{}"))
        server.enqueue(MockResponse().setBody("{}"))
        server.start()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val base = server.url("").toString().trimEnd('/')
            val conn = AgentConnection("ws", "asst", "inst", base, "$base/context")
            val store = TodayStore(AgentApi(), scope, { conn }, "cred", cache)
            store.addTodo("work", "Newer")
            assertTrue(server.takeRequest(2, TimeUnit.SECONDS)?.path.orEmpty().endsWith("/dismiss"))
            assertEquals("stable-key", server.takeRequest(2, TimeUnit.SECONDS)?.getHeader("Idempotency-Key"))
            store.flushOutbox()
            assertEquals("stable-key", server.takeRequest(2, TimeUnit.SECONDS)?.getHeader("Idempotency-Key"))
            assertTrue(server.takeRequest(2, TimeUnit.SECONDS)?.body?.readUtf8().orEmpty().contains("Newer"))
            assertEquals(0, store.state.value.pendingOutboxCount)
            assertTrue(cache.readText().contains("\"outbox\":[]"))
        } finally {
            scope.cancel()
            server.shutdown()
        }
    }

    @Test
    fun togglingOfflinePendingReadingSaveCancelsQueuedOpWithoutSendingInvalidAction() = runBlocking {
        val cache = File(tempDir.root, "reading-save-cancel.json")
        var online = true
        val offlineAttempts = java.util.concurrent.atomic.AtomicInteger(0)
        val feedbackActions = CopyOnWriteArrayList<String>()
        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                if (!online) {
                    offlineAttempts.incrementAndGet()
                    return MockResponse().setResponseCode(503).setBody("""{"error":"offline"}""")
                }
                return when {
                    path.startsWith("/momo/v1/briefing/edition") -> MockResponse().setBody(
                        """
                        {
                          "day": "2026-10-30",
                          "available_days": ["2026-10-30"],
                          "reading": {
                            "day": "2026-10-30",
                            "status": "ready",
                            "items": [{"id": "ir-1", "title": "Deep Dive", "url": "https://example.com/a", "topic_slug": "tech", "saved": false}]
                          }
                        }
                        """.trimIndent(),
                    )
                    path.contains("/reading/feedback") -> {
                        feedbackActions += request.body.readUtf8()
                        MockResponse().setBody("""{"status":"ok"}""")
                    }
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val base = server.url("").toString().trimEnd('/')
            val conn = AgentConnection("ws", "asst", "inst", base, "$base/context")
            val store = TodayStore(AgentApi(), scope, { conn }, "cred", cache)
            store.refresh(force = true)
            waitUntil { store.state.value.edition?.reading?.items?.size == 1 && !store.state.value.loading }

            online = false
            val initial = store.state.value.edition!!.reading.items.single()
            store.toggleReadingSaved(initial)
            waitUntil { store.state.value.pendingOutboxCount == 1 && offlineAttempts.get() >= 1 }
            val savedLocally = store.state.value.edition!!.reading.items.single()
            assertTrue(savedLocally.saved)

            // Toggling again while still pending cancels the offline reading_saved op cleanly.
            store.toggleReadingSaved(savedLocally)
            waitUntil { store.state.value.pendingOutboxCount == 0 }
            val unsavedLocally = store.state.value.edition!!.reading.items.single()
            assertEquals(false, unsavedLocally.saved)

            online = true
            store.flushOutbox()
            assertTrue("Canceled offline save must send zero feedback requests", feedbackActions.isEmpty())
        } finally {
            scope.cancel()
            server.shutdown()
        }
    }

    private suspend fun waitUntil(predicate: () -> Boolean) {
        repeat(60) {
            if (predicate()) return
            delay(50)
        }
        assertTrue("Condition timed out", predicate())
    }
}
