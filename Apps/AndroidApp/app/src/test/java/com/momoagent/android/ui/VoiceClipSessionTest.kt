package com.momoagent.android.ui

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class VoiceClipSessionTest {
    @Test(timeout = 5000)
    fun cancellationDuringStartupCannotAffectReplacementOrDeliverOldBytes() = runBlocking {
        val opening = CompletableDeferred<Unit>()
        val released = CompletableDeferred<Unit>()
        val ready = CompletableDeferred<Unit>()
        val done = CompletableDeferred<Unit>()
        var attempts = 0
        var deliveries = 0
        val session = VoiceClipSession(this) { finish, started ->
            attempts++
            if (attempts == 1) {
                try {
                    opening.complete(Unit)
                    finish.await()
                } finally {
                    released.complete(Unit)
                }
            }
            withContext(Dispatchers.IO) {
                started()
                ready.complete(Unit)
                finish.await()
                byteArrayOf(1)
            }
        }
        session.start({ error("Unexpected failure") }) { error("Cancelled clip delivered") }
        opening.await()
        assertTrue(session.busy)
        assertFalse(session.recording)
        session.cancel()
        session.start({ error("Unexpected failure") }) { deliveries++; done.complete(Unit) }
        session.start({ error("Duplicate start") }) { error("Duplicate delivery") }
        released.await()
        ready.await()
        assertTrue(session.recording)
        session.finish()
        session.finish()
        done.await()
        assertFalse(session.busy)
        assertEquals(2, attempts)
        assertEquals(1, deliveries)
    }

    @Test(timeout = 5000)
    fun failedStartupIsRetryableAndLimitCompletesOnce() = runBlocking {
        val failed = CompletableDeferred<Unit>()
        val delivered = CompletableDeferred<Unit>()
        var attempts = 0
        val session = VoiceClipSession(this) { finish, started ->
            if (++attempts == 1) throw SecurityException("Denied")
            started()
            finish.complete(Unit)
            finish.await()
            byteArrayOf(1)
        }
        session.start({ failed.complete(Unit) }) { error("Delivered failed clip") }
        failed.await()
        assertFalse(session.busy)
        session.start({ error("Unexpected failure") }) { delivered.complete(Unit) }
        delivered.await()
        assertFalse(session.recording)
    }
}
