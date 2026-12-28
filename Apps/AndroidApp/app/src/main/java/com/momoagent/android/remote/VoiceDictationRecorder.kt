package com.momoagent.android.remote

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaRecorder
import android.os.Build
import android.os.SystemClock
import com.momoagent.android.capture.CaptureController
import com.momoagent.android.capture.recoveredDurationMs
import com.momoagent.android.capture.stopEncodedAudio
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

private const val MIN_CLIP_MS = 250L

// Some devices finalize the container before delivering MAX_DURATION_REACHED.
internal fun usableVoiceClip(stopped: Boolean, reachedLimit: Boolean, elapsedMs: Long, durationMs: () -> Long?): Boolean {
    if (elapsedMs < MIN_CLIP_MS) return false
    if (stopped) return true
    return reachedLimit && (durationMs() ?: 0L) >= MIN_CLIP_MS
}

/** One structured IO lifetime for transient focus, microphone ownership and the temporary M4A. */
internal class VoiceDictationRecorder(private val context: Context) {
    suspend fun record(finish: CompletableDeferred<Unit>, onStarted: suspend () -> Unit): ByteArray? =
        withContext(Dispatchers.IO) {
            CaptureController.microphone.dictate {
                val manager = checkNotNull(context.getSystemService(AudioManager::class.java))
                val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                    .setAudioAttributes(
                        AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build(),
                    )
                    .setOnAudioFocusChangeListener { change ->
                        if (change < 0) finish.completeExceptionally(IOException("Recording lost audio focus"))
                    }.build()
                val granted = manager.requestAudioFocus(focus) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
                if (!granted) throw IOException("Audio focus busy")
                try {
                    recordClip(finish, onStarted)
                } finally {
                    runCatching { manager.abandonAudioFocusRequest(focus) }
                }
            }
        }

    private suspend fun recordClip(finish: CompletableDeferred<Unit>, onStarted: suspend () -> Unit): ByteArray? {
        val dir = File(context.cacheDir, "dictation").apply { mkdirs() }
        val file = File(dir, "dictate-${UUID.randomUUID()}.m4a")
        val recorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            MediaRecorder(context)
        } else {
            @Suppress("DEPRECATION")
            MediaRecorder()
        }
        try {
            var started = false
            var stopped = false
            val reachedLimit = AtomicBoolean(false)
            val elapsed: Long
            try {
                recorder.apply {
                    setAudioSource(MediaRecorder.AudioSource.VOICE_RECOGNITION)
                    setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                    setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                    setAudioChannels(1)
                    setAudioSamplingRate(16_000)
                    setAudioEncodingBitRate(32_000)
                    setMaxDuration(120_000)
                    setOnInfoListener { _, what, _ ->
                        if (what == MediaRecorder.MEDIA_RECORDER_INFO_MAX_DURATION_REACHED) {
                            reachedLimit.set(true)
                            finish.complete(Unit)
                        }
                    }
                    setOnErrorListener { _, _, _ -> finish.completeExceptionally(IOException("Recorder failed")) }
                    setOutputFile(file.absolutePath)
                    prepare()
                }
                currentCoroutineContext().ensureActive()
                if (finish.isCompleted) finish.await()
                recorder.start()
                started = true
                val start = SystemClock.elapsedRealtime()
                onStarted()
                finish.await()
                elapsed = SystemClock.elapsedRealtime() - start
            } finally {
                try {
                    if (started) stopped = stopEncodedAudio { recorder.stop() }
                } finally {
                    recorder.release()
                }
            }
            currentCoroutineContext().ensureActive()
            if (file.length() == 0L) return null
            val usable = usableVoiceClip(stopped, reachedLimit.get(), elapsed) { recoveredDurationMs(file) }
            return if (usable) file.readBytes() else null
        } finally {
            file.delete()
        }
    }
}
