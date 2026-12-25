package com.momoagent.android.data

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import java.io.File

data class LocalAudioChunk(
    val chunkID: String,
    val libraryID: String,
    val sessionID: String,
    val deviceID: String,
    val chunkSeq: Int,
    val recordedAt: Double,
    val durationSec: Double,
    val timezoneOffset: Int,
    val codec: String = "aac",
    val sampleRate: Int = 16_000,
    val filePath: String,
    val byteSize: Int,
    val sha256: String,
    val uploadState: String = STATE_PENDING,
    val remoteSHA256: String? = null,
    val transcriptionStatus: String = "pending",
    val retryCount: Int = 0,
    val nextRetryAtMs: Long = 0L,
    val lastError: String? = null,
) {
    val sourceID: String get() = "$libraryID/$sessionID"

    fun toUploadMeta(): AudioChunkUploadMeta = AudioChunkUploadMeta(
        chunkID = chunkID,
        libraryID = libraryID,
        sessionID = sessionID,
        deviceID = deviceID,
        chunkSeq = chunkSeq,
        recordedAt = recordedAt,
        durationSec = durationSec,
        timezoneOffset = timezoneOffset,
        sourceKind = "phone",
        codec = codec,
        sampleRate = sampleRate,
        sha256 = sha256,
    )

    companion object {
        const val STATE_PENDING = "pending"
        const val STATE_UPLOADED = "uploaded"
        const val STATE_RECLAIMED = "reclaimed"
        const val STATE_MISSING = "missing"
    }
}

interface ChunkLedgerStore {
    fun insert(chunk: LocalAudioChunk)
    fun readyToUpload(nowMs: Long, limit: Int = 24): List<LocalAudioChunk>
    fun pendingCount(): Int
    fun resetRetryDeadlines() = Unit
    val uploadFailureMessage: String get() = "Upload paused"
    fun uploadedUnsettled(limit: Int = 24): List<LocalAudioChunk>
    fun markUploaded(chunkID: String, remoteSHA256: String, transcriptionStatus: String)
    fun markRetry(chunkID: String, retryCount: Int, nextRetryAtMs: Long, error: String)
    fun markMissing(chunkID: String, error: String = "Missing local file") {
        markRetry(chunkID, 999, Long.MAX_VALUE / 2, error)
    }
    fun updateTranscriptionStatus(chunkID: String, transcriptionStatus: String, verifiedFile: Boolean)
    fun reclaimSettledFiles(maxBytesToKeep: Long = 64L * 1024L * 1024L): Int
    fun totalLocalBytes(): Long = 0L
    fun clearAll() = Unit
}

/**
 * WAL-mode SQLite ledger tracking locally captured Android audio chunks and their
 * verified Mac CoreML upload/transcription lifecycle (`CODING_STANDARDS.md §2`).
 */
class AudioChunkLedger(context: Context) :
    SQLiteOpenHelper(context.applicationContext, DB_NAME, null, DB_VERSION),
    ChunkLedgerStore {

    override fun onConfigure(db: SQLiteDatabase) {
        super.onConfigure(db)
        db.enableWriteAheadLogging()
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE audio_chunks (
                chunk_id TEXT PRIMARY KEY,
                library_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                device_id TEXT NOT NULL,
                chunk_seq INTEGER NOT NULL,
                recorded_at REAL NOT NULL,
                duration_sec REAL NOT NULL,
                timezone_offset INTEGER NOT NULL,
                codec TEXT NOT NULL,
                sample_rate INTEGER NOT NULL,
                file_path TEXT NOT NULL,
                byte_size INTEGER NOT NULL,
                sha256 TEXT NOT NULL,
                upload_state TEXT NOT NULL DEFAULT 'pending',
                remote_sha256 TEXT,
                file_verified INTEGER NOT NULL DEFAULT 0,
                transcription_status TEXT NOT NULL DEFAULT 'pending',
                retry_count INTEGER NOT NULL DEFAULT 0,
                next_retry_at INTEGER NOT NULL DEFAULT 0,
                last_error TEXT
            )
            """.trimIndent(),
        )
        createIndexes(db)
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) {
            db.execSQL("ALTER TABLE audio_chunks ADD COLUMN file_verified INTEGER NOT NULL DEFAULT 0")
            db.execSQL("DROP INDEX IF EXISTS idx_chunks_upload")
            db.execSQL("DROP INDEX IF EXISTS idx_chunks_reclaim")
            createIndexes(db)
        }
    }

    private fun createIndexes(db: SQLiteDatabase) {
        db.execSQL("CREATE INDEX idx_chunks_path ON audio_chunks(file_path)")
        db.execSQL("CREATE INDEX idx_chunks_upload ON audio_chunks(upload_state, recorded_at, next_retry_at)")
        db.execSQL("CREATE INDEX idx_chunks_verify ON audio_chunks(upload_state, recorded_at) WHERE $UNSETTLED")
        db.execSQL("CREATE INDEX idx_chunks_reclaim ON audio_chunks(upload_state, recorded_at DESC) WHERE $RECLAIMABLE")
    }

    private val appContext = context.applicationContext
    override val uploadFailureMessage: String
        get() = appContext.getString(com.momoagent.android.R.string.capture_sync_retry_hint)

    fun containsPath(path: String): Boolean = readableDatabase.rawQuery(
        "SELECT 1 FROM audio_chunks WHERE file_path = ? LIMIT 1", arrayOf(path),
    ).use { it.moveToFirst() }

    override fun resetRetryDeadlines() {
        writableDatabase.execSQL("UPDATE audio_chunks SET next_retry_at = 0 WHERE upload_state = 'pending' AND next_retry_at > 0")
    }

    override fun insert(chunk: LocalAudioChunk) {
        val values = ContentValues().apply {
            put("chunk_id", chunk.chunkID)
            put("library_id", chunk.libraryID)
            put("session_id", chunk.sessionID)
            put("device_id", chunk.deviceID)
            put("chunk_seq", chunk.chunkSeq)
            put("recorded_at", chunk.recordedAt)
            put("duration_sec", chunk.durationSec)
            put("timezone_offset", chunk.timezoneOffset)
            put("codec", chunk.codec)
            put("sample_rate", chunk.sampleRate)
            put("file_path", chunk.filePath)
            put("byte_size", chunk.byteSize)
            put("sha256", chunk.sha256)
            put("upload_state", chunk.uploadState)
            put("remote_sha256", chunk.remoteSHA256)
            put("transcription_status", chunk.transcriptionStatus)
            put("retry_count", chunk.retryCount)
            put("next_retry_at", chunk.nextRetryAtMs)
            put("last_error", chunk.lastError)
        }
        writableDatabase.insertWithOnConflict("audio_chunks", null, values, SQLiteDatabase.CONFLICT_IGNORE)
    }

    override fun readyToUpload(nowMs: Long, limit: Int): List<LocalAudioChunk> =
        readableDatabase.query(
            "audio_chunks",
            null,
            "upload_state = ? AND next_retry_at <= ?",
            arrayOf(LocalAudioChunk.STATE_PENDING, nowMs.toString()),
            null,
            null,
            "recorded_at ASC",
            limit.toString(),
        ).use { cursor -> readAll(cursor) }

    override fun pendingCount(): Int =
        readableDatabase.rawQuery(
            "SELECT COUNT(*) FROM audio_chunks WHERE upload_state = ?",
            arrayOf(LocalAudioChunk.STATE_PENDING),
        ).use { cursor -> if (cursor.moveToFirst()) cursor.getInt(0) else 0 }

    override fun uploadedUnsettled(limit: Int): List<LocalAudioChunk> =
        readableDatabase.query(
            "audio_chunks",
            null,
            "upload_state = ? AND $UNSETTLED",
            arrayOf(LocalAudioChunk.STATE_UPLOADED),
            null,
            null,
            "recorded_at ASC",
            limit.toString(),
        ).use { cursor -> readAll(cursor) }

    override fun markUploaded(chunkID: String, remoteSHA256: String, transcriptionStatus: String) {
        val values = ContentValues().apply {
            put("upload_state", LocalAudioChunk.STATE_UPLOADED)
            put("remote_sha256", remoteSHA256.lowercase())
            put("file_verified", 0)
            put("transcription_status", transcriptionStatus)
            put("last_error", null as String?)
        }
        writableDatabase.update("audio_chunks", values, "chunk_id = ?", arrayOf(chunkID))
    }

    override fun markRetry(chunkID: String, retryCount: Int, nextRetryAtMs: Long, error: String) {
        val values = ContentValues().apply {
            put("retry_count", retryCount)
            put("next_retry_at", nextRetryAtMs)
            put("last_error", error.take(256))
        }
        writableDatabase.update("audio_chunks", values, "chunk_id = ?", arrayOf(chunkID))
    }

    override fun markMissing(chunkID: String, error: String) {
        val values = ContentValues().apply {
            put("upload_state", LocalAudioChunk.STATE_MISSING)
            put("last_error", error.take(256))
        }
        writableDatabase.update("audio_chunks", values, "chunk_id = ?", arrayOf(chunkID))
    }

    override fun updateTranscriptionStatus(chunkID: String, transcriptionStatus: String, verifiedFile: Boolean) {
        val values = ContentValues().apply {
            put("file_verified", if (verifiedFile) 1 else 0)
            put("transcription_status", if (verifiedFile) transcriptionStatus else "pending")
            if (!verifiedFile) {
                putNull("remote_sha256")
                put("upload_state", LocalAudioChunk.STATE_PENDING)
                put("next_retry_at", 0L)
            }
        }
        writableDatabase.update("audio_chunks", values, "chunk_id = ? AND upload_state = 'uploaded'", arrayOf(chunkID))
    }

    /**
     * Prunes local audio files ONLY when both verified Mac upload receipt
     * (`remote_sha256 == sha256`) and settled transcription (`done`/`silent`) exist,
     * honoring `maxBytesToKeep` by retaining the newest settled files up to budget.
     */
    override fun reclaimSettledFiles(maxBytesToKeep: Long): Int {
        val candidates = readableDatabase.query(
            "audio_chunks",
            null,
            "upload_state = ? AND $RECLAIMABLE",
            arrayOf(LocalAudioChunk.STATE_UPLOADED),
            null,
            null,
            "recorded_at DESC",
        ).use { readAll(it) }

        var keptBytes = 0L
        val toReclaim = mutableListOf<LocalAudioChunk>()
        for (chunk in candidates) {
            val file = File(chunk.filePath)
            val size = if (file.exists()) file.length() else chunk.byteSize.toLong().coerceAtLeast(0L)
            if (maxBytesToKeep > 0L && keptBytes + size <= maxBytesToKeep) {
                keptBytes += size
            } else {
                toReclaim += chunk
            }
        }

        var reclaimed = 0
        for (chunk in toReclaim) {
            val file = File(chunk.filePath)
            val parent = file.parentFile
            if (!file.exists() || file.delete()) {
                if (parent != null && parent.name != "recordings" && parent.list()?.isEmpty() == true) {
                    runCatching { parent.delete() }
                }
                val values = ContentValues().apply { put("upload_state", LocalAudioChunk.STATE_RECLAIMED) }
                writableDatabase.update("audio_chunks", values, "chunk_id = ?", arrayOf(chunk.chunkID))
                reclaimed += 1
            }
        }
        return reclaimed
    }

    override fun totalLocalBytes(): Long =
        readableDatabase.rawQuery(
            "SELECT COALESCE(SUM(byte_size), 0) FROM audio_chunks WHERE upload_state IN (?, ?)",
            arrayOf(LocalAudioChunk.STATE_PENDING, LocalAudioChunk.STATE_UPLOADED),
        ).use { cursor -> if (cursor.moveToFirst()) cursor.getLong(0) else 0L }

    override fun clearAll() {
        writableDatabase.delete("audio_chunks", null, null)
    }

    private fun readAll(cursor: Cursor): List<LocalAudioChunk> {
        val result = mutableListOf<LocalAudioChunk>()
        while (cursor.moveToNext()) {
            result += LocalAudioChunk(
                chunkID = cursor.getString(cursor.getColumnIndexOrThrow("chunk_id")),
                libraryID = cursor.getString(cursor.getColumnIndexOrThrow("library_id")),
                sessionID = cursor.getString(cursor.getColumnIndexOrThrow("session_id")),
                deviceID = cursor.getString(cursor.getColumnIndexOrThrow("device_id")),
                chunkSeq = cursor.getInt(cursor.getColumnIndexOrThrow("chunk_seq")),
                recordedAt = cursor.getDouble(cursor.getColumnIndexOrThrow("recorded_at")),
                durationSec = cursor.getDouble(cursor.getColumnIndexOrThrow("duration_sec")),
                timezoneOffset = cursor.getInt(cursor.getColumnIndexOrThrow("timezone_offset")),
                codec = cursor.getString(cursor.getColumnIndexOrThrow("codec")),
                sampleRate = cursor.getInt(cursor.getColumnIndexOrThrow("sample_rate")),
                filePath = cursor.getString(cursor.getColumnIndexOrThrow("file_path")),
                byteSize = cursor.getInt(cursor.getColumnIndexOrThrow("byte_size")),
                sha256 = cursor.getString(cursor.getColumnIndexOrThrow("sha256")),
                uploadState = cursor.getString(cursor.getColumnIndexOrThrow("upload_state")),
                remoteSHA256 = cursor.getString(cursor.getColumnIndexOrThrow("remote_sha256")),
                transcriptionStatus = cursor.getString(cursor.getColumnIndexOrThrow("transcription_status")),
                retryCount = cursor.getInt(cursor.getColumnIndexOrThrow("retry_count")),
                nextRetryAtMs = cursor.getLong(cursor.getColumnIndexOrThrow("next_retry_at")),
                lastError = cursor.getString(cursor.getColumnIndexOrThrow("last_error")),
            )
        }
        return result
    }

    companion object {
        private const val DB_NAME = "momo_audio_ledger.sqlite"
        private const val DB_VERSION = 2
        private const val UNSETTLED = "(file_verified = 0 OR transcription_status NOT IN ('done', 'silent', 'failed'))"
        private const val RECLAIMABLE = "file_verified = 1 AND remote_sha256 = sha256 AND LENGTH(remote_sha256) = 64 AND transcription_status IN ('done', 'silent')"

        @Volatile
        private var instance: AudioChunkLedger? = null

        fun getInstance(context: Context): AudioChunkLedger =
            instance ?: synchronized(this) {
                instance ?: AudioChunkLedger(context.applicationContext).also { instance = it }
            }
    }
}
