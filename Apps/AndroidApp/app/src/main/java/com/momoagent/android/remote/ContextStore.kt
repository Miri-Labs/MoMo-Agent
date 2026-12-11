package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.AgentLink
import com.momoagent.android.data.ContextMemory
import com.momoagent.android.data.ContextSource
import com.momoagent.android.data.ContextSpan
import com.momoagent.android.data.ContextWindow
import com.momoagent.android.data.LifeIllustrationItem
import com.momoagent.android.data.LifeIllustrationSettings
import com.momoagent.android.data.MemoryDreamResponse
import com.momoagent.android.data.RecordingLink
import com.momoagent.android.data.VoiceprintBindRequest
import com.momoagent.android.data.VoiceprintBindResponse
import com.momoagent.android.data.VoiceprintProfile
import com.momoagent.android.data.VoiceprintRejectRequest
import com.momoagent.android.data.VoiceprintRejectResponse
import com.momoagent.android.data.parseAgentLink
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext

data class TranscriptDetail(
    val source: ContextSource,
    val window: ContextWindow? = null,
    val text: String = "",
    val spans: List<ContextSpan> = emptyList(),
    val nextOffset: Int? = null,
    val complete: Boolean = false,
)

data class TranscriptSearchHit(
    val source: ContextSource,
    val window: ContextWindow,
    val snippet: String,
)

sealed interface RecordingLinkResult {
    data class Found(
        val source: ContextSource,
        val span: ContextSpan,
        val window: ContextWindow?,
    ) : RecordingLinkResult
    data object Missing : RecordingLinkResult
    data object Changed : RecordingLinkResult
    data class Failed(val message: String) : RecordingLinkResult
}

sealed interface MemoryLinkResult {
    data class Found(val memory: ContextMemory) : MemoryLinkResult
    data object Missing : MemoryLinkResult
    data class Failed(val message: String) : MemoryLinkResult
}

data class ContextState(
    val memories: List<ContextMemory> = emptyList(),
    val memoriesRevision: Long = 0L,
    val sources: List<ContextSource> = emptyList(),
    val illustrations: List<LifeIllustrationItem> = emptyList(),
    val illustrationSettings: LifeIllustrationSettings? = null,
    val voiceprintProfiles: List<VoiceprintProfile> = emptyList(),
    val windowSummaries: Map<String, String> = emptyMap(),
    val memoriesLoading: Boolean = true,
    val sourcesLoading: Boolean = true,
    val illustrationsLoading: Boolean = false,
    val memoriesFailure: String? = null,
    val sourcesFailure: String? = null,
    val detail: TranscriptDetail? = null,
    val detailLoading: Boolean = false,
    val detailFailure: String? = null,
    val searchQuery: String = "",
    val searchHits: List<TranscriptSearchHit> = emptyList(),
    val searchLoading: Boolean = false,
    val searchFailure: String? = null,
)

@Serializable
private data class ContextDiskCache(
    val memoriesRevision: Long = 0L,
    val memories: List<ContextMemory> = emptyList(),
    val sources: List<ContextSource> = emptyList(),
    val illustrations: List<LifeIllustrationItem> = emptyList(),
)

/** View of the Mac v0.8.38 context APIs used by Memory, Transcripts, Life Illustrations, and Settings. */
class ContextStore(
    private val api: AgentApi,
    private val scope: CoroutineScope,
    connection: AgentConnection,
    private val credential: String,
    private val cacheFile: File? = null,
) {
    @Volatile
    private var connection: AgentConnection = connection
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

    private val _state = MutableStateFlow(ContextState())
    val state: StateFlow<ContextState> = _state
    private var memoriesJob: Job? = null
    private var sourcesJob: Job? = null
    private var illustrationsJob: Job? = null
    private var detailJob: Job? = null
    private var searchJob: Job? = null
    private var detailRequest = 0
    private var searchGeneration = 0
    private val fullSources = LinkedHashMap<String, TranscriptDetail>()
    private val illustrationImages = ConcurrentHashMap<String, ByteArray>()
    private val persistMutex = Mutex()
    private val restoreJob: Job?

    init {
        restoreJob = if (cacheFile != null) {
            scope.launch(Dispatchers.IO) { restoreCache() }
        } else {
            null
        }
    }

    fun updateConnection(next: AgentConnection) {
        connection = next
    }

    fun loadAll() {
        loadMemories()
        loadSources()
        loadIllustrations()
    }

    fun refresh() = loadAll()

    fun loadMemories() {
        memoriesJob?.cancel()
        memoriesJob = scope.launch {
            restoreJob?.join()
            _state.update { it.copy(memoriesLoading = true, memoriesFailure = null) }
            try {
                val (items, rev) = fetchMemoriesWithRevision(
                    cachedRevision = _state.value.memoriesRevision.takeIf { it > 0L && _state.value.memories.isNotEmpty() },
                    cachedItems = _state.value.memories,
                )
                _state.update {
                    it.copy(
                        memories = items,
                        memoriesRevision = rev,
                        memoriesLoading = false,
                        memoriesFailure = null,
                    )
                }
                persistCache()
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(memoriesLoading = false, memoriesFailure = error.message) }
            }
        }
    }

    fun forgetMemory(memory: ContextMemory) {
        scope.launch {
            try {
                val opID = UUID.randomUUID().toString().lowercase()
                val baseRevision = maxOf(memory.revision, _state.value.memoriesRevision)
                withContext(Dispatchers.IO) {
                    api.forgetMemory(connection, credential, memory.id, opID, baseRevision)
                }
                _state.update { current ->
                    current.copy(memories = current.memories.filterNot { it.id == memory.id })
                }
                loadMemories()
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(memoriesFailure = error.message) }
            }
        }
    }

    suspend fun triggerDream(): Result<MemoryDreamResponse> = try {
        val response = withContext(Dispatchers.IO) { api.triggerMemoryDream(connection, credential) }
        Result.success(response)
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        Result.failure(error)
    }

    fun loadIllustrations() {
        illustrationsJob?.cancel()
        illustrationsJob = scope.launch {
            _state.update { it.copy(illustrationsLoading = true) }
            try {
                val items = fetchIllustrations()
                val settings = runCatching {
                    withContext(Dispatchers.IO) { api.lifeIllustrationSettings(connection, credential) }
                }.getOrNull()
                _state.update {
                    it.copy(
                        illustrations = items,
                        illustrationSettings = settings ?: it.illustrationSettings,
                        illustrationsLoading = false,
                    )
                }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                _state.update { it.copy(illustrationsLoading = false) }
            }
        }
    }

    fun updateIllustrationEnabled(enabled: Boolean) {
        scope.launch {
            runCatching {
                val updated = withContext(Dispatchers.IO) {
                    api.updateLifeIllustrationSettings(connection, credential, enabled = enabled)
                }
                _state.update { it.copy(illustrationSettings = updated) }
            }
        }
    }

    fun updateIllustrationInterval(intervalHours: Int) {
        scope.launch {
            runCatching {
                val updated = withContext(Dispatchers.IO) {
                    api.updateLifeIllustrationSettings(connection, credential, intervalHours = intervalHours)
                }
                _state.update { it.copy(illustrationSettings = updated) }
            }
        }
    }

    fun retryIllustrations() {
        scope.launch {
            runCatching {
                val updated = withContext(Dispatchers.IO) {
                    api.retryLifeIllustrations(connection, credential)
                }
                _state.update { it.copy(illustrationSettings = updated) }
            }
        }
    }

    fun deleteIllustration(id: String) {
        scope.launch {
            try {
                withContext(Dispatchers.IO) { api.deleteLifeIllustration(connection, credential, id) }
                _state.update { current ->
                    current.copy(illustrations = current.illustrations.filterNot { it.id == id })
                }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                // Keep existing state on error.
            }
        }
    }

    suspend fun loadIllustrationImage(sha256: String): ByteArray? {
        if (sha256.length != 64) return null
        illustrationImages[sha256]?.let { return it }
        return try {
            val bytes = withContext(Dispatchers.IO) {
                api.downloadLifeIllustrationAsset(connection, credential, sha256)
            }
            if (illustrationImages.size > 48) {
                illustrationImages.keys.firstOrNull()?.let(illustrationImages::remove)
            }
            illustrationImages[sha256] = bytes
            bytes
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            null
        }
    }

    private suspend fun fetchIllustrations(): List<LifeIllustrationItem> {
        val byID = LinkedHashMap<String, LifeIllustrationItem>()
        var cursor = "0"
        var pages = 0
        while (pages < 20) {
            pages += 1
            val page = withContext(Dispatchers.IO) {
                api.lifeIllustrationManifest(connection, credential, cursor = cursor, limit = 100)
            }
            for (item in page.items) {
                if (item.deleted) byID.remove(item.id) else byID[item.id] = item
            }
            if (!page.hasMore || page.nextCursor == cursor || page.items.isEmpty()) break
            cursor = page.nextCursor
        }
        return byID.values.sortedByDescending { it.windowStart }
    }

    fun loadSources() {
        sourcesJob?.cancel()
        sourcesJob = scope.launch {
            _state.update { it.copy(sourcesLoading = true, sourcesFailure = null) }
            try {
                val items = fetchSources()
                _state.update {
                    it.copy(sources = items, sourcesLoading = false, sourcesFailure = null)
                }
                persistCache()
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(sourcesLoading = false, sourcesFailure = error.message) }
            }
        }
    }

    suspend fun requestRetranscribe(sourceID: String): Result<Unit> = try {
        withContext(Dispatchers.IO) {
            api.requestRetranscribe(connection, credential, sourceID, onlyFailed = false)
        }
        Result.success(Unit)
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        Result.failure(error)
    }

    fun lookupWindowSummary(detail: TranscriptDetail) {
        val window = detail.window ?: return
        val libID = detail.source.id.substringBefore('/')
        if (libID.isBlank() || detail.source.revision.isBlank()) return
        scope.launch {
            runCatching {
                val found = withContext(Dispatchers.IO) {
                    api.lookupRecordingSummaries(
                        connection = connection,
                        credential = credential,
                        libraryID = libID,
                        revisions = mapOf(window.id to detail.source.revision),
                    )
                }
                val text = found[window.id]?.text?.takeIf { it.isNotBlank() }
                if (text != null) {
                    _state.update { it.copy(windowSummaries = it.windowSummaries + (window.id to text)) }
                }
            }
        }
    }

    suspend fun requestWindowSummary(detail: TranscriptDetail): Result<String> {
        val window = detail.window ?: return Result.failure(IllegalStateException("Missing window"))
        val libID = detail.source.id.substringBefore('/')
        val text = detail.text.takeIf { it.isNotBlank() }
            ?: detail.spans.joinToString("\n") { it.text }
        if (text.isBlank()) return Result.failure(IllegalStateException("Empty transcript"))
        return try {
            var receipt = withContext(Dispatchers.IO) {
                api.requestRecordingSummary(
                    connection = connection,
                    credential = credential,
                    libraryID = libID,
                    windowID = window.id,
                    revision = detail.source.revision,
                    text = text,
                    userRequested = true,
                )
            }
            if (receipt.text.isNullOrBlank() && receipt.id.isNotBlank() && receipt.state != "failed") {
                repeat(15) {
                    delay(2_000L)
                    val polled = runCatching {
                        withContext(Dispatchers.IO) { api.recordingSummary(connection, credential, receipt.id) }
                    }.getOrNull() ?: return@repeat
                    receipt = polled
                    if (!polled.text.isNullOrBlank() || polled.state in setOf("done", "failed")) {
                        return@repeat
                    }
                }
            }
            val finalText = receipt.text?.takeIf { it.isNotBlank() }
            if (finalText != null) {
                _state.update { it.copy(windowSummaries = it.windowSummaries + (window.id to finalText)) }
            }
            loadSources()
            if (receipt.state == "failed" && !receipt.error.isNullOrBlank()) {
                Result.failure(IOException(receipt.error))
            } else {
                Result.success(finalText ?: receipt.state)
            }
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            Result.failure(error)
        }
    }

    fun loadVoiceprintProfiles() {
        scope.launch {
            runCatching {
                val profiles = withContext(Dispatchers.IO) {
                    api.voiceprintProfiles(connection, credential, compact = true)
                }
                _state.update { it.copy(voiceprintProfiles = profiles) }
            }
        }
    }

    suspend fun bindTranscriptSpeaker(request: VoiceprintBindRequest): Result<VoiceprintBindResponse> = try {
        val res = withContext(Dispatchers.IO) { api.bindTranscriptSpeaker(connection, credential, request) }
        fullSources.remove(request.sourceID)
        loadVoiceprintProfiles()
        loadSources()
        val currentDetail = _state.value.detail
        if (currentDetail != null && currentDetail.source.id == request.sourceID) {
            openSource(currentDetail.source, currentDetail.window)
        }
        Result.success(res)
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        Result.failure(error)
    }

    suspend fun rejectTranscriptSpeaker(request: VoiceprintRejectRequest): Result<VoiceprintRejectResponse> = try {
        val res = withContext(Dispatchers.IO) { api.rejectSpeakerMatch(connection, credential, request) }
        fullSources.remove(request.sourceID)
        loadSources()
        val currentDetail = _state.value.detail
        if (currentDetail != null && currentDetail.source.id == request.sourceID) {
            openSource(currentDetail.source, currentDetail.window)
        }
        Result.success(res)
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        Result.failure(error)
    }

    /**
     * Generates a single Markdown document containing available transcripts for the selected day,
     * preserving timestamps and speakers without waiting for unfinished processing (`AGENTS.md` 2026-10-20).
     */
    suspend fun buildDayTranscriptMarkdown(
        dayISO: String,
        sources: List<ContextSource>,
        meLabel: String,
    ): String = buildRangeTranscriptMarkdown(
        titleLabel = dayISO,
        startEpochSec = null,
        endEpochSec = null,
        sources = sources,
        meLabel = meLabel,
    )

    /**
     * Generates a single Markdown document for an arbitrary (including cross-day) time range,
     * preserving date + timestamps and speaker labels without raw audio (`AGENTS.md` 2026-10-20).
     */
    suspend fun buildRangeTranscriptMarkdown(
        titleLabel: String,
        startEpochSec: Double?,
        endEpochSec: Double?,
        sources: List<ContextSource>,
        meLabel: String,
    ): String {
        val dateTimeFmt = java.time.format.DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm:ss")
        val timeFmt = java.time.format.DateTimeFormatter.ofPattern("HH:mm:ss")
        val zone = java.time.ZoneId.systemDefault()
        val multiDay = startEpochSec != null && endEpochSec != null &&
            java.time.Instant.ofEpochSecond(startEpochSec.toLong()).atZone(zone).toLocalDate() !=
            java.time.Instant.ofEpochSecond(endEpochSec.toLong()).atZone(zone).toLocalDate()
        val activeFmt = if (multiDay) dateTimeFmt else timeFmt
        val sb = StringBuilder()
        sb.append("# MoMo Agent · ").append(titleLabel).append("\n\n")
        val candidateSources = sources.distinctBy { it.id }
            .filter { source ->
                if (startEpochSec == null && endEpochSec == null) return@filter true
                val s = startEpochSec ?: Double.NEGATIVE_INFINITY
                val e = endEpochSec ?: Double.POSITIVE_INFINITY
                if (source.windows.isNotEmpty()) {
                    source.windows.any { w ->
                        val ws = w.recordedAt ?: source.recordedAt ?: return@any true
                        val we = w.endAt ?: ws
                        we >= s && ws <= e
                    }
                } else {
                    val ts = source.recordedAt ?: return@filter true
                    ts in s..e
                }
            }
            .sortedBy { it.recordedAt ?: 0.0 }
        for (source in candidateSources) {
            val detail = runCatching { loadFullSource(source) }.getOrNull()
            val filteredSpans = detail?.spans.orEmpty().filter { span ->
                val ts = span.recordedAt ?: source.recordedAt ?: 0.0
                (startEpochSec == null || ts >= startEpochSec) && (endEpochSec == null || ts <= endEpochSec)
            }
            if (startEpochSec != null && endEpochSec != null && detail != null && detail.spans.isNotEmpty() && filteredSpans.isEmpty()) {
                continue
            }
            val startLabel = (filteredSpans.firstOrNull()?.recordedAt ?: source.recordedAt)?.let {
                java.time.Instant.ofEpochSecond(it.toLong()).atZone(zone).format(activeFmt)
            } ?: ""
            sb.append("## ").append(startLabel.ifBlank { source.id }).append("\n\n")
            source.summary?.takeIf { it.isNotBlank() }?.let { summary ->
                sb.append("> ").append(summary.replace("\n", "\n> ")).append("\n\n")
            }
            if (filteredSpans.isNotEmpty()) {
                for (span in filteredSpans) {
                    val ts = span.recordedAt?.let {
                        java.time.Instant.ofEpochSecond(it.toLong()).atZone(zone).format(activeFmt)
                    } ?: ""
                    val speaker = span.speaker?.takeIf { it.isNotBlank() }
                        ?: if (span.isOwner == true) meLabel else null
                    sb.append("- ")
                    if (ts.isNotEmpty()) sb.append("`").append(ts).append("` ")
                    if (!speaker.isNullOrBlank()) sb.append("**").append(speaker).append("**: ")
                    sb.append(span.text.trim()).append("\n")
                }
                sb.append("\n")
            } else if (detail != null && detail.text.isNotBlank()) {
                sb.append(detail.text.trim()).append("\n\n")
            } else if (!source.preview.isNullOrBlank()) {
                sb.append(source.preview.trim()).append("\n\n")
            }
        }
        return sb.toString()
    }

    private fun restoreCache() {
        val file = cacheFile ?: return
        if (!file.exists()) return
        runCatching {
            val cached = json.decodeFromString<ContextDiskCache>(file.readText())
            _state.update {
                it.copy(
                    memories = cached.memories,
                    memoriesRevision = cached.memoriesRevision,
                    sources = cached.sources,
                    illustrations = cached.illustrations,
                    memoriesLoading = cached.memories.isEmpty(),
                    sourcesLoading = cached.sources.isEmpty(),
                )
            }
        }
    }

    private fun persistCache() {
        val file = cacheFile ?: return
        scope.launch(Dispatchers.IO) {
            restoreJob?.join()
            persistMutex.withLock {
                runCatching {
                    val current = _state.value
                    file.parentFile?.mkdirs()
                    val tmp = File(file.parentFile, file.name + ".tmp")
                    tmp.writeText(
                        json.encodeToString(
                            ContextDiskCache(
                                memoriesRevision = current.memoriesRevision,
                                memories = current.memories,
                                sources = current.sources,
                                illustrations = current.illustrations,
                            ),
                        ),
                    )
                    tmp.renameTo(file)
                }
            }
        }
    }

    private suspend fun fetchMemories(): List<ContextMemory> = fetchMemoriesWithRevision().first

    private suspend fun fetchMemoriesWithRevision(
        cachedRevision: Long? = null,
        cachedItems: List<ContextMemory> = emptyList(),
    ): Pair<List<ContextMemory>, Long> {
        var attempt = 0
        while (true) {
            attempt += 1
            try {
                val items = mutableListOf<ContextMemory>()
                var cursor: String? = null
                var revision: Long? = null
                var isDelta = false
                val removed = mutableSetOf<String>()
                do {
                    val page = withContext(Dispatchers.IO) {
                        api.contextMemories(
                            connection = connection,
                            credential = credential,
                            after = cursor,
                            revision = revision,
                            sinceRevision = if (cursor == null) cachedRevision else null,
                            limit = 200,
                        )
                    }
                    if (revision == null) {
                        revision = page.revision
                        if (cachedRevision != null && page.baseRevision == cachedRevision) {
                            isDelta = true
                            page.removedIDs?.let(removed::addAll)
                        }
                    }
                    items += page.items
                    cursor = page.nextCursor
                    if (page.items.isEmpty()) break
                } while (cursor != null && items.size < 20_000)
                val finalItems = if (isDelta) {
                    val byID = LinkedHashMap<String, ContextMemory>()
                    cachedItems.forEach { if (it.id !in removed) byID[it.id] = it }
                    items.forEach { byID[it.id] = it }
                    byID.values.toList()
                } else {
                    items
                }
                return finalItems to revision
            } catch (error: AgentHttpException) {
                if (error.status == 409 && attempt < 4) {
                    delay(150)
                    continue
                }
                throw error
            }
        }
    }

    private suspend fun fetchSources(): List<ContextSource> {
        val items = mutableListOf<ContextSource>()
        var cursor: String? = null
        do {
            val page = withContext(Dispatchers.IO) {
                api.contextSources(connection, credential, after = cursor, limit = 200)
            }
            items += page.items
            cursor = page.nextCursor
            if (page.items.isEmpty()) break
        } while (cursor != null && items.size < 20_000)
        return items
    }

    /**
     * Resolves a chat citation against the Mac. The link names a session and span,
     * while the data API identifies the source by its library/session id; the
     * citation URL returned with each span is the version/generation check.
     */
    suspend fun resolveRecordingLink(link: RecordingLink): RecordingLinkResult {
        var source = _state.value.sources.firstOrNull { it.matchesSession(link.sessionID) }
        if (source == null) {
            source = try {
                refreshSourcesAndFind(link.sessionID)
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                return RecordingLinkResult.Failed(error.message.orEmpty())
            }
        }
        if (source == null) return RecordingLinkResult.Missing

        var refreshed = false
        while (true) {
            val current = source ?: return RecordingLinkResult.Missing
            val detail = try {
                // A citation must observe the current source even when its text is cached.
                fetchFullSource(current)
            } catch (error: CancellationException) {
                throw error
            } catch (error: AgentHttpException) {
                when (error.status) {
                    404 -> {
                        evictSourceCache(current.id)
                        return RecordingLinkResult.Missing
                    }
                    409 -> {
                        evictSourceCache(current.id)
                        if (refreshed) return RecordingLinkResult.Changed
                        source = try {
                            refreshSourcesAndFind(link.sessionID)
                        } catch (error: CancellationException) {
                            throw error
                        } catch (error: Exception) {
                            return RecordingLinkResult.Failed(error.message.orEmpty())
                        } ?: return RecordingLinkResult.Missing
                        if (source.revision == current.revision) return RecordingLinkResult.Changed
                        refreshed = true
                        continue
                    }
                    else -> return RecordingLinkResult.Failed(error.message.orEmpty())
                }
            } catch (error: Exception) {
                if (!error.message.orEmpty().contains("Transcript changed", ignoreCase = true)) {
                    return RecordingLinkResult.Failed(error.message.orEmpty())
                }
                evictSourceCache(current.id)
                if (refreshed) return RecordingLinkResult.Changed
                source = try {
                    refreshSourcesAndFind(link.sessionID)
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    return RecordingLinkResult.Failed(error.message.orEmpty())
                } ?: return RecordingLinkResult.Missing
                if (source.revision == current.revision) return RecordingLinkResult.Changed
                refreshed = true
                continue
            }

            val span = detail.spans.firstOrNull { it.id.equals(link.spanID, ignoreCase = true) }
                ?: return RecordingLinkResult.Missing
            val citation = span.citationURL?.let(::parseAgentLink) as? AgentLink.Recording
                ?: return RecordingLinkResult.Changed
            if (citation.link != link) return RecordingLinkResult.Changed
            return RecordingLinkResult.Found(current, span, windowForSpan(current, detail.spans, span.id))
        }
    }

    private suspend fun refreshSourcesAndFind(sessionID: String): ContextSource? {
        val items = fetchSources()
        _state.update { it.copy(sources = items, sourcesLoading = false, sourcesFailure = null) }
        return items.firstOrNull { it.matchesSession(sessionID) }
    }

    suspend fun resolveMemoryLink(path: String): MemoryLinkResult {
        resolveMemoryPath(path, _state.value.memories)?.let { return MemoryLinkResult.Found(it) }
        return try {
            val items = fetchMemories()
            _state.update { it.copy(memories = items, memoriesLoading = false, memoriesFailure = null) }
            resolveMemoryPath(path, items)?.let { MemoryLinkResult.Found(it) }
                ?: MemoryLinkResult.Missing
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            MemoryLinkResult.Failed(error.message.orEmpty())
        }
    }

    private fun windowForSpan(
        source: ContextSource,
        spans: List<ContextSpan>,
        spanID: String,
    ): ContextWindow? {
        var position = 0
        for (span in spans) {
            val length = span.text.codePointCount(0, span.text.length)
            if (span.id.equals(spanID, ignoreCase = true)) {
                return source.windows.firstOrNull { position >= it.offset && position < it.end }
                    ?: source.windows.minByOrNull {
                        minOf(kotlin.math.abs(it.offset - position), kotlin.math.abs(it.end - position))
                    }
            }
            position += length + 1
        }
        return null
    }

    fun openSource(source: ContextSource, window: ContextWindow? = null) {
        detailRequest += 1
        val request = detailRequest
        detailJob?.cancel()
        val cached = synchronized(fullSources) { fullSources[cacheKey(source)] }
        if (cached != null) {
            _state.update {
                it.copy(
                    detail = cached.copy(window = window),
                    detailLoading = false,
                    detailFailure = null,
                )
            }
            return
        }
        _state.update {
            it.copy(
                detail = TranscriptDetail(source = source, window = window),
                detailLoading = true,
                detailFailure = null,
            )
        }
        detailJob = scope.launch {
            loadDetailPages(source, window, request, startOffset = 0, initial = TranscriptDetail(source, window))
        }
    }

    fun retryDetail() {
        val current = _state.value.detail ?: return
        detailRequest += 1
        val request = detailRequest
        detailJob?.cancel()
        _state.update { it.copy(detailLoading = true, detailFailure = null) }
        detailJob = scope.launch {
            loadDetailPages(current.source, current.window, request, current.nextOffset ?: 0, current)
        }
    }

    fun closeDetail() {
        detailRequest += 1
        detailJob?.cancel()
        detailJob = null
        _state.update {
            it.copy(detail = null, detailLoading = false, detailFailure = null)
        }
    }

    fun search(query: String) {
        val normalized = query.trim()
        searchJob?.cancel()
        searchGeneration += 1
        val generation = searchGeneration
        if (normalized.isEmpty()) {
            _state.update {
                it.copy(searchQuery = "", searchHits = emptyList(), searchLoading = false, searchFailure = null)
            }
            return
        }
        _state.update {
            it.copy(searchQuery = normalized, searchHits = emptyList(), searchLoading = true, searchFailure = null)
        }
        val sources = _state.value.sources
        searchJob = scope.launch {
            try {
                val hits = try {
                    val matches = withContext(Dispatchers.IO) { api.searchRecordings(connection, credential, normalized) }
                    val byID = sources.associateBy { it.id }
                    matches.map { match ->
                        val source = byID[match.sourceID]?.takeIf { it.revision == match.sourceRevision }
                            ?: ContextSource(id = match.sourceID, revision = match.sourceRevision, recordedAt = match.recordedAt)
                        val window = ContextWindow(
                            id = match.spanID,
                            sourceID = source.id,
                            sourceRevision = source.revision,
                            recordedAt = match.recordedAt,
                            offset = match.offset,
                            end = match.end,
                            totalCharacters = (match.end - match.offset).coerceAtLeast(0),
                        )
                        TranscriptSearchHit(source, window, listOfNotNull(match.speaker, match.text).joinToString(" · "))
                    }
                } catch (error: com.momoagent.android.data.AgentHttpException) {
                    if (error.status != 404) throw error
                    legacySearch(sources, normalized, generation)
                }
                if (generation != searchGeneration) return@launch
                _state.update { it.copy(searchHits = hits, searchLoading = false, searchFailure = null) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                if (generation == searchGeneration) {
                    _state.update { it.copy(searchLoading = false, searchFailure = error.message) }
                }
            }
        }
    }

    private suspend fun legacySearch(sources: List<ContextSource>, normalized: String, generation: Int): List<TranscriptSearchHit> {
        val semaphore = Semaphore(4)
        return coroutineScope {
            sources.map { source ->
                async(Dispatchers.IO) { semaphore.withPermit { findHits(source, normalized, generation) } }
            }.awaitAll().flatten()
        }
    }

    private suspend fun findHits(source: ContextSource, query: String, generation: Int): List<TranscriptSearchHit> {
        // A body read failure must surface as a search failure, not as "no matches".
        val detail = loadFullSource(source)
        if (generation != searchGeneration) return emptyList()
        val windows = source.windows.ifEmpty { listOf(syntheticWindow(source)) }
        val sourceMatch = source.summary?.contains(query, ignoreCase = true) == true ||
            source.preview?.contains(query, ignoreCase = true) == true
        val hits = mutableListOf<TranscriptSearchHit>()
        for (window in windows) {
            val local = windowText(detail, window)
            val index = local.indexOf(query, ignoreCase = true)
            val direct = window.summary?.contains(query, ignoreCase = true) == true ||
                window.preview?.contains(query, ignoreCase = true) == true
            if (index < 0 && !direct) continue
            val snippet = if (index >= 0) {
                snippet(local, index, query.length)
            } else {
                window.summary ?: window.preview ?: source.summary ?: source.preview.orEmpty()
            }
            hits += TranscriptSearchHit(source, window, snippet)
        }
        if (hits.isEmpty() && sourceMatch) {
            val window = windows.first()
            hits += TranscriptSearchHit(source, window, source.summary ?: source.preview.orEmpty())
        }
        return hits
    }

    private fun windowText(detail: TranscriptDetail, window: ContextWindow): String {
        val start = utf16Length(detail.text, window.offset)
        val end = utf16Length(detail.text, window.end)
        if (start >= detail.text.length) return ""
        return detail.text.substring(start.coerceAtLeast(0), end.coerceIn(start, detail.text.length))
    }

    private fun snippet(text: String, index: Int, length: Int): String {
        val start = (index - 48).coerceAtLeast(0)
        val end = (index + length + 96).coerceAtMost(text.length)
        return text.substring(start, end).replace('\n', ' ').trim()
    }

    private fun syntheticWindow(source: ContextSource): ContextWindow = ContextWindow(
        id = source.id,
        sourceID = source.id,
        sourceRevision = source.revision,
        recordedAt = source.recordedAt,
        endAt = source.recordedAt,
        offset = 0,
        end = source.totalCharacters,
        totalCharacters = source.totalCharacters,
        preview = source.preview,
        summary = source.summary,
    )

    private suspend fun loadDetailPages(
        source: ContextSource,
        window: ContextWindow?,
        request: Int,
        startOffset: Int,
        initial: TranscriptDetail,
    ) {
        var offset = startOffset
        var text = initial.text
        val spans = LinkedHashMap<String, ContextSpan>()
        initial.spans.forEach { spans[it.id] = it }
        try {
            while (true) {
                val page = withContext(Dispatchers.IO) {
                    api.contextSource(connection, credential, source, offset = offset, limit = 24_000)
                }
                if (request != detailRequest) return
                if (page.sourceRevision.isNotEmpty() && source.revision.isNotEmpty() &&
                    page.sourceRevision != source.revision
                ) {
                    throw IOException("Transcript changed; reload the list")
                }
                text += page.text
                page.spans.forEach { spans.putIfAbsent(it.id, it) }
                val next = page.nextOffset
                val nextDetail = TranscriptDetail(
                    source = source,
                    window = window,
                    text = text,
                    spans = spans.values.toList(),
                    nextOffset = next,
                    complete = next == null,
                )
                _state.update {
                    if (request != detailRequest) it
                    else it.copy(
                        detail = nextDetail,
                        detailLoading = next != null,
                        detailFailure = null,
                    )
                }
                if (next == null || next <= offset) break
                offset = next
            }
            _state.update { if (request == detailRequest) it.copy(detailLoading = false) else it }
            val loaded = _state.value.detail
            if (loaded != null && loaded.complete && loaded.source.id == source.id) {
                synchronized(fullSources) {
                    fullSources[cacheKey(source)] = loaded
                    while (fullSources.size > 24) {
                        val oldest = fullSources.keys.firstOrNull() ?: break
                        fullSources.remove(oldest)
                    }
                }
            }
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            if (request == detailRequest) {
                _state.update { it.copy(detailLoading = false, detailFailure = error.message) }
            }
        }
    }

    private suspend fun loadFullSource(source: ContextSource): TranscriptDetail {
        synchronized(fullSources) { fullSources[cacheKey(source)] }?.let { return it }
        return fetchFullSource(source)
    }

    /** Always reads the current source revision; used when a citation must be verified. */
    private suspend fun fetchFullSource(source: ContextSource): TranscriptDetail {
        var offset = 0
        var text = ""
        val spans = LinkedHashMap<String, ContextSpan>()
        while (true) {
            val page = withContext(Dispatchers.IO) {
                api.contextSource(connection, credential, source, offset = offset, limit = 24_000)
            }
            if (page.sourceRevision.isNotEmpty() && source.revision.isNotEmpty() && page.sourceRevision != source.revision) {
                throw IOException("Transcript changed; reload the list")
            }
            text += page.text
            page.spans.forEach { spans.putIfAbsent(it.id, it) }
            val next = page.nextOffset
            if (next == null || next <= offset) break
            offset = next
        }
        val detail = TranscriptDetail(source, text = text, spans = spans.values.toList(), complete = true)
        synchronized(fullSources) {
            fullSources[cacheKey(source)] = detail
            while (fullSources.size > 24) {
                val oldest = fullSources.keys.firstOrNull() ?: break
                fullSources.remove(oldest)
            }
        }
        return detail
    }

    private fun evictSourceCache(sourceID: String) {
        synchronized(fullSources) {
            fullSources.keys.filter { it.startsWith("$sourceID@") }.forEach(fullSources::remove)
        }
    }

    private fun cacheKey(source: ContextSource): String = source.id + "@" + source.revision

    private fun ContextSource.matchesSession(sessionID: String): Boolean =
        id.substringAfterLast('/').equals(sessionID, ignoreCase = true)

    /** Number of UTF-16 units represented in the first [codePoints] code points. */
    fun utf16Length(text: String, codePoints: Int): Int {
        if (codePoints <= 0) return 0
        var units = 0
        var points = 0
        while (units < text.length && points < codePoints) {
            val isPair = Character.isHighSurrogate(text[units]) &&
                units + 1 < text.length && Character.isLowSurrogate(text[units + 1])
            units += if (isPair) 2 else 1
            points += 1
        }
        return units
    }
}
