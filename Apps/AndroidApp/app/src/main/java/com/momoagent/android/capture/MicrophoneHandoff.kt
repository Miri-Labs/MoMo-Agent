package com.momoagent.android.capture

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Focus notifications are asynchronous. Only leaving the owner's block proves release. */
internal class MicrophoneHandoff {
    private val microphone = Mutex()
    private val clips = Mutex()
    private val requested = MutableStateFlow(false)

    suspend fun <T> dictate(record: suspend () -> T): T = clips.withLock {
        requested.value = true
        try {
            microphone.withLock {
                currentCoroutineContext().ensureActive()
                record()
            }
        } finally {
            requested.value = false
        }
    }

    suspend fun segment(paused: StateFlow<Boolean>, record: suspend () -> Unit) {
        while (true) {
            combine(paused, requested) { lostFocus, clip -> lostFocus || clip }.first { !it }
            microphone.withLock {
                currentCoroutineContext().ensureActive()
                if (!paused.value && !requested.value) return record()
            }
        }
    }

    suspend fun awaitInterruption(paused: StateFlow<Boolean>) {
        combine(paused, requested) { lostFocus, clip -> lostFocus || clip }.first { it }
    }
}

/** Android rejects stop before the first encoded frame; never publish that container. */
internal fun stopEncodedAudio(stop: () -> Unit): Boolean = try {
    stop()
    true
} catch (error: CancellationException) {
    throw error
} catch (_: RuntimeException) {
    false
}
