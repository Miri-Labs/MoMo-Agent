package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AudioChunkBatchStatusResponse
import com.momoagent.android.data.ChunkLedgerStore
import com.momoagent.android.data.LocalAudioChunk
import java.io.File
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.min
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

internal fun applyVerifiedStatuses(
    ledger: ChunkLedgerStore,
    chunks: List<LocalAudioChunk>,
    response: AudioChunkBatchStatusResponse,
): Boolean {
    // Older servers cannot prove file presence. Neither requeue nor authorize deletion.
    if (!response.filesVerified) return false
    val entries = response.statuses.mapKeys { it.key.lowercase() }
    var settled = false
    for (chunk in chunks) {
        val entry = entries[chunk.chunkID.lowercase()]
        val verified = entry != null && entry.uploaded && entry.verifiedSourceID == chunk.sourceID &&
            entry.sha256.equals(chunk.sha256, ignoreCase = true)
        val status = if (verified) entry?.transcriptionStatus ?: "pending" else "pending"
        ledger.updateTranscriptionStatus(chunk.chunkID, status, verified)
        if (status == "done" || status == "silent") settled = true
    }
    return settled
}

data class AudioUploadState(
    val pendingCount: Int = 0,
    val unsettledCount: Int = 0,
    val isUploading: Boolean = false,
    val macQueuePending: Int = 0,
    val lastError: String? = null,
    val lastUploadedAtMs: Long = 0L,
    val fastLinkMode: Boolean = false,
)

/**
 * AIMD slow-start audio chunk uploader and verification loop mirroring iOS
 * `AudioUploadCoordinator.swift` and `CODING_STANDARDS.md §1-3`:
 * - Probes with single chunks first; escalates to binary batch uploads (up to 12 chunks / 3.2 MB)
 *   on fast non-Relay links (`>= 400 KB/s`), and steps down immediately on slow links (`< 120 KB/s`)
 *   or batch errors.
 * - Verifies Mac receipts and disk files via `/v1/audio/chunks/batch-status` (`verify_files=true`)
 *   before pruning local chunk files.
 * - Preserves `lastError` across partial failures and keeps `isUploading` strictly honest.
 */
class AudioUploadCoordinator(
    private val api: AgentApi,
    private val ledger: ChunkLedgerStore,
    private val scope: CoroutineScope,
    private val connectionProvider: () -> AgentConnection,
    private val credential: String,
    private val onTranscriptsSettled: () -> Unit = {},
) {
    private val _state = MutableStateFlow(AudioUploadState())
    val state: StateFlow<AudioUploadState> = _state

    private val wakeSignal = Channel<Unit>(Channel.CONFLATED)
    private var loopJob: Job? = null
    private var fastLinkProven = false
    private var lastStatusCheckAtMs = 0L

    private val retryRequested = AtomicBoolean()

    fun start() {
        if (loopJob?.isActive == true) {
            wake(resetBackoff = false)
            return
        }
        val previous = loopJob
        loopJob = scope.launch(Dispatchers.IO) {
            previous?.join()
            var verification: Job? = null
            while (isActive) {
                guardPass {
                    if (retryRequested.getAndSet(false)) ledger.resetRetryDeadlines()
                    runUploadPass()
                }
                if (verification?.isActive != true) {
                    verification = launch { guardPass { verifyUnsettledChunks() } }
                }
                val idle = _state.value.pendingCount == 0 && _state.value.unsettledCount == 0
                val sleepMs = if (idle) IDLE_POLL_MS else ACTIVE_POLL_MS
                withTimeoutOrNull(sleepMs) { wakeSignal.receive() }
            }
        }
    }

    private suspend fun guardPass(block: suspend () -> Unit) {
        try {
            block()
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            _state.update { it.copy(lastError = ledger.uploadFailureMessage) }
        }
    }

    fun stop() {
        loopJob?.cancel()
        _state.update { it.copy(isUploading = false) }
    }

    suspend fun stopAndAwait() {
        stop()
        loopJob?.join()
    }

    fun wake(resetBackoff: Boolean = true) {
        if (resetBackoff) retryRequested.set(true)
        wakeSignal.trySend(Unit)
    }

    internal suspend fun runUploadPass() {
        val now = System.currentTimeMillis()
        val ready = ledger.readyToUpload(now, limit = MAX_BATCH_CHUNKS)
        refreshCounts()
        if (ready.isEmpty()) return

        val conn = connectionProvider()
        val canBatch = fastLinkProven && conn.network != "relay" && ready.size > 1
        var hitTransportOutage = false
        var firstBlockingError: String? = null

        _state.update { it.copy(isUploading = true) }
        try {
            if (canBatch) {
                val batch = selectBatch(ready)
                val items = batch.mapNotNull { chunk -> loadBytes(chunk)?.let { chunk to it } }
                if (items.size != batch.size) firstBlockingError = ledger.uploadFailureMessage
                if (items.isNotEmpty()) {
                    val started = System.nanoTime()
                    try {
                        val response = api.uploadAudioChunksBatch(conn, credential, items.map { it.first.toUploadMeta() to it.second })
                        val elapsedSec = maxOf(0.05, (System.nanoTime() - started) / 1_000_000_000.0)
                        val throughput = items.sumOf { it.second.size } / elapsedSec
                        if (throughput < SLOW_LINK_BYTES_PER_SEC) {
                            fastLinkProven = false
                        }
                        val byID = response.results.associateBy { it.chunkID.lowercase() }
                        for ((chunk, _) in items) {
                            val res = byID[chunk.chunkID.lowercase()]
                            if (res != null && res.accepted &&
                                res.sourceID == chunk.sourceID &&
                                res.sha256.equals(chunk.sha256, ignoreCase = true)
                            ) {
                                ledger.markUploaded(
                                    chunk.chunkID,
                                    res.sha256.orEmpty(),
                                    res.transcriptionStatus ?: "pending",
                                )
                                _state.update { it.copy(lastUploadedAtMs = System.currentTimeMillis()) }
                            } else {
                                val msg = res?.error ?: "Batch chunk rejected"
                                firstBlockingError = firstBlockingError ?: msg
                                scheduleRetry(chunk, msg)
                            }
                        }
                    } catch (error: CancellationException) {
                        throw error
                    } catch (error: Exception) {
                        fastLinkProven = false
                        hitTransportOutage = true
                        val errMsg = ledger.uploadFailureMessage
                        firstBlockingError = firstBlockingError ?: errMsg
                        items.forEach { (chunk, _) -> scheduleRetry(chunk, errMsg) }
                    }
                }
            } else {
                for (chunk in ready) {
                    currentCoroutineContext().ensureActive()
                    val bytes = loadBytes(chunk)
                    if (bytes == null) {
                        firstBlockingError = ledger.uploadFailureMessage
                        continue
                    }
                    val started = System.nanoTime()
                    try {
                        val res = api.uploadAudioChunk(conn, credential, chunk.toUploadMeta(), bytes)
                        val elapsedSec = maxOf(0.05, (System.nanoTime() - started) / 1_000_000_000.0)
                        val throughput = bytes.size / elapsedSec
                        if (res.accepted &&
                            res.chunkID.equals(chunk.chunkID, ignoreCase = true) &&
                            res.sourceID == chunk.sourceID &&
                            res.sha256.equals(chunk.sha256, ignoreCase = true)
                        ) {
                            if (conn.network != "relay" && throughput >= FAST_LINK_BYTES_PER_SEC) {
                                fastLinkProven = true
                            } else if (throughput < SLOW_LINK_BYTES_PER_SEC) {
                                fastLinkProven = false
                            }
                            ledger.markUploaded(chunk.chunkID, res.sha256, res.transcriptionStatus)
                            _state.update { it.copy(lastUploadedAtMs = System.currentTimeMillis()) }
                        } else {
                            fastLinkProven = false
                            val msg = "Chunk receipt verification mismatch"
                            firstBlockingError = firstBlockingError ?: msg
                            scheduleRetry(chunk, msg)
                        }
                        if (!fastLinkProven) delay(SLOW_LINK_BREATHER_MS)
                    } catch (error: CancellationException) {
                        throw error
                    } catch (error: Exception) {
                        fastLinkProven = false
                        hitTransportOutage = true
                        val errMsg = ledger.uploadFailureMessage
                        firstBlockingError = firstBlockingError ?: errMsg
                        scheduleRetry(chunk, errMsg)
                        break
                    }
                }
            }
            refreshCounts()
            _state.update { current ->
                current.copy(
                    fastLinkMode = fastLinkProven,
                    lastError = when {
                        hitTransportOutage || firstBlockingError != null -> ledger.uploadFailureMessage
                        current.pendingCount > 0 -> current.lastError
                        else -> null
                    },
                )
            }
        } finally {
            _state.update { it.copy(isUploading = false) }
        }
    }

    internal suspend fun verifyUnsettledChunks() {
        val now = System.currentTimeMillis()
        val unsettled = ledger.uploadedUnsettled(limit = VERIFY_BATCH_CAP)
        if (unsettled.isEmpty() && now - lastStatusCheckAtMs < IDLE_POLL_MS) return
        lastStatusCheckAtMs = now
        val conn = connectionProvider()
        try {
            if (unsettled.isNotEmpty()) {
                val ids = unsettled.map { it.chunkID }
                val res = api.audioChunkBatchStatus(conn, credential, ids, verifyFiles = true)
                currentCoroutineContext().ensureActive()
                if (res.filesVerified) {
                    val newlySettled = applyVerifiedStatuses(ledger, unsettled, res)
                    val reclaimed = ledger.reclaimSettledFiles()
                    if (newlySettled || reclaimed > 0) onTranscriptsSettled()
                }
            }
            refreshCounts()
            val queue = api.transcriptionStatus(conn, credential).queue
            _state.update { it.copy(macQueuePending = queue.pending + queue.processing) }
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            // Non-fatal status check; retried next cycle.
        }
    }

    private fun refreshCounts() {
        _state.update {
            it.copy(
                pendingCount = ledger.pendingCount(),
                unsettledCount = ledger.uploadedUnsettled(24).size,
            )
        }
    }

    private fun selectBatch(ready: List<LocalAudioChunk>): List<LocalAudioChunk> {
        val selected = mutableListOf<LocalAudioChunk>()
        var bytes = 0
        for (chunk in ready) {
            if (selected.size >= MAX_BATCH_CHUNKS) break
            if (selected.isNotEmpty() && bytes + chunk.byteSize > MAX_BATCH_BYTES) break
            selected += chunk
            bytes += chunk.byteSize
        }
        return selected
    }

    private fun loadBytes(chunk: LocalAudioChunk): ByteArray? {
        val file = File(chunk.filePath)
        try {
            if (file.isFile) {
                val bytes = file.readBytes()
                if (bytes.isNotEmpty()) return bytes
            }
            ledger.markMissing(chunk.chunkID, "Missing or empty recording")
        } catch (_: IOException) {
            if (!file.exists()) ledger.markMissing(chunk.chunkID)
            else scheduleRetry(chunk, ledger.uploadFailureMessage)
        } catch (_: SecurityException) {
            scheduleRetry(chunk, ledger.uploadFailureMessage)
        }
        return null
    }

    private fun scheduleRetry(chunk: LocalAudioChunk, error: String) {
        val nextAttempt = chunk.retryCount + 1
        val backoffMs = min(300_000L, 5_000L * (1L shl min(nextAttempt, 6)))
        ledger.markRetry(chunk.chunkID, nextAttempt, System.currentTimeMillis() + backoffMs, error)
    }

    companion object {
        private const val MAX_BATCH_CHUNKS = 12
        private const val MAX_BATCH_BYTES = 3_200_000
        private const val FAST_LINK_BYTES_PER_SEC = 400_000.0
        private const val SLOW_LINK_BYTES_PER_SEC = 120_000.0
        private const val SLOW_LINK_BREATHER_MS = 350L
        private const val VERIFY_BATCH_CAP = 24
        private const val ACTIVE_POLL_MS = 12_000L
        private const val IDLE_POLL_MS = 45_000L
    }
}
