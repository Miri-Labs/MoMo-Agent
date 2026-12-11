package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.ChunkLedgerStore
import com.momoagent.android.data.LocalAudioChunk
import java.io.File
import java.nio.ByteBuffer
import java.security.MessageDigest
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class AudioUploadCoordinatorTest {
    @get:Rule
    val tempDir = TemporaryFolder()

    @Test
    fun probesSingleChunkThenRampsToBinaryBatchAndReclaimsOnlyVerifiedSettledFiles() = runBlocking {
        val seenSingle = mutableListOf<RecordedRequest>()
        val seenBatch = mutableListOf<ByteArray>()
        var batchStatusVerifyFiles = false
        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                return when {
                    path.endsWith("/v1/audio/chunks") -> {
                        seenSingle += request
                        val metaRaw = request.getHeader("X-MoMo-Chunk-Meta").orEmpty()
                        val meta = String(java.util.Base64.getDecoder().decode(metaRaw), Charsets.UTF_8)
                        val chunkID = Regex("\"chunk_id\":\"([^\"]+)\"").find(meta)?.groupValues?.get(1).orEmpty()
                        val sha = Regex("\"sha256\":\"([^\"]+)\"").find(meta)?.groupValues?.get(1).orEmpty()
                        MockResponse().setBody(
                            """{"accepted":true,"chunk_id":"$chunkID","source_id":"lib-1/sess-1","sha256":"$sha","transcription_status":"pending"}""",
                        )
                    }
                    path.endsWith("/v1/audio/chunks/batch") -> {
                        val raw = request.body.readByteArray()
                        seenBatch += raw
                        val manifestLen = ByteBuffer.wrap(raw, 0, 4).int
                        val manifestJson = String(raw, 4, manifestLen, Charsets.UTF_8)
                        val chunks = Regex("\"chunk_id\":\"([^\"]+)\"[^}]+?\"sha256\":\"([^\"]+)\"").findAll(manifestJson)
                            .map { m ->
                                val cid = m.groupValues[1]
                                val sha = m.groupValues[2]
                                """{"accepted":true,"chunk_id":"$cid","source_id":"lib-1/sess-1","sha256":"$sha","transcription_status":"pending"}"""
                            }
                            .joinToString(",")
                        MockResponse().setBody("""{"results":[$chunks]}""")
                    }
                    path.endsWith("/v1/audio/chunks/batch-status") -> {
                        val body = request.body.readUtf8()
                        batchStatusVerifyFiles = body.contains("\"verify_files\":true")
                        val c1Sha = sha256(ByteArray(180_000) { 1 })
                        val c2Sha = sha256(ByteArray(64_000) { 2 })
                        MockResponse().setBody(
                            """
                            {
                              "files_verified": true,
                              "statuses": {
                                "chunk-1": {"uploaded":true,"verified_source_id":"lib-1/sess-1","sha256":"$c1Sha","transcription_status":"done"},
                                "chunk-2": {"uploaded":false,"verified_source_id":"lib-1/sess-1","sha256":"$c2Sha","transcription_status":"pending"}
                              }
                            }
                            """.trimIndent(),
                        )
                    }
                    path.endsWith("/v1/transcription/status") -> {
                        MockResponse().setBody("""{"queue":{"pending":1,"processing":1,"done":5,"silent":0,"failed":0}}""")
                    }
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val base = server.url("").toString().trimEnd('/')
            val conn = AgentConnection(
                baseURL = base,
                dataURL = "$base/context",
                workspaceID = "ws-1",
                assistantID = "asst-1",
                instanceID = "inst-1",
                network = "tailscale",
            )
            val ledger = FakeChunkLedger()
            // 180 KB probe chunk (real 60s 24 kbps AAC segment) reliably exceeds 400 KB/s on loopback
            val f1 = writeChunkFile("c1.m4a", ByteArray(180_000) { 1 })
            ledger.insert(chunk("chunk-1", 0, f1))

            var settledNotified = 0
            val coordinator = AudioUploadCoordinator(
                api = AgentApi(),
                ledger = ledger,
                scope = scope,
                connectionProvider = { conn },
                credential = "secret",
                onTranscriptsSettled = { settledNotified += 1 },
            )

            // Pass 1: single-chunk slow-start probe
            coordinator.runUploadPass()
            assertEquals(1, seenSingle.size)
            assertNotNull(seenSingle[0].getHeader("Idempotency-Key"))
            assertTrue(coordinator.state.value.fastLinkMode)
            assertFalse(coordinator.state.value.isUploading)

            // Insert 2 more chunks -> Pass 2 escalates to binary batch endpoint!
            val f2 = writeChunkFile("c2.m4a", ByteArray(64_000) { 2 })
            val f3 = writeChunkFile("c3.m4a", ByteArray(64_000) { 3 })
            ledger.insert(chunk("chunk-2", 1, f2))
            ledger.insert(chunk("chunk-3", 2, f3))
            coordinator.runUploadPass()
            assertEquals(1, seenBatch.size)
            assertEquals(0, ledger.pendingCount())
            assertNull(coordinator.state.value.lastError)

            // Verify unsettled chunks: chunk-1 is verified+done -> reclaimed & deleted from disk;
            // chunk-2 has uploaded:false -> healed back to pending and file kept!
            coordinator.verifyUnsettledChunks()
            assertTrue(batchStatusVerifyFiles)
            assertFalse("Verified settled chunk-1 should be deleted", f1.exists())
            assertTrue("Unverified chunk-2 must NOT be deleted", f2.exists())
            assertEquals(LocalAudioChunk.STATE_RECLAIMED, ledger.items["chunk-1"]?.uploadState)
            assertEquals(LocalAudioChunk.STATE_PENDING, ledger.items["chunk-2"]?.uploadState)
            assertEquals(1, settledNotified)
            assertEquals(2, coordinator.state.value.macQueuePending)
        } finally {
            scope.cancel()
            server.shutdown()
        }
    }

    @Test
    fun preservesLastErrorAndStepsDownOnTransportFailure() = runBlocking {
        val server = MockWebServer()
        server.enqueue(MockResponse().setResponseCode(503).setBody("""{"error":"mac busy"}"""))
        server.start()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val base = server.url("").toString().trimEnd('/')
            val conn = AgentConnection(
                baseURL = base,
                dataURL = "$base/context",
                workspaceID = "ws-1",
                assistantID = "asst-1",
                instanceID = "inst-1",
                network = "tailscale",
            )
            val ledger = FakeChunkLedger()
            val f1 = writeChunkFile("err.m4a", ByteArray(4_096) { 7 })
            ledger.insert(chunk("chunk-err", 0, f1))

            val coordinator = AudioUploadCoordinator(
                api = AgentApi(),
                ledger = ledger,
                scope = scope,
                connectionProvider = { conn },
                credential = "secret",
            )
            coordinator.runUploadPass()
            assertFalse(coordinator.state.value.isUploading)
            assertFalse(coordinator.state.value.fastLinkMode)
            assertNotNull("Transport outage must surface lastError", coordinator.state.value.lastError)
            assertTrue("Failed chunk file must remain on disk", f1.exists())
            assertEquals(1, ledger.items["chunk-err"]?.retryCount)
        } finally {
            scope.cancel()
            server.shutdown()
        }
    }

    private fun writeChunkFile(name: String, bytes: ByteArray): File =
        File(tempDir.root, name).apply { writeBytes(bytes) }

    private fun chunk(id: String, seq: Int, file: File): LocalAudioChunk {
        val bytes = file.readBytes()
        return LocalAudioChunk(
            chunkID = id,
            libraryID = "lib-1",
            sessionID = "sess-1",
            deviceID = "dev-1",
            chunkSeq = seq,
            recordedAt = 1_760_000_000.0 + seq * 60.0,
            durationSec = 60.0,
            timezoneOffset = 28_800,
            filePath = file.absolutePath,
            byteSize = bytes.size,
            sha256 = sha256(bytes),
        )
    }

    private fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private class FakeChunkLedger : ChunkLedgerStore {
        val items = LinkedHashMap<String, LocalAudioChunk>()

        override fun insert(chunk: LocalAudioChunk) {
            items.putIfAbsent(chunk.chunkID, chunk)
        }

        override fun readyToUpload(nowMs: Long, limit: Int): List<LocalAudioChunk> =
            items.values.filter { it.uploadState == LocalAudioChunk.STATE_PENDING && it.nextRetryAtMs <= nowMs }
                .sortedBy { it.recordedAt }
                .take(limit)

        override fun pendingCount(): Int =
            items.values.count { it.uploadState == LocalAudioChunk.STATE_PENDING }

        override fun uploadedUnsettled(limit: Int): List<LocalAudioChunk> =
            items.values.filter {
                it.uploadState == LocalAudioChunk.STATE_UPLOADED &&
                    it.transcriptionStatus !in setOf("done", "silent")
            }.take(limit)

        override fun markUploaded(chunkID: String, remoteSHA256: String, transcriptionStatus: String) {
            items[chunkID]?.let {
                items[chunkID] = it.copy(
                    uploadState = LocalAudioChunk.STATE_UPLOADED,
                    remoteSHA256 = remoteSHA256,
                    transcriptionStatus = transcriptionStatus,
                    lastError = null,
                )
            }
        }

        override fun markRetry(chunkID: String, retryCount: Int, nextRetryAtMs: Long, error: String) {
            items[chunkID]?.let {
                items[chunkID] = it.copy(retryCount = retryCount, nextRetryAtMs = nextRetryAtMs, lastError = error)
            }
        }

        override fun updateTranscriptionStatus(chunkID: String, transcriptionStatus: String, verifiedFile: Boolean) {
            items[chunkID]?.let {
                val heal = !verifiedFile && transcriptionStatus in setOf("pending", "failed")
                items[chunkID] = it.copy(
                    transcriptionStatus = transcriptionStatus,
                    uploadState = if (heal) LocalAudioChunk.STATE_PENDING else it.uploadState,
                    nextRetryAtMs = if (heal) 0L else it.nextRetryAtMs,
                )
            }
        }

        override fun reclaimSettledFiles(maxBytesToKeep: Long): Int {
            var reclaimed = 0
            for ((id, chunk) in items.entries.toList()) {
                if (chunk.uploadState == LocalAudioChunk.STATE_UPLOADED &&
                    chunk.remoteSHA256 == chunk.sha256 &&
                    chunk.transcriptionStatus in setOf("done", "silent")
                ) {
                    val f = File(chunk.filePath)
                    if (!f.exists() || f.delete()) {
                        items[id] = chunk.copy(uploadState = LocalAudioChunk.STATE_RECLAIMED)
                        reclaimed += 1
                    }
                }
            }
            return reclaimed
        }
    }
}
