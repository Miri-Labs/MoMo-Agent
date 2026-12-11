package com.momoagent.android.capture

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaRecorder
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import com.momoagent.android.MainActivity
import com.momoagent.android.R
import com.momoagent.android.data.AudioChunkLedger
import com.momoagent.android.data.LocalAudioChunk
import com.momoagent.android.data.PairingStore
import java.io.File
import java.security.MessageDigest
import java.time.ZoneId
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

data class CaptureLiveState(
    val isRecording: Boolean = false,
    val pausedForCall: Boolean = false,
    val sessionID: String? = null,
    val sessionStartedAtMs: Long = 0L,
    val chunksSealed: Int = 0,
    val error: String? = null,
)

object CaptureController {
    private val _state = MutableStateFlow(CaptureLiveState())
    val state: StateFlow<CaptureLiveState> = _state

    @Volatile
    var onChunkSealed: (() -> Unit)? = null

    internal fun update(transform: (CaptureLiveState) -> CaptureLiveState) {
        _state.update(transform)
    }

    fun start(context: Context) {
        val intent = Intent(context, CaptureForegroundService::class.java).setAction(ACTION_START)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            context.startForegroundService(intent)
        } else {
            context.startService(intent)
        }
    }

    fun stop(context: Context) {
        val intent = Intent(context, CaptureForegroundService::class.java).setAction(ACTION_STOP)
        context.startService(intent)
    }

    const val ACTION_START = "com.momoagent.android.capture.START"
    const val ACTION_STOP = "com.momoagent.android.capture.STOP"
}

/**
 * Foreground microphone capture service recording rolling 60-second AAC-LC M4A chunks
 * (16 kHz mono, 24 kbps, ~180 KB/min) into the shared WAL SQLite `AudioChunkLedger` for
 * Mac CoreML transcription and speaker diarization.
 *
 * Hardened for Android 14/15 (`targetSdk = 35`):
 * - Uses `START_NOT_STICKY` and ignores null-intent restarts so Android 14+ never crashes with
 *   `SecurityException` calling `startForeground(MICROPHONE)` from the background.
 * - Holds a bounded `PARTIAL_WAKE_LOCK` during active capture so Doze doesn't stall segment sealing.
 * - Offloads SHA-256 hashing & SQLite insertion onto a background coroutine so the next
 *   `MediaRecorder` segment starts immediately with minimal inter-segment gap.
 * - Recovers orphaned `.m4a` files left on disk after abnormal process death.
 */
class CaptureForegroundService : Service() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var captureJob: Job? = null
    private var activeRecorder: MediaRecorder? = null
    private var activeFile: File? = null
    private var activeChunkStartedAtMs: Long = 0L
    private var currentSessionID: String = ""
    private val chunkSeqCounter = AtomicInteger(0)
    private lateinit var ledger: AudioChunkLedger
    private lateinit var libraryID: String
    private lateinit var deviceID: String
    private var wakeLock: PowerManager.WakeLock? = null
    private var audioManager: AudioManager? = null
    private var focusRequest: AudioFocusRequest? = null
    @Volatile
    private var pausedByAudioFocus = false

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
            -> {
                if (!pausedByAudioFocus && captureJob?.isActive == true) {
                    pausedByAudioFocus = true
                    CaptureController.update { it.copy(pausedForCall = true) }
                    val pending = stopActiveRecorderOnly()
                    if (pending != null) {
                        serviceScope.launch { finalizeChunkOnDisk(pending) }
                    }
                }
            }
            AudioManager.AUDIOFOCUS_GAIN -> {
                if (pausedByAudioFocus) {
                    pausedByAudioFocus = false
                    CaptureController.update { it.copy(pausedForCall = false) }
                }
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        ledger = AudioChunkLedger.getInstance(this)
        val pairingStore = PairingStore(this)
        libraryID = pairingStore.libraryID()
        deviceID = pairingStore.deviceID()
        audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        ensureChannel()
        serviceScope.launch { recoverOrphanedSegments() }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            CaptureController.ACTION_STOP -> {
                stopCapture()
                stopSelf()
                return START_NOT_STICKY
            }
            CaptureController.ACTION_START -> {
                startCapture()
                return START_NOT_STICKY
            }
            else -> {
                // Guard against Android 14+ background restart with null intent.
                stopSelf()
                return START_NOT_STICKY
            }
        }
    }

    override fun onDestroy() {
        stopCapture()
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun startCapture() {
        if (captureJob?.isActive == true) return
        val notification = buildNotification(0)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (error: SecurityException) {
            CaptureController.update {
                it.copy(isRecording = false, error = error.message ?: "Microphone permission required")
            }
            stopSelf()
            return
        }

        acquireWakeLock()
        requestAudioFocus()

        currentSessionID = UUID.randomUUID().toString().lowercase()
        chunkSeqCounter.set(0)
        pausedByAudioFocus = false
        val startedAt = System.currentTimeMillis()
        CaptureController.update {
            CaptureLiveState(
                isRecording = true,
                pausedForCall = false,
                sessionID = currentSessionID,
                sessionStartedAtMs = startedAt,
                chunksSealed = 0,
                error = null,
            )
        }

        captureJob = serviceScope.launch {
            try {
                while (isActive) {
                    if (pausedByAudioFocus) {
                        delay(500L)
                        continue
                    }
                    beginSegment()
                    val segmentStart = System.currentTimeMillis()
                    while (isActive && !pausedByAudioFocus && System.currentTimeMillis() - segmentStart < CHUNK_DURATION_MS) {
                        delay(250L)
                    }
                    val sealed = stopActiveRecorderOnly()
                    if (sealed != null) {
                        // Hash & persist asynchronously so next segment begins immediately.
                        serviceScope.launch { finalizeChunkOnDisk(sealed) }
                    }
                }
            } catch (error: Exception) {
                if (isActive) {
                    CaptureController.update {
                        it.copy(isRecording = false, pausedForCall = false, error = error.message ?: "Recording failed")
                    }
                    stopSelf()
                }
            }
        }
    }

    private fun stopCapture() {
        captureJob?.cancel()
        captureJob = null
        val sealed = stopActiveRecorderOnly()
        if (sealed != null) {
            runCatching { finalizeChunkOnDisk(sealed) }
        }
        abandonAudioFocus()
        releaseWakeLock()
        pausedByAudioFocus = false
        CaptureController.update {
            it.copy(isRecording = false, pausedForCall = false, sessionID = null, sessionStartedAtMs = 0L)
        }
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private data class SealedSegment(
        val file: File,
        val sessionID: String,
        val seq: Int,
        val startedMs: Long,
        val durationSec: Double,
    )

    @Synchronized
    private fun beginSegment() {
        val seq = chunkSeqCounter.getAndIncrement()
        val dir = File(filesDir, "recordings/$currentSessionID").apply { mkdirs() }
        val file = File(dir, "chunk-$seq.m4a")
        val recorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            MediaRecorder(this)
        } else {
            @Suppress("DEPRECATION")
            MediaRecorder()
        }
        recorder.apply {
            setAudioSource(MediaRecorder.AudioSource.MIC)
            setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            setAudioChannels(1)
            setAudioSamplingRate(16_000)
            setAudioEncodingBitRate(24_000)
            setOutputFile(file.absolutePath)
            prepare()
            start()
        }
        activeRecorder = recorder
        activeFile = file
        activeChunkStartedAtMs = System.currentTimeMillis()
    }

    @Synchronized
    private fun stopActiveRecorderOnly(): SealedSegment? {
        val recorder = activeRecorder ?: return null
        val file = activeFile
        val startedMs = activeChunkStartedAtMs
        val sessionID = currentSessionID
        val seq = (chunkSeqCounter.get() - 1).coerceAtLeast(0)
        activeRecorder = null
        activeFile = null

        runCatching { recorder.stop() }
        runCatching { recorder.release() }

        if (file == null || !file.exists() || file.length() <= 0L) {
            file?.delete()
            return null
        }
        val durationSec = ((System.currentTimeMillis() - startedMs) / 1_000.0).coerceAtLeast(0.5)
        if (durationSec < 1.0) {
            file.delete()
            return null
        }
        return SealedSegment(file, sessionID, seq, startedMs, durationSec)
    }

    private fun finalizeChunkOnDisk(segment: SealedSegment) {
        val file = segment.file
        if (!file.exists() || file.length() <= 0L) return
        val bytes = runCatching { file.readBytes() }.getOrNull() ?: return
        if (bytes.isEmpty()) {
            file.delete()
            return
        }
        val sha256 = MessageDigest.getInstance("SHA-256")
            .digest(bytes)
            .joinToString("") { "%02x".format(it) }
        val tzOffset = ZoneId.systemDefault().rules.getOffset(java.time.Instant.ofEpochMilli(segment.startedMs)).totalSeconds
        val chunk = LocalAudioChunk(
            chunkID = UUID.randomUUID().toString().lowercase(),
            libraryID = libraryID,
            sessionID = segment.sessionID,
            deviceID = deviceID,
            chunkSeq = segment.seq,
            recordedAt = segment.startedMs / 1_000.0,
            durationSec = segment.durationSec,
            timezoneOffset = tzOffset,
            codec = "aac",
            sampleRate = 16_000,
            filePath = file.absolutePath,
            byteSize = bytes.size,
            sha256 = sha256,
        )
        ledger.insert(chunk)
        CaptureController.update { it.copy(chunksSealed = it.chunksSealed + 1) }
        updateNotification(CaptureController.state.value.chunksSealed)
        CaptureController.onChunkSealed?.invoke()
    }

    /** Re-registers any valid `.m4a` chunks left on disk after an unexpected process kill. */
    private fun recoverOrphanedSegments() {
        val root = File(filesDir, "recordings")
        if (!root.exists()) return
        val knownPaths = ledger.readyToUpload(Long.MAX_VALUE / 2, limit = 500)
            .map { it.filePath }
            .toMutableSet()
        ledger.uploadedUnsettled(limit = 500).forEach { knownPaths += it.filePath }

        val sessionDirs = root.listFiles()?.filter { it.isDirectory }.orEmpty()
        for (sessionDir in sessionDirs) {
            val sessionID = sessionDir.name
            val files = sessionDir.listFiles()?.filter { it.isFile && it.name.endsWith(".m4a") }.orEmpty()
            for (file in files) {
                if (file.absolutePath in knownPaths) continue
                if (file.length() < 2_048L) {
                    file.delete()
                    continue
                }
                val seq = file.name.removePrefix("chunk-").removeSuffix(".m4a").toIntOrNull() ?: 0
                val lastMod = file.lastModified().takeIf { it > 0L } ?: System.currentTimeMillis()
                val estDuration = (file.length() / 3_000.0).coerceIn(2.0, 60.0)
                finalizeChunkOnDisk(
                    SealedSegment(
                        file = file,
                        sessionID = sessionID,
                        seq = seq,
                        startedMs = (lastMod - (estDuration * 1_000.0).toLong()).coerceAtLeast(1_000L),
                        durationSec = estDuration,
                    ),
                )
            }
        }
    }

    private fun acquireWakeLock() {
        releaseWakeLock()
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "momo:AudioCaptureWakeLock").apply {
            setReferenceCounted(false)
            acquire(MAX_WAKELOCK_MS)
        }
    }

    private fun releaseWakeLock() {
        val lock = wakeLock
        wakeLock = null
        if (lock != null && lock.isHeld) {
            runCatching { lock.release() }
        }
    }

    private fun requestAudioFocus() {
        val am = audioManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build(),
                )
                .setOnAudioFocusChangeListener(focusListener)
                .build()
            focusRequest = req
            runCatching { am.requestAudioFocus(req) }
        }
    }

    private fun abandonAudioFocus() {
        val am = audioManager ?: return
        val req = focusRequest
        focusRequest = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && req != null) {
            runCatching { am.abandonAudioFocusRequest(req) }
        }
    }

    private fun ensureChannel() {
        val manager = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.capture_notification_channel),
            NotificationManager.IMPORTANCE_LOW,
        )
        manager.createNotificationChannel(channel)
    }

    private fun updateNotification(chunks: Int) {
        val manager = getSystemService(NotificationManager::class.java)
        manager.notify(NOTIFICATION_ID, buildNotification(chunks))
    }

    private fun buildNotification(chunks: Int): Notification {
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val stopIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, CaptureForegroundService::class.java).setAction(CaptureController.ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val text = if (chunks > 0) {
            getString(R.string.capture_notification_chunks, chunks)
        } else {
            getString(R.string.capture_notification_body)
        }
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
        private const val MAX_WAKELOCK_MS = 12L * 60L * 60L * 1_000L
    }
}
