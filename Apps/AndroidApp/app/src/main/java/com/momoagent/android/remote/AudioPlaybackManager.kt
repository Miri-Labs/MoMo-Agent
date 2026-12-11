package com.momoagent.android.remote

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.os.Build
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
                _state.update {
                    it.copy(
                        loadingKey = null,
                        playingKey = null,
                        isPaused = false,
                        error = error.message ?: "Audio unavailable",
                    )
                }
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
                    val safeName = key.replace(Regex("[^A-Za-z0-9._-]"), "_") + ".m4a"
                    val cached = File(cacheDir, safeName)
                    if (!cached.exists() || cached.length() == 0L) {
                        cached.writeBytes(loader())
                    }
                    cached
                }
                startPlayerAsync(key, file, 0, label)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update {
                    it.copy(
                        loadingKey = null,
                        playingKey = null,
                        isPaused = false,
                        error = error.message ?: "Audio unavailable",
                    )
                }
            }
        }
    }

    fun pause() {
        val active = player ?: return
        runCatching {
            if (active.isPlaying) {
                active.pause()
                _state.update { it.copy(isPaused = true, positionMs = active.currentPosition) }
            }
        }
    }

    fun resume() {
        val active = player ?: return
        requestAudioFocus()
        runCatching {
            active.start()
            _state.update { it.copy(isPaused = false) }
            startTicker()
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
        runCatching {
            val wasPlaying = active.isPlaying
            active.playbackParams = active.playbackParams.setSpeed(nextSpeed)
            if (!wasPlaying) active.pause()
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
            val fetched = runCatching { api.sourceAudioChunks(conn, credential, sourceID).chunks }.getOrNull()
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
                val clipFile = File(cacheDir, key.replace(Regex("[^A-Za-z0-9._-]"), "_") + ".m4a")
                if (clipFile.exists() && clipFile.length() > 0L) {
                    return ResolvedAudio(clipFile, initialSeekMs = 0)
                }
                val clipEndUs = maxOf(startUs + 1_000_000L, ((endAt!! - targetChunk.recordedAt) * 1_000_000.0).roundToLong())
                val clipBytes = runCatching {
                    api.downloadAudioClip(conn, credential, targetChunk.chunkID, startUs, clipEndUs)
                }.getOrNull()
                if (clipBytes != null && clipBytes.isNotEmpty()) {
                    clipFile.writeBytes(clipBytes)
                    return ResolvedAudio(clipFile, initialSeekMs = 0)
                }
            }
            val chunkFile = File(cacheDir, "chunk_${targetChunk.chunkID.replace(Regex("[^A-Za-z0-9._-]"), "_")}.m4a")
            if (!chunkFile.exists() || chunkFile.length() == 0L) {
                val bytes = api.downloadAudioStream(conn, credential, chunkID = targetChunk.chunkID)
                chunkFile.writeBytes(bytes)
            }
            return ResolvedAudio(chunkFile, initialSeekMs = startMs)
        }

        val fallbackFile = File(cacheDir, key.replace(Regex("[^A-Za-z0-9._-]"), "_") + ".m4a")
        if (!fallbackFile.exists() || fallbackFile.length() == 0L) {
            val bytes = api.downloadAudioStream(conn, credential, sourceID = sourceID, at = recordedAt)
            fallbackFile.writeBytes(bytes)
        }
        return ResolvedAudio(fallbackFile, initialSeekMs = 0)
    }

    private fun selectChunk(chunks: List<AudioChunkInfo>, recordedAt: Double?): AudioChunkInfo? {
        if (chunks.isEmpty()) return null
        if (recordedAt == null) return chunks.firstOrNull { it.exists } ?: chunks.first()
        return chunks.firstOrNull { chunk ->
            chunk.exists && recordedAt >= chunk.recordedAt - 0.5 && recordedAt <= chunk.endAt + 0.5
        } ?: chunks.lastOrNull { it.exists && it.recordedAt <= recordedAt } ?: chunks.firstOrNull { it.exists }
    }

    private fun startPlayerAsync(key: String, file: File, seekMs: Int, label: String?) {
        releasePlayer()
        requestAudioFocus()
        val speed = _state.value.speed
        val next = MediaPlayer().apply {
            setAudioAttributes(
                AudioAttributes.Builder()
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .build(),
            )
            setDataSource(file.absolutePath)
            setOnPreparedListener { mp ->
                if (player !== mp) return@setOnPreparedListener
                val dur = mp.duration.coerceAtLeast(0)
                if (seekMs in 1 until dur) {
                    runCatching { mp.seekTo(seekMs) }
                }
                if (speed != 1.0f) {
                    runCatching { mp.playbackParams = mp.playbackParams.setSpeed(speed) }
                }
                mp.start()
                _state.update {
                    it.copy(
                        loadingKey = null,
                        playingKey = key,
                        isPaused = false,
                        positionMs = if (seekMs in 1 until dur) seekMs else 0,
                        durationMs = dur,
                        label = label,
                        error = null,
                    )
                }
                startTicker()
            }
            setOnCompletionListener {
                tickerJob?.cancel()
                releasePlayer()
                abandonAudioFocus()
                _state.update {
                    it.copy(playingKey = null, loadingKey = null, isPaused = false, positionMs = 0)
                }
            }
            setOnErrorListener { _, _, _ ->
                tickerJob?.cancel()
                releasePlayer()
                abandonAudioFocus()
                _state.update {
                    it.copy(loadingKey = null, playingKey = null, isPaused = false, error = "Playback failed")
                }
                true
            }
            prepareAsync()
        }
        player = next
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
            val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build(),
                )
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
