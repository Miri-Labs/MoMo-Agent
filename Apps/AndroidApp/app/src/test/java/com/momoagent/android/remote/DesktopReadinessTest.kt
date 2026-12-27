package com.momoagent.android.remote

import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.DesktopStatus
import java.io.IOException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DesktopReadinessTest {
    @Test
    fun aNegotiatedTrackIsNotEnoughToShowOrClaimTheDesktop() {
        val status = DesktopStatus(approved = true, screen = true, input = true)
        val negotiating = DesktopState(status = status, videoTrack = DesktopVideoFeed())
        assertFalse(negotiating.hasLivePicture)
        assertFalse(negotiating.canClaim)
        val live = negotiating.copy(streaming = true)
        assertTrue(live.hasLivePicture)
        assertTrue(live.canClaim)
        assertFalse(live.copy(videoTrack = null).canClaim)
        assertFalse(live.copy(status = status.copy(owner = "other")).canClaim)
        assertFalse(live.copy(status = status.copy(input = false)).canClaim)
        assertFalse(live.copy(failure = DesktopFailure.Network).canClaim)
        assertFalse(live.copy(claiming = true).canClaim)
    }

    @Test
    fun slowFailedAckDoesNotBlockFramesOrQueueObsoleteReceipts() = runBlocking {
        val job = Job(coroutineContext[Job])
        val route = AgentConnection("w", "a", "i", "https://example.org", "https://example.org/context")
        val next = route.copy(instanceID = "new")
        val calls = Channel<Triple<String, String, Int>>(Channel.UNLIMITED)
        val release = CompletableDeferred<Unit>()
        val acks = DesktopFrameAcks(CoroutineScope(job)) { connection, receipt ->
            calls.send(Triple(connection.instanceID, receipt.streamID, receipt.sequence))
            if (receipt.streamID == "first") {
                release.await()
                throw IOException("stream replaced")
            }
        }
        try {
            withTimeout(5_000) {
                acks.offer(route, "first", 1)
                assertEquals(Triple("i", "first", 1), calls.receive())
                acks.offer(route, "first", 2)
                acks.offer(next, "second", 1)
                acks.offer(next, "second", 2)
                release.complete(Unit)
                assertEquals(Triple("new", "second", 2), calls.receive())
            }
        } finally {
            job.cancelAndJoin()
        }
        acks.offer(route, "closed", 3)
        assertTrue(calls.tryReceive().isFailure)
    }
}
