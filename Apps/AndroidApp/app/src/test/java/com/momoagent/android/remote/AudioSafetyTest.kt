package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AudioChunkBatchStatusResponse
import com.momoagent.android.data.AudioChunkStatusEntry
import com.momoagent.android.data.ChunkLedgerStore
import com.momoagent.android.data.LocalAudioChunk
import java.io.File
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class AudioSafetyTest {
    @get:Rule val files = TemporaryFolder()

    @Test
    fun unsupportedVerificationCannotRequeueOrSettle() {
        val ledger = TestLedger()
        val chunk = chunk("c1")
        val response = AudioChunkBatchStatusResponse(mapOf(chunk.chunkID to AudioChunkStatusEntry(uploaded = false)))
        assertFalse(applyVerifiedStatuses(ledger, listOf(chunk), response))
        assertTrue(ledger.updates.isEmpty())
    }

    @Test
    fun settledStatusNeedsVerifiedSourceAndHash() {
        val ledger = TestLedger()
        val chunks = listOf("done", "silent", "absent", "verified").map { chunk(it) }
        val receipt = AudioChunkStatusEntry(true, chunks.first().sourceID, chunks.first().sha256, transcriptionStatus = "done")
        val response = AudioChunkBatchStatusResponse(
            statuses = mapOf(
                "done" to receipt.copy(verifiedSourceID = null),
                "silent" to receipt.copy(sha256 = "0".repeat(64), transcriptionStatus = "silent"),
                "VERIFIED" to receipt,
            ),
            filesVerified = true,
        )
        assertTrue(applyVerifiedStatuses(ledger, chunks, response))
        chunks.take(3).forEach { assertEquals("pending" to false, ledger.updates[it.chunkID]) }
        assertEquals("done" to true, ledger.updates["verified"])
    }

    @Test
    fun missingAndEmptyRecordingsLeaveTheUploadQueue() = runBlocking {
        val ledger = TestLedger()
        files.newFile("empty")
        ledger.insert(chunk("empty"))
        ledger.insert(chunk("missing"))
        val coordinator = AudioUploadCoordinator(
            AgentApi(), ledger, this, { AgentConnection("workspace", "assistant", "instance", "", "") }, "credential",
        )
        coordinator.runUploadPass()
        assertEquals(setOf("empty", "missing"), ledger.missing)
        assertEquals(0, coordinator.state.value.pendingCount)
        assertNotNull(coordinator.state.value.lastError)
        assertFalse(coordinator.state.value.isUploading)
    }

    @Test
    fun fallbackCannotPoisonClipCache() {
        val paths = AudioCacheKind.entries.map { it.file(files.root, "same/key") }
        assertEquals(AudioCacheKind.entries.size, paths.distinct().size)
        assertFalse(AudioCacheKind.CLIP.file(files.root, "same_key") in paths)
    }

    private fun chunk(id: String) = LocalAudioChunk(
        chunkID = id, libraryID = "library", sessionID = "session", deviceID = "device", chunkSeq = 0,
        recordedAt = 1.0, durationSec = 60.0, timezoneOffset = 0, filePath = File(files.root, id).absolutePath,
        byteSize = 10, sha256 = "a".repeat(64),
    )

    private class TestLedger : ChunkLedgerStore {
        val updates = mutableMapOf<String, Pair<String, Boolean>>()
        val missing = mutableSetOf<String>()
        private val chunks = mutableListOf<LocalAudioChunk>()
        override fun insert(chunk: LocalAudioChunk) { chunks.add(chunk) }
        override fun readyToUpload(nowMs: Long, limit: Int) = chunks.filterNot { it.chunkID in missing }.take(limit)
        override fun pendingCount() = chunks.size - missing.size
        override fun uploadedUnsettled(limit: Int) = emptyList<LocalAudioChunk>()
        override fun markMissing(chunkID: String, error: String) { missing.add(chunkID) }
        override fun updateTranscriptionStatus(chunkID: String, transcriptionStatus: String, verifiedFile: Boolean) {
            updates[chunkID] = transcriptionStatus to verifiedFile
        }
        override fun markUploaded(chunkID: String, remoteSHA256: String, transcriptionStatus: String) = error("Unexpected upload")
        override fun markRetry(chunkID: String, retryCount: Int, nextRetryAtMs: Long, error: String) = error("Unexpected retry")
        override fun reclaimSettledFiles(maxBytesToKeep: Long): Int = error("Unexpected reclaim")
    }
}
