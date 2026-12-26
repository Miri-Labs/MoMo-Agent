package com.momoagent.android.capture

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioManager
import android.media.AudioRecordingConfiguration
import android.media.MediaMetadataRetriever
import android.media.MediaRecorder
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import androidx.annotation.MainThread
import androidx.core.app.NotificationCompat
import com.momoagent.android.MainActivity
import com.momoagent.android.R
import com.momoagent.android.data.AudioChunkLedger
import com.momoagent.android.data.LocalAudioChunk
import com.momoagent.android.data.PairingStore
import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.time.Instant
import java.time.ZoneId
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

internal fun recoveredDurationMs(file: File): Long? = try {
    val reader = MediaMetadataRetriever()
    try {
        reader.setDataSource(file.absolutePath)
        if (reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO) != "yes") null
        else reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()?.takeIf { it > 0 }
    } finally {
        reader.release()
    }
} catch (error: CancellationException) {
    throw error
} catch (_: RuntimeException) {
    null
} catch (_: IOException) {
    null
}

data class CaptureLiveState(
    val isRecording: Boolean = false,
    val sessionID: String? = null,
    val sessionStartedAtMs: Long = 0L,
    val chunksSealed: Int = 0,
    val error: String? = null,
)

object CaptureController {
    internal val microphone = MicrophoneHandoff()
    private val _state = MutableStateFlow(CaptureLiveState())
    val state: StateFlow<CaptureLiveState> = _state

    @Volatile
    var onChunkSealed: (() -> Unit)? = null

    internal fun update(transform: (CaptureLiveState) -> CaptureLiveState) {
        _state.update(transform)
    }

    // Main-thread ownership also covers the interval between startForegroundService and onStartCommand.
    private var requested: String? = null
    internal var worker: Job? = null
        private set

    @MainThread
    fun start(context: Context) {
        if (requested != null || worker?.isCompleted == false) return
        val token = UUID.randomUUID().toString()
        requested = token
        try {
            val intent = Intent(context, CaptureForegroundService::class.java)
                .setAction(ACTION_START).putExtra(SESSION, token)
            checkNotNull(context.startForegroundService(intent))
        } catch (error: RuntimeException) {
            requested = null
            failed(context, error)
        }
    }

    internal fun failed(context: Context, error: Exception) {
        val message = if (error is SecurityException) R.string.chat_voice_permission_denied else R.string.task_hint_failed
        update { it.copy(isRecording = false, error = context.getString(message)) }
    }

    internal fun accepts(token: String) = requested == token

    internal fun attach(job: Job) {
        worker = job
    }

    internal fun finish(token: String) {
        if (requested == token) requested = null
        update {
            if (it.sessionID != token) it else it.copy(
                isRecording = false, sessionID = null, sessionStartedAtMs = 0L,
            )
        }
    }

    @MainThread
    fun stop(context: Context) {
        val token = requested ?: return
        finish(token)
        // A queued start must still be promoted before Android lets the service stop.
        val active = worker?.takeUnless { it.isCompleted } ?: return
        active.cancel()
        context.stopService(Intent(context, CaptureForegroundService::class.java))
    }

    suspend fun stopAndAwait(context: Context) {
        withContext(Dispatchers.Main.immediate) {
            stop(context)
            worker?.join()
        }
    }

    internal const val SESSION = "capture_session"
    const val ACTION_START = "com.momoagent.android.capture.START"
    const val ACTION_STOP = "com.momoagent.android.capture.STOP"
}

/** One IO coroutine owns the recorder, recovery, and all ledger writes, including final sealing. */
class CaptureForegroundService : Service() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val paused = MutableStateFlow(false)
    @Volatile
    private var silencedDuringSegment = false
    private var silencedBackoffMs = 0L
    private var captureJob: Job? = null
    private var session: String? = null
    private val ledger by lazy { AudioChunkLedger.getInstance(this) }
    private lateinit var libraryID: String
    private lateinit var deviceID: String
    private var wakeLock: PowerManager.WakeLock? = null
    @Volatile
    private var recordingCallback: AudioManager.AudioRecordingCallback? = null
    private val audioManager by lazy { checkNotNull(getSystemService(AudioManager::class.java)) }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val token = intent?.getStringExtra(CaptureController.SESSION)
        if (intent?.action != CaptureController.ACTION_START || token == null) {
            stopCapture()
            stopSelf(startId)
            return START_NOT_STICKY
        }
        try {
            // Promote before any disk work or stale-command checks, including cancelled starts.
            ensureChannel()
            val notification = buildNotification(0)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            if (!CaptureController.accepts(token)) {
                stopSelf(startId)
            } else if (session != token) {
                session = token
                silencedDuringSegment = false
                silencedBackoffMs = 0L
                paused.value = isCallModeActive()
                registerRecordingMonitor(token)
                captureJob = serviceScope.launch {
                    try {
                        val store = PairingStore(this@CaptureForegroundService)
                        libraryID = store.libraryID()
                        deviceID = store.deviceID()
                        recoverOrphanedSegments()
                        var seq = 0
                        while (isActive) {
                            if (isCallModeActive()) {
                                paused.value = true
                                delay(1_500L)
                                continue
                            }
                            if (silencedDuringSegment) {
                                silencedDuringSegment = false
                                silencedBackoffMs = if (silencedBackoffMs == 0L) 1_500L else minOf(silencedBackoffMs * 2L, 15_000L)
                                paused.value = true
                                delay(silencedBackoffMs)
                                continue
                            }
                            paused.value = false
                            var recordedDurationSec = 0.0
                            CaptureController.microphone.segment(paused) {
                                ensureActive()
                                recordedDurationSec = recordSegment(token, seq++)
                            }
                            if (!silencedDuringSegment && recordedDurationSec >= 2.0) {
                                silencedBackoffMs = 0L
                            }
                        }
                    } catch (error: CancellationException) {
                        throw error
                    } catch (error: Exception) {
                        if (isActive) CaptureController.failed(this@CaptureForegroundService, error)
                    } finally {
                        withContext(NonCancellable + Dispatchers.Main.immediate) {
                            if (session == token) {
                                unregisterRecordingMonitor()
                                stopCapture()
                                stopSelf(startId)
                            }
                        }
                    }
                }.also { CaptureController.attach(it) }
            }
        } catch (error: RuntimeException) {
            CaptureController.failed(this, error)
            CaptureController.finish(token)
            stopCapture()
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        unregisterRecordingMonitor()
        stopCapture()
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun stopCapture() {
        session?.let { CaptureController.finish(it) }
        session = null
        captureJob?.cancel()
        captureJob = null
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private fun isCallModeActive(): Boolean {
        val mode = runCatching { audioManager.mode }.getOrDefault(AudioManager.MODE_NORMAL)
        return mode == AudioManager.MODE_IN_CALL ||
            mode == AudioManager.MODE_IN_COMMUNICATION ||
            mode == AudioManager.MODE_RINGTONE
    }

    private fun registerRecordingMonitor(token: String) {
        unregisterRecordingMonitor()
        val cb = object : AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: List<AudioRecordingConfiguration>) {
                if (session != token) return
                val inCall = isCallModeActive()
                val silenced = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    configs.any { it.isClientSilenced }
                } else {
                    false
                }
                if (silenced) {
                    silencedDuringSegment = true
                    paused.value = true
                } else if (inCall) {
                    paused.value = true
                }
            }
        }
        recordingCallback = cb
        runCatching { audioManager.registerAudioRecordingCallback(cb, null) }
    }

    private fun unregisterRecordingMonitor() {
        recordingCallback?.let { cb ->
            recordingCallback = null
            runCatching { audioManager.unregisterAudioRecordingCallback(cb) }
        }
    }

    private suspend fun recordSegment(token: String, seq: Int): Double {
        val dir = File(filesDir, "recordings/$token").apply { mkdirs() }
        val file = File(dir, "chunk-$seq.m4a")
        val recorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) MediaRecorder(this) else {
            @Suppress("DEPRECATION")
            MediaRecorder()
        }
        var startedAt = 0L
        var elapsedStart = 0L
        var recordedDuration = 0.0
        try {
            recorder.apply {
                setAudioSource(MediaRecorder.AudioSource.MIC)
                setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                setAudioChannels(1)
                setAudioSamplingRate(16_000)
                setAudioEncodingBitRate(24_000)
                setOutputFile(file.absolutePath)
                prepare()
            }
            currentCoroutineContext().ensureActive()
            if (paused.value) return 0.0
            val lock = checkNotNull(getSystemService(PowerManager::class.java))
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "momo:AudioCaptureWakeLock")
            wakeLock = lock
            lock.acquire(CHUNK_DURATION_MS * 2)
            recorder.start()
            elapsedStart = SystemClock.elapsedRealtime()
            startedAt = System.currentTimeMillis()
            withContext(Dispatchers.Main.immediate) {
                if (CaptureController.accepts(token)) CaptureController.update {
                    if (it.sessionID == token) it else CaptureLiveState(isRecording = true, sessionID = token, sessionStartedAtMs = startedAt)
                }
            }
            withTimeoutOrNull(CHUNK_DURATION_MS) { CaptureController.microphone.awaitInterruption(paused) }
        } finally {
            var stopped = false
            try {
                if (startedAt != 0L) {
                    stopped = stopEncodedAudio { recorder.stop() }
                }
            } finally {
                try {
                    recorder.release()
                } finally {
                    wakeLock?.let { if (it.isHeld) it.release() }
                    wakeLock = null
                    if (!stopped) file.delete()
                }
            }
            val duration = if (stopped) (SystemClock.elapsedRealtime() - elapsedStart) / 1_000.0 else 0.0
            recordedDuration = duration
            if (!stopped || duration < 1.0 || file.length() == 0L) {
                if (stopped) file.delete()
                if (dir.list()?.isEmpty() == true) runCatching { dir.delete() }
            } else {
                withContext(NonCancellable) {
                    finalizeChunkOnDisk(file, token, seq, startedAt, duration)
                }
                if (currentCoroutineContext().isActive) {
                    CaptureController.update { it.copy(chunksSealed = it.chunksSealed + 1) }
                    withContext(Dispatchers.Main.immediate) {
                        if (session == token) checkNotNull(getSystemService(NotificationManager::class.java))
                            .notify(NOTIFICATION_ID, buildNotification(CaptureController.state.value.chunksSealed))
                    }
                }
            }
        }
        return recordedDuration
    }

    private fun finalizeChunkOnDisk(file: File, token: String, seq: Int, startedAt: Long, duration: Double) {
        val bytes = file.readBytes()
        check(bytes.isNotEmpty())
        val sha256 = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val offset = ZoneId.systemDefault().rules.getOffset(Instant.ofEpochMilli(startedAt)).totalSeconds
        ledger.insert(
            LocalAudioChunk(
                chunkID = UUID.nameUUIDFromBytes("$libraryID/$token/$seq".toByteArray()).toString(),
                libraryID = libraryID, sessionID = token, deviceID = deviceID, chunkSeq = seq,
                recordedAt = startedAt / 1_000.0, durationSec = duration, timezoneOffset = offset,
                filePath = file.absolutePath, byteSize = bytes.size, sha256 = sha256,
            ),
        )
        CaptureController.onChunkSealed?.invoke()
    }

    private suspend fun recoverOrphanedSegments() {
        for (dir in File(filesDir, "recordings").listFiles().orEmpty()) {
            currentCoroutineContext().ensureActive()
            if (!dir.isDirectory) continue
            for (file in dir.listFiles().orEmpty()) {
                currentCoroutineContext().ensureActive()
                if (!file.isFile || !file.name.endsWith(".m4a") || ledger.containsPath(file.absolutePath)) continue
                val seq = file.nameWithoutExtension.removePrefix("chunk-").toIntOrNull() ?: continue
                // Process death can leave an MPEG-4 container without a finalized movie header.
                val duration = recoveredDurationMs(file) ?: continue
                finalizeChunkOnDisk(file, dir.name, seq, file.lastModified() - duration, duration / 1_000.0)
            }
            if (dir.list()?.isEmpty() == true) runCatching { dir.delete() }
        }
    }

    private fun ensureChannel() {
        checkNotNull(getSystemService(NotificationManager::class.java)).createNotificationChannel(
            NotificationChannel(CHANNEL_ID, getString(R.string.capture_notification_channel), NotificationManager.IMPORTANCE_LOW),
        )
    }

    private fun buildNotification(chunks: Int): Notification {
        val openIntent = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val stopIntent = PendingIntent.getService(
            this, 1, Intent(this, CaptureForegroundService::class.java).setAction(CaptureController.ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val text = if (chunks > 0) getString(R.string.capture_notification_chunks, chunks)
        else getString(R.string.capture_notification_body)
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_momo)
            .setContentTitle(getString(R.string.capture_notification_title))
            .setContentText(text)
            .setOngoing(true)
            .setContentIntent(openIntent)
            .addAction(0, getString(R.string.capture_stop), stopIntent)
            .build()
    }

    companion object {
        private const val CHANNEL_ID = "momo_audio_capture"
        private const val NOTIFICATION_ID = 4_201
        private const val CHUNK_DURATION_MS = 60_000L
    }
}
