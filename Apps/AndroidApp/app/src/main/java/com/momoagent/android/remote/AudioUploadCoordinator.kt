package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.ChunkLedgerStore
import com.momoagent.android.data.LocalAudioChunk
import java.io.File
import kotlin.math.min
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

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

    fun start() {
        if (loopJob?.isActive == true) {
            wake()
            return
        }
        loopJob = scope.launch(Dispatchers.IO) {
            refreshCounts()
            while (isActive) {
                runUploadPass()
                verifyUnsettledChunks()
                val idle = _state.value.pendingCount == 0 && _state.value.unsettledCount == 0
                val sleepMs = if (idle) IDLE_POLL_MS else ACTIVE_POLL_MS
                withTimeoutOrNull(sleepMs) { wakeSignal.receive() }
            }
        }
    }

    fun stop() {
        loopJob?.cancel()
        loopJob = null
        _state.update { it.copy(isUploading = false) }
    }

    fun wake() {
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
                val items = loadBytes(batch)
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
                        val errMsg = error.message ?: "Batch upload failed"
                        firstBlockingError = firstBlockingError ?: errMsg
                        batch.forEach { scheduleRetry(it, errMsg) }
                    }
                }
            } else {
                for (chunk in ready) {
                    val file = File(chunk.filePath)
                    if (!file.exists()) {
                        ledger.markMissing(chunk.chunkID, "Missing local file")
                        continue
                    }
                    val bytes = file.readBytes()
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
                        val errMsg = error.message ?: "Upload failed"
                        firstBlockingError = firstBlockingError ?: errMsg
                        scheduleRetry(chunk, errMsg)
                        if (error is AgentHttpException && error.status == 401) break
                        break
                    }
                }
            }
        } finally {
            val nextPending = ledger.pendingCount()
            val nextUnsettled = ledger.uploadedUnsettled(24).size
            _state.update { current ->
                current.copy(
                    pendingCount = nextPending,
                    unsettledCount = nextUnsettled,
                    isUploading = false,
                    fastLinkMode = fastLinkProven,
                    lastError = if (!hitTransportOutage && firstBlockingError == null) null else (firstBlockingError ?: current.lastError),
                )
            }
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
                var newlySettled = false
                val byLower = res.statuses.entries.associate { (k, v) -> k.lowercase() to v }
                for (chunk in unsettled) {
                    val entry = res.statuses[chunk.chunkID] ?: byLower[chunk.chunkID.lowercase()]
                    if (entry == null) {
                        // Mac has no record of this chunk — heal by rolling back to pending.
                        ledger.updateTranscriptionStatus(chunk.chunkID, "pending", verifiedFile = false)
                        continue
                    }
                    val txStatus = entry.transcriptionStatus ?: "pending"
                    val verified = entry.uploaded && entry.verifiedSourceID == chunk.sourceID &&
                        entry.sha256.equals(chunk.sha256, ignoreCase = true)
                    ledger.updateTranscriptionStatus(chunk.chunkID, txStatus, verified)
                    if (verified && txStatus in setOf("done", "silent")) {
                        newlySettled = true
                    }
                }
                val reclaimed = ledger.reclaimSettledFiles(maxBytesToKeep = 64L * 1024L * 1024L)
                if (newlySettled || reclaimed > 0) {
                    onTranscriptsSettled()
                }
            }
            val macStatus = runCatching { api.transcriptionStatus(conn, credential) }.getOrNull()
            val queueActive = macStatus?.queue?.let { it.pending + it.processing } ?: _state.value.macQueuePending
            _state.update {
                it.copy(
                    pendingCount = ledger.pendingCount(),
                    unsettledCount = ledger.uploadedUnsettled(24).size,
                    macQueuePending = queueActive,
                )
            }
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

    private fun loadBytes(chunks: List<LocalAudioChunk>): List<Pair<LocalAudioChunk, ByteArray>> =
        chunks.mapNotNull { chunk ->
            val file = File(chunk.filePath)
            if (file.exists()) chunk to file.readBytes() else null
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
