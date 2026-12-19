package com.momoagent.android.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import com.momoagent.android.remote.VoiceDictationRecorder

@Composable
internal fun rememberVoiceClipSession(): VoiceClipSession {
    val context = LocalContext.current.applicationContext
    val scope = rememberCoroutineScope()
    val session = remember(context, scope) { VoiceClipSession(scope, VoiceDictationRecorder(context)::record) }
    DisposableEffect(session) { onDispose { session.cancel() } }
    return session
}

/** Main-thread commands. A cancelled or stale owner cannot finish a later recording. */
internal class VoiceClipSession(
    private val scope: CoroutineScope,
    private val record: suspend (CompletableDeferred<Unit>, suspend () -> Unit) -> ByteArray?,
) {
    private var job: Job? = null
    private var finishSignal: CompletableDeferred<Unit>? = null
    var busy by mutableStateOf(false)
        private set
    var recording by mutableStateOf(false)
        private set

    fun start(onFailure: () -> Unit, onClip: (ByteArray?) -> Unit) {
        if (busy) return
        busy = true
        val signal = CompletableDeferred<Unit>()
        finishSignal = signal
        job = scope.launch {
            val owner = coroutineContext.minusKey(Job)
            val bytes = try {
                record(signal) { withContext(owner) { if (finishSignal === signal) recording = true } }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                ensureActive()
                if (finishSignal === signal) onFailure()
                return@launch
            } finally {
                if (finishSignal === signal) clear()
            }
            ensureActive()
            onClip(bytes)
        }
    }

    fun finish() {
        if (!recording) return
        recording = false
        finishSignal?.complete(Unit)
    }

    fun cancel() {
        job?.cancel()
        clear()
    }

    private fun clear() {
        finishSignal = null
        job = null
        busy = false
        recording = false
    }
}
