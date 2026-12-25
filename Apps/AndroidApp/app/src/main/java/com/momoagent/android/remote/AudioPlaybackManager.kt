package com.momoagent.android.remote

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.os.Build
import com.momoagent.android.R
import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AudioChunkInfo
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.roundToLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal enum class AudioCacheKind {
    CLIP, FALLBACK, CHUNK, SAMPLE;

    fun file(dir: File, key: String): File = File(dir, "${name}_${java.util.UUID.nameUUIDFromBytes(key.toByteArray())}.m4a")
}

data class AudioPlaybackState(
    val loadingKey: String? = null,
    val playingKey: String? = null,
    val isPaused: Boolean = false,
    val positionMs: Int = 0,
    val durationMs: Int = 0,
    val speed: Float = 1.0f,
    val label: String? = null,
    val error: String? = null,
) {
    val isActive: Boolean get() = playingKey != null || loadingKey != null
}

/**
 * Seekable, speed-adjustable original audio player streaming and caching chunks from
 * Mac `/context/v1/audio/chunks`, `/clip`, and `/stream`:
 * - Uses `prepareAsync()` + `AudioFocus` (never blocks the Main thread).
 * - Preserves full span playback by streaming the full chunk and seeking to `startOffsetMs`
 *   whenever a span exceeds the 8-second `/clip` preview budget.
 * - Never poisons `chunksCache` with empty results on transient errors.
 */
class AudioPlaybackManager(
    private val context: Context,
    private val api: AgentApi,
    private val scope: CoroutineScope,
    private val connectionProvider: () -> AgentConnection,
    private val credential: String,
) {
    private val _state = MutableStateFlow(AudioPlaybackState())
    val state: StateFlow<AudioPlaybackState> = _state

    private val chunksCache = ConcurrentHashMap<String, List<AudioChunkInfo>>()
    private val audioManager = context.applicationContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
    private var focusRequest: AudioFocusRequest? = null
    private var player: MediaPlayer? = null
    private var loadJob: Job? = null
    private var tickerJob: Job? = null

    private data class ResolvedAudio(
        val file: File,
        val initialSeekMs: Int = 0,
    )

    fun togglePlay(
        key: String,
        sourceID: String,
        recordedAt: Double?,
        endAt: Double?,
        label: String? = null,
    ) {
        val cur = _state.value
        if (cur.playingKey == key) {
            if (cur.isPaused) resume() else pause()
            return
        }
        if (cur.loadingKey == key) {
            stop()
            return
        }
        stop()
        loadJob = scope.launch {
            _state.update {
                it.copy(
                    loadingKey = key,
                    playingKey = null,
                    isPaused = false,
                    positionMs = 0,
                    durationMs = 0,
                    label = label,
                    error = null,
                )
            }
            try {
                val resolved = withContext(Dispatchers.IO) {
                    resolveAudioFile(key, sourceID, recordedAt, endAt)
                }
                startPlayerAsync(key, resolved.file, resolved.initialSeekMs, label)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                if (isActive) playbackFailed()
            }
        }
    }

    /** Plays arbitrary downloaded audio bytes (e.g. voiceprint sample clips). */
    fun togglePlayBytes(key: String, label: String?, loader: suspend () -> ByteArray) {
        val cur = _state.value
        if (cur.playingKey == key) {
            if (cur.isPaused) resume() else pause()
            return
        }
        if (cur.loadingKey == key) {
            stop()
            return
        }
        stop()
        loadJob = scope.launch {
            _state.update {
                it.copy(
                    loadingKey = key,
                    playingKey = null,
                    isPaused = false,
                    positionMs = 0,
                    durationMs = 0,
                    label = label,
                    error = null,
                )
            }
            try {
                val file = withContext(Dispatchers.IO) {
                    val cacheDir = File(context.cacheDir, "audio-cache").apply { mkdirs() }
                    pruneOldCache(cacheDir)
                    val cached = AudioCacheKind.SAMPLE.file(cacheDir, key)
                    if (!cached.exists() || cached.length() == 0L) {
                        writeCacheAtomically(cacheDir, cached, loader())
                    }
                    cached
                }
                startPlayerAsync(key, file, 0, label)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                if (isActive) playbackFailed()
            }
        }
    }

    fun pause() {
        val active = player ?: return
        try {
            if (_state.value.loadingKey != null) return stop()
            active.pause()
            tickerJob?.cancel()
            _state.update { it.copy(isPaused = true, positionMs = active.currentPosition) }
        } catch (_: RuntimeException) {
            playbackFailed()
        } finally {
            abandonAudioFocus()
        }
    }

    fun resume() {
        val active = player ?: return
        if (!_state.value.isPaused) return
        try {
            requestAudioFocus()
            active.playbackParams = active.playbackParams.setSpeed(_state.value.speed)
            active.start()
            _state.update { it.copy(isPaused = false) }
            startTicker()
        } catch (_: RuntimeException) {
            playbackFailed()
        }
    }

    fun seekTo(positionMs: Int) {
        val active = player ?: return
        val clamped = positionMs.coerceIn(0, _state.value.durationMs.coerceAtLeast(0))
        runCatching {
            active.seekTo(clamped)
            _state.update { it.copy(positionMs = clamped) }
        }
    }

    fun cycleSpeed() {
        val nextSpeed = when (_state.value.speed) {
            1.0f -> 1.25f
            1.25f -> 1.5f
            1.5f -> 2.0f
            else -> 1.0f
        }
        _state.update { it.copy(speed = nextSpeed) }
        val active = player ?: return
        if (_state.value.isPaused || _state.value.loadingKey != null) return
        try {
            active.playbackParams = active.playbackParams.setSpeed(nextSpeed)
        } catch (_: RuntimeException) {
            playbackFailed()
        }
    }

    fun stop() {
        loadJob?.cancel()
        loadJob = null
        tickerJob?.cancel()
        tickerJob = null
        releasePlayer()
        abandonAudioFocus()
        _state.update {
            it.copy(
                loadingKey = null,
                playingKey = null,
                isPaused = false,
                positionMs = 0,
                durationMs = 0,
            )
        }
    }

    fun dismissError() {
        _state.update { it.copy(error = null) }
    }

    private inline fun <T> optionalDownload(fetch: () -> T): T? = try {
        fetch()
    } catch (error: CancellationException) {
        throw error
    } catch (_: java.io.IOException) {
        null
    }

    private fun resolveAudioFile(
        key: String,
        sourceID: String,
        recordedAt: Double?,
        endAt: Double?,
    ): ResolvedAudio {
        val cacheDir = File(context.cacheDir, "audio-cache").apply { mkdirs() }
        pruneOldCache(cacheDir)
        val conn = connectionProvider()
        val cachedChunks = chunksCache[sourceID]
        val needsRefresh = cachedChunks == null ||
            (recordedAt != null && cachedChunks.maxOfOrNull { it.endAt }?.let { recordedAt > it + 1.0 } == true)
        val chunks = if (needsRefresh) {
            val fetched = optionalDownload { api.sourceAudioChunks(conn, credential, sourceID).chunks }
            if (!fetched.isNullOrEmpty()) {
                chunksCache[sourceID] = fetched
                fetched
            } else {
                cachedChunks.orEmpty()
            }
        } else {
            cachedChunks.orEmpty()
        }
        val targetChunk = selectChunk(chunks, recordedAt)
        val spanDurationSec = if (recordedAt != null && endAt != null && endAt > recordedAt) endAt - recordedAt else 0.0

        if (targetChunk != null && targetChunk.exists && recordedAt != null) {
            val startUs = maxOf(0L, ((recordedAt - targetChunk.recordedAt) * 1_000_000.0).roundToLong())
            val startMs = (startUs / 1_000L).toInt().coerceAtLeast(0)
            // Short span (<= 8s): use crisp server clip endpoint; longer spans stream the full chunk and seek to startMs.
            if (spanDurationSec in 0.2..8.0) {
                val clipFile = AudioCacheKind.CLIP.file(cacheDir, "${targetChunk.chunkID}:$startUs:$endAt")
                if (clipFile.exists() && clipFile.length() > 0L) {
                    return ResolvedAudio(clipFile, initialSeekMs = 0)
                }
                val clipEndUs = maxOf(startUs + 1_000_000L, ((endAt!! - targetChunk.recordedAt) * 1_000_000.0).roundToLong())
                val clipBytes = optionalDownload {
                    api.downloadAudioClip(conn, credential, targetChunk.chunkID, startUs, clipEndUs)
                }
                if (clipBytes != null && clipBytes.isNotEmpty()) {
                    writeCacheAtomically(cacheDir, clipFile, clipBytes)
                    return ResolvedAudio(clipFile, initialSeekMs = 0)
                }
            }
            val chunkFile = AudioCacheKind.CHUNK.file(cacheDir, targetChunk.chunkID)
            if (!chunkFile.exists() || chunkFile.length() == 0L) {
                val bytes = api.downloadAudioStream(conn, credential, chunkID = targetChunk.chunkID)
                writeCacheAtomically(cacheDir, chunkFile, bytes)
            }
            return ResolvedAudio(chunkFile, initialSeekMs = startMs)
        }

        val fallbackFile = AudioCacheKind.FALLBACK.file(cacheDir, "$sourceID:$recordedAt:$key")
        if (!fallbackFile.exists() || fallbackFile.length() == 0L) {
            val bytes = api.downloadAudioStream(conn, credential, sourceID = sourceID, at = recordedAt)
            writeCacheAtomically(cacheDir, fallbackFile, bytes)
        }
        return ResolvedAudio(fallbackFile, initialSeekMs = 0)
    }

    private fun writeCacheAtomically(cacheDir: File, target: File, bytes: ByteArray) {
        if (bytes.isEmpty()) return
        val tmp = File.createTempFile("play-", ".part", cacheDir)
        try {
            tmp.writeBytes(bytes)
            if (!tmp.renameTo(target)) {
                target.writeBytes(bytes)
                tmp.delete()
            }
        } catch (error: Exception) {
            runCatching { tmp.delete() }
            throw error
        }
    }

    private fun selectChunk(chunks: List<AudioChunkInfo>, recordedAt: Double?): AudioChunkInfo? {
        if (chunks.isEmpty()) return null
        if (recordedAt == null) return chunks.firstOrNull { it.exists } ?: chunks.first()
        return chunks.firstOrNull { chunk ->
            chunk.exists && recordedAt >= chunk.recordedAt - 0.5 && recordedAt <= chunk.endAt + 0.5
        } ?: chunks.lastOrNull { it.exists && it.recordedAt <= recordedAt } ?: chunks.firstOrNull { it.exists }
    }

    private fun playbackFailed() {
        stop()
        _state.update { it.copy(error = context.getString(R.string.connect_unavailable)) }
    }

    private fun startPlayerAsync(key: String, file: File, seekMs: Int, label: String?) {
        releasePlayer()
        val next = MediaPlayer()
        // Publish ownership before configuration so the caller's failure path can release it.
        player = next
        next.apply {
            setAudioAttributes(
                AudioAttributes.Builder()
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .build(),
            )
            setDataSource(file.absolutePath)
            setOnPreparedListener { mp ->
                if (player !== mp) return@setOnPreparedListener
                try {
                    requestAudioFocus()
                    val dur = mp.duration.coerceAtLeast(0)
                    val initial = seekMs.takeIf { it in 1 until dur } ?: 0
                    if (initial > 0) mp.seekTo(initial)
                    val speed = _state.value.speed
                    if (speed != 1.0f) mp.playbackParams = mp.playbackParams.setSpeed(speed)
                    mp.start()
                    _state.update {
                        it.copy(
                            loadingKey = null, playingKey = key, isPaused = false,
                            positionMs = initial, durationMs = dur, label = label, error = null,
                        )
                    }
                    startTicker()
                } catch (_: RuntimeException) {
                    playbackFailed()
                }
            }
            setOnCompletionListener { mp ->
                if (player === mp) this@AudioPlaybackManager.stop()
            }
            setOnErrorListener { mp, _, _ ->
                runCatching { file.delete() }
                if (player === mp) playbackFailed()
                true
            }
            prepareAsync()
        }
    }

    private fun startTicker() {
        tickerJob?.cancel()
        tickerJob = scope.launch {
            while (isActive) {
                val active = player ?: break
                val isPlaying = runCatching { active.isPlaying }.getOrDefault(false)
                if (isPlaying) {
                    val pos = runCatching { active.currentPosition }.getOrDefault(0)
                    val dur = runCatching { active.duration }.getOrDefault(_state.value.durationMs)
                    _state.update { it.copy(positionMs = pos, durationMs = dur.coerceAtLeast(it.durationMs)) }
                }
                delay(250L)
            }
        }
    }

    private fun requestAudioFocus() {
        val am = audioManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val owner = player ?: return
            val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                .setOnAudioFocusChangeListener { change ->
                    if (change < 0 && owner === player && focusRequest != null) pause()
                }
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build(),
                )
                .build()
            if (am.requestAudioFocus(req) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                throw RuntimeException("Audio focus busy")
            }
            focusRequest = req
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

    private fun releasePlayer() {
        val active = player
        player = null
        if (active != null) {
            runCatching { active.stop() }
            runCatching { active.release() }
        }
    }

    private fun pruneOldCache(dir: File) {
        val files = dir.listFiles()?.sortedByDescending { it.lastModified() } ?: return
        var total = 0L
        for (file in files) {
            total += file.length()
            if (total > 64L * 1024L * 1024L) {
                file.delete()
            }
        }
    }
}
