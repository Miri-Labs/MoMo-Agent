package com.momoagent.android.capture

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class MicrophoneHandoffTest {
    private val mic = MicrophoneHandoff()
    private val paused = MutableStateFlow(false)

    @Test(timeout = 5000)
    fun clipWaitsForReleaseAndCaptureWaitsForBothClipAndFocus() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val stopping = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val opened = CompletableDeferred<Unit>()
        val events = mutableListOf<String>()
        val capture = launch {
            mic.segment(paused) {
                started.complete(Unit)
                mic.awaitInterruption(paused)
                stopping.complete(Unit)
                release.await()
                events += "released"
            }
            mic.segment(paused) { events += "resumed" }
        }
        started.await()
        val clip = launch {
            mic.dictate {
                events += "clip"
                opened.complete(Unit)
                try {
                    awaitCancellation()
                } finally {
                    events += "cancelled"
                }
            }
        }
        stopping.await()
        assertFalse(opened.isCompleted)
        release.complete(Unit)
        opened.await()
        paused.value = true
        clip.cancelAndJoin()
        yield()
        assertFalse(capture.isCompleted)
        paused.value = false
        capture.join()
        assertEquals(listOf("released", "clip", "cancelled", "resumed"), events)
    }

    @Test(timeout = 5000)
    fun cancelledWaiterAndFailedStartupDoNotStrandCapture() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val capture = launch {
            mic.segment(paused) {
                started.complete(Unit)
                awaitCancellation()
            }
        }
        started.await()
        val waiter = launch(start = CoroutineStart.UNDISPATCHED) { mic.dictate { error("Overlapping owners") } }
        waiter.cancelAndJoin()
        capture.cancelAndJoin()
        try {
            mic.dictate { throw SecurityException("Denied") }
        } catch (_: SecurityException) {
            // The next segment must acquire without another focus callback.
        }
        var resumed = false
        mic.segment(paused) { resumed = true }
        assertTrue(resumed)
    }

    @Test(timeout = 5000)
    fun competingClipsAndNewCaptureCannotPreemptActiveClip() = runBlocking {
        val owner = launch(start = CoroutineStart.UNDISPATCHED) { mic.dictate { awaitCancellation() } }
        var calls = 0
        val second = launch(start = CoroutineStart.UNDISPATCHED) { mic.dictate { calls++ } }
        val capture = launch { mic.segment(paused) { calls++ } }
        yield()
        assertEquals(0, calls)
        owner.cancelAndJoin()
        second.join()
        capture.join()
        assertEquals(2, calls)
    }

    @Test
    fun rejectedFirstFrameIsDiscardedWithoutSwallowingCancellation() {
        assertFalse(stopEncodedAudio { throw RuntimeException("stop failed") })
        assertTrue(stopEncodedAudio { Unit })
        assertThrows(CancellationException::class.java) { stopEncodedAudio { throw CancellationException() } }
    }
}
