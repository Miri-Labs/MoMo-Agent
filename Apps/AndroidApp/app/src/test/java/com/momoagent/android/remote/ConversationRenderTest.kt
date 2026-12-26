package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentAttachment
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentRun
import com.momoagent.android.data.ConversationMessage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ConversationRenderTest {
    private val store = ConversationStore(
        AgentApi(), CoroutineScope(Dispatchers.Unconfined),
        AgentConnection("w", "a", "i", "https://example.test", "https://example.test"),
        "token", { null }, {},
    )
    private val user = ConversationMessage("u", 1, "user", "hello", runID = "r", deliveryState = "applied")

    private fun render(state: ConversationState): ChatRenderPayload {
        val frame = store.renderFrame(false, 1.0, true, current = state)
        return Json.decodeFromString(ChatRenderPayload.serializer(), frame.fullPayload)
    }

    @Test
    fun terminalNonRepliesHaveOneNoticeEvenWithAnUnrelatedBusyRun() {
        for (status in listOf("cancelled", "interrupted", "failed")) {
            val run = AgentRun("r", status = status, executionGeneration = 1, deliveryState = "applied")
            val state = ConversationState(
                messages = listOf(user),
                runs = mapOf("r" to run, "other" to AgentRun("other", status = "running")),
            )
            val payload = render(state)
            assertTrue(payload.busy)
            assertEquals(false, payload.waitingForReply)
            assertNull(payload.messages.first().delivery)
            val notice = payload.messages.single { it.role == "system" }
            assertEquals(if (status == "failed") "Did not finish" else "Stopped", notice.blocks.single().text)
            val reply = ConversationMessage("a", 2, "assistant", "answer", runID = "r")
            assertFalse(render(state.copy(messages = listOf(user, reply))).messages.any { it.role == "system" })
        }
    }

    @Test
    fun waitingRequiresTheActualReadRunToBeActive() {
        val state = ConversationState(messages = listOf(user))
        assertEquals(false, render(state).waitingForReply)
        val run = AgentRun("r", status = "running", executionGeneration = 1)
        assertEquals(true, render(state.copy(runs = mapOf("r" to run))).waitingForReply)
        val queued = state.copy(messages = listOf(user.copy(deliveryState = null)), runs = mapOf("r" to run.copy(status = "queued")))
        assertEquals(false, render(queued).waitingForReply)
        assertEquals(false, render(state.copy(runs = mapOf("r" to run.copy(status = "completed")))).waitingForReply)
        val local = OutgoingMessage("op", "hello", emptyList(), runID = "r")
        val stopped = render(ConversationState(outgoing = listOf(local), runs = mapOf("r" to run.copy(status = "cancelled"))))
        assertEquals(false, stopped.waitingForReply)
        assertEquals("system", stopped.messages.last().role)
    }

    @Test
    fun restoredErrorsNeverReachTheWebView() {
        val failed = OutgoingMessage("op", "hello", emptyList(), failed = true, failure = "UnknownHostException: internal")
        val row = render(ConversationState(outgoing = listOf(failed))).messages.single()
        assertEquals("failed", row.delivery)
        assertNull(row.deliveryError)
    }

    @Test
    fun typingDoesNotEmitNewScreenStates() = runBlocking {
        val states = mutableListOf<ConversationState>()
        val collector = store.screenState.onEach { states += it }.launchIn(this)
        try {
            yield()
            store.setDraft("a")
            yield()
            store.setDraft("ab")
            yield()
            assertEquals("ab", store.state.value.draft)
            assertEquals(listOf(ConversationState()), states)
        } finally {
            collector.cancel()
        }
    }

    @Test
    fun externalizedStoryAttachmentResolvesStoryCardKindAndMultiBubbleStreamingSurvives() {
        val storyAttachment = AgentAttachment(
            id = "story-1",
            name = "weekly-story.html",
            kind = "document",
            mediaType = "text/html",
            byteCount = 4096,
            text = null,
            assetSha256 = "a".repeat(64),
            presentation = "story",
        )
        assertTrue(storyAttachment.isImmersiveStory)
        val firstBubble = ConversationMessage(
            id = "a1",
            seq = 2,
            role = "assistant",
            content = "Here is your weekly story.",
            runID = "r",
            attachments = listOf(storyAttachment),
        )
        val activeRun = AgentRun("r", status = "running", executionGeneration = 1)
        val state = ConversationState(
            messages = listOf(user, firstBubble),
            runs = mapOf("r" to activeRun),
            streaming = mapOf("r" to "Second bubble after message_break"),
        )
        val payload = render(state)
        val renderedFirst = payload.messages.first { it.id == "a1" }
        val renderedStory = renderedFirst.blocks.first { it.type == "attachment" }
        assertEquals("story", renderedStory.cardKind)
        assertEquals("STORY", renderedStory.format)
        assertEquals(true, renderedStory.htmlPreview?.isStory)

        val streamBubble = payload.messages.firstOrNull { it.state == "streaming" }
        assertTrue("Active multi-bubble run must continue rendering streaming bubble", streamBubble != null)
        assertEquals("streaming", streamBubble!!.state)
        assertEquals("Second bubble after message_break", streamBubble.blocks.single().text)
    }

    @Test
    fun completedStreamingToolUsesSucceededStateExpectedByChatCoreJs() = runBlocking {
        val server = okhttp3.mockwebserver.MockWebServer()
        server.dispatcher = object : okhttp3.mockwebserver.Dispatcher() {
            override fun dispatch(request: okhttp3.mockwebserver.RecordedRequest): okhttp3.mockwebserver.MockResponse {
                val path = request.path.orEmpty()
                return when {
                    path.startsWith("/momo/v1/conversation/snapshot") -> okhttp3.mockwebserver.MockResponse()
                        .setBody("""{"conversation_id":"c1","cursor":1,"messages":{"data":[],"next_cursor":1,"has_more":false},"runs":[{"run_id":"r1","status":"running"}]}""")
                    path.startsWith("/momo/v1/conversation/subscribe") -> okhttp3.mockwebserver.MockResponse()
                        .setHeader("Content-Type", "text/event-stream")
                        .setBody(
                            "data: {\"conversation_id\":\"c1\",\"kind\":\"ready\",\"head_cursor\":1}\n\n" +
                                "data: {\"conversation_id\":\"c1\",\"kind\":\"run.event\",\"run_event\":{\"event\":\"tool.started\",\"run_id\":\"r1\",\"tool\":\"read_memory\",\"tool_call_id\":\"tc-1\"}}\n\n" +
                                "data: {\"conversation_id\":\"c1\",\"kind\":\"run.event\",\"run_event\":{\"event\":\"tool.completed\",\"run_id\":\"r1\",\"tool\":\"read_memory\",\"tool_call_id\":\"tc-1\",\"text\":\"ok\"}}\n\n",
                        )
                    else -> okhttp3.mockwebserver.MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()
        val dispatcher = java.util.concurrent.Executors.newSingleThreadExecutor().asCoroutineDispatcher()
        val scope = CoroutineScope(kotlinx.coroutines.SupervisorJob() + dispatcher)
        try {
            val base = server.url("/").toString().trimEnd('/')
            val liveStore = ConversationStore(
                AgentApi(), scope, AgentConnection("w", "a", "i", base, base), "token", { null }, {},
            )
            liveStore.start()
            val settled = kotlinx.coroutines.withTimeout(5_000) {
                liveStore.state.first { it.streamingTools["r1"]?.singleOrNull()?.state == "succeeded" }
            }
            assertEquals("succeeded", settled.streamingTools["r1"]!!.single().state)
        } finally {
            scope.cancel()
            dispatcher.close()
            server.shutdown()
        }
    }
}
