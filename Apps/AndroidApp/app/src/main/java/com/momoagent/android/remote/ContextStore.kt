package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.AgentLink
import com.momoagent.android.data.ContextMemory
import com.momoagent.android.data.ContextSource
import com.momoagent.android.data.ContextSpan
import com.momoagent.android.data.ContextWindow
import com.momoagent.android.data.LearnedPreferencesCounts
import com.momoagent.android.data.LearnedPreferencesResponse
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
import java.security.MessageDigest
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.LocalDateTime
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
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
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

data class TranscriptDetail(
    val source: ContextSource,
    val window: ContextWindow? = null,
    val text: String = "",
    val spans: List<ContextSpan> = emptyList(),
    val nextOffset: Int? = null,
    val complete: Boolean = false,
) {
    val summaryKey: String get() = "${source.id}@${source.revision}#${window?.id}"

    internal fun summaryInput(): SummaryInput {
        check(complete)
        val selected = requireNotNull(window)
        val started = requireNotNull(selected.recordedAt ?: source.recordedAt).toLong()
        val offset = selected.timezoneOffset ?: ZoneId.systemDefault().rules.getOffset(Instant.ofEpochSecond(started)).totalSeconds
        // Mac indexes one newline between spans in Unicode scalar offsets, and hashes canonical speaker-independent paragraphs.
        var position = 0
        val windowSpans = spans.filter { span ->
            val start = position
            position += span.text.codePointCount(0, span.text.length) + 1
            start < selected.end && position - 1 > selected.offset
        }
        val text = windowSpans.joinToString("\n\n") { it.text }
        require(text.isNotBlank())
        val fingerprint = canonicalSummaryFingerprint(text)
        val sessionID = normalizedSummaryUUID(source.id.substringAfter('/', ""))
        val firstSpanID = normalizedSummaryUUID(selected.firstSpanID)
            ?: extractWindowFirstSpanUUID(selected.id)
            ?: normalizedSummaryUUID(
                windowSpans.firstOrNull { it.text.hasTranscriptContent() }?.id
                    ?: windowSpans.firstOrNull()?.id,
            )
        val windowEndAt = selected.endAt?.takeIf { it.isFinite() }
            ?: windowSpans.mapNotNull { span ->
                if (span.text.hasTranscriptContent()) (span.endAt ?: span.recordedAt) else null
            }.filter { it.isFinite() }.maxOrNull()
        return SummaryInput(
            library = source.id.substringBefore('/'),
            window = "$started-$offset",
            fingerprint = fingerprint,
            text = text,
            sessionID = sessionID,
            firstSpanID = firstSpanID,
            windowEndAt = windowEndAt,
        )
    }
}

private fun normalizedSummaryUUID(raw: String?): String? {
    val trimmed = raw?.trim().orEmpty()
    if (trimmed.isEmpty()) return null
    return runCatching { UUID.fromString(trimmed).toString().lowercase() }.getOrNull()
}

private fun extractWindowFirstSpanUUID(windowID: String): String? {
    val afterHash = windowID.substringAfter('#', "")
    if (afterHash.length < 36) return null
    if (afterHash.length > 36 && afterHash[36].isLetterOrDigit()) return null
    return normalizedSummaryUUID(afterHash.take(36))
}

private val speakerTagPrefixRegex = Regex("""^\[([^\[\]\r\n]{1,32})][\s\p{Z}]*""")
private val preservedBracketTagRegex = Regex(
    """^(?:\d{4}-\d{2}-\d{2}|\d{1,2}:\d{2}(?::\d{2})?|MoMo\s|近期|日期参考|说话人归属提醒|本次新增|⚠️)""",
)

internal fun canonicalSummaryFingerprint(rawText: String): String {
    val normalizedParagraphs = rawText.replace("\r\n", "\n").replace('\r', '\n')
        .split("\n\n")
        .mapNotNull { paragraph ->
            var body = paragraph.trim { it.isWhitespace() }
            val match = speakerTagPrefixRegex.find(body)
            val tag = match?.groupValues?.get(1)?.trim { it.isWhitespace() }.orEmpty()
            if (match != null && tag.isNotEmpty() && !preservedBracketTagRegex.containsMatchIn(tag)) {
                body = body.substring(match.range.last + 1).trim { it.isWhitespace() }
            }
            body.takeIf { it.hasTranscriptContent() }
        }
    val canonical = if (normalizedParagraphs.isNotEmpty()) normalizedParagraphs.joinToString("\n\n") else rawText.trim { it.isWhitespace() }
    return MessageDigest.getInstance("SHA-256").digest(canonical.toByteArray(Charsets.UTF_8))
        .joinToString("") { "%02x".format(it) }
}

internal data class SummaryInput(
    val library: String,
    val window: String,
    val fingerprint: String,
    val text: String,
    val sessionID: String? = null,
    val firstSpanID: String? = null,
    val windowEndAt: Double? = null,
)

private val nonTranscript = Regex("[\\p{P}\\p{Z}\\s]+")
internal fun String.hasTranscriptContent(): Boolean = isNotBlank() && !nonTranscript.matches(this)

internal val illustrationIntervals = listOf(2, 3, 4, 6)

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
    data object Failed : RecordingLinkResult
}

sealed interface MemoryLinkResult {
    data class Found(val memory: ContextMemory) : MemoryLinkResult
    data object Missing : MemoryLinkResult
    data object Failed : MemoryLinkResult
}

private class TranscriptChanged : IOException()

enum class ContextFailure { Load, Mutation }

data class ContextState(
    val memories: List<ContextMemory> = emptyList(),
    val memoriesRevision: Long = 0L,
    val sources: List<ContextSource> = emptyList(),
    val illustrations: List<LifeIllustrationItem> = emptyList(),
    val illustrationSettings: LifeIllustrationSettings? = null,
    val voiceprintProfiles: List<VoiceprintProfile> = emptyList(),
    val windowSummaries: Map<String, String> = emptyMap(),
    val summaryLookupFailed: Boolean = false,
    val illustrationFailure: Boolean = false,
    val failedIllustrationDelete: String? = null,
    val memoriesLoading: Boolean = true,
    val sourcesLoading: Boolean = true,
    val illustrationsLoading: Boolean = false,
    val memoriesFailure: ContextFailure? = null,
    val sourcesFailure: ContextFailure? = null,
    val detail: TranscriptDetail? = null,
    val detailLoading: Boolean = false,
    val detailFailure: ContextFailure? = null,
    val searchQuery: String = "",
    val searchHits: List<TranscriptSearchHit> = emptyList(),
    val searchLoading: Boolean = false,
    val searchFailure: ContextFailure? = null,
    val learnedPreferences: LearnedPreferencesResponse = LearnedPreferencesResponse(),
    val learnedPreferencesLoading: Boolean = false,
    val learnedPreferencesLoaded: Boolean = false,
    val learnedPreferencesFailure: String? = null,
    val learnedPreferencesActionError: String? = null,
    val locallyRevokedPreferenceIDs: Set<String> = emptySet(),
    val busyPreferenceIDs: Set<String> = emptySet(),
)

@Serializable
private data class ContextDiskCache(
    val instanceID: String = "",
    val workspaceID: String = "",
    val memoriesRevision: Long = 0L,
    val memories: List<ContextMemory> = emptyList(),
    val sources: List<ContextSource> = emptyList(),
    val illustrations: List<LifeIllustrationItem> = emptyList(),
)

@Serializable
private data class SourcesDiskCache(
    val schemaVersion: Int = 1,
    val instanceID: String,
    val workspaceID: String,
    val sources: List<ContextSource> = emptyList(),
)

/** View of the Mac context APIs used by Memory, Transcripts, Life Illustrations, and Settings. */
class ContextStore(
    private val api: AgentApi,
    private val scope: CoroutineScope,
    connection: AgentConnection,
    private val credential: String,
    private val cacheFile: File? = null,
    private val cacheDir: File? = null,
) {
    @Volatile
    private var connection: AgentConnection = connection
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

    private val _state = MutableStateFlow(ContextState())
    val state: StateFlow<ContextState> = _state
    private val cacheJson = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    @Volatile private var hasLiveSources = false
    @Volatile private var learnedPreferencesPaneEpoch = 0L
    @Volatile private var learnedPreferencesPaneOpen = false
    private var hydrateJob: Job? = null
    private var memoriesJob: Job? = null
    private var learnedPreferencesJob: Job? = null
    private var sourcesJob: Job? = null
    private var illustrationsJob: Job? = null
    private var detailJob: Job? = null
    private var searchJob: Job? = null
    private var detailRequest = 0
    private var searchGeneration = 0
    private val fullSources = LinkedHashMap<String, TranscriptDetail>()
    private val illustrationImages = LinkedHashMap<String, ByteArray>(16, 0.75f, true)
    private val imageLocks = Array(8) { Mutex() }
    private var imageBytes = 0L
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

    init {
        hydrateSourcesDiskCache()
    }

    fun stop() {
        restoreJob?.cancel()
        hydrateJob?.cancel()
        memoriesJob?.cancel()
        learnedPreferencesJob?.cancel()
        sourcesJob?.cancel()
        illustrationsJob?.cancel()
        detailJob?.cancel()
        searchJob?.cancel()
    }

    private fun sourcesCacheFile(): File? = cacheDir?.let { File(it, "sources-cache-v1.json") }

    private fun hydrateSourcesDiskCache() {
        val file = sourcesCacheFile() ?: return
        hydrateJob = scope.launch {
            val cached = withContext(Dispatchers.IO) {
                runCatching {
                    if (!file.isFile || file.length() > MAX_SOURCES_CACHE_BYTES) return@runCatching null
                    val decoded = cacheJson.decodeFromString<SourcesDiskCache>(file.readText())
                    if (decoded.schemaVersion != 1 ||
                        decoded.instanceID != connection.instanceID ||
                        decoded.workspaceID != connection.workspaceID ||
                        decoded.sources.isEmpty()
                    ) {
                        null
                    } else {
                        decoded.sources
                    }
                }.getOrNull()
            }
            if (cached != null && !hasLiveSources) {
                _state.update { current ->
                    if (hasLiveSources || current.sources.isNotEmpty()) current
                    else current.copy(sources = cached, sourcesLoading = false)
                }
            }
        }
    }

    private suspend fun persistSourcesDiskCache(items: List<ContextSource>) {
        val file = sourcesCacheFile() ?: return
        withContext(Dispatchers.IO + NonCancellable) {
            runCatching {
                val payload = cacheJson.encodeToString(
                    SourcesDiskCache(
                        schemaVersion = 1,
                        instanceID = connection.instanceID,
                        workspaceID = connection.workspaceID,
                        sources = items,
                    ),
                )
                val bytes = payload.toByteArray(Charsets.UTF_8)
                if (bytes.size > MAX_SOURCES_CACHE_BYTES) return@runCatching
                synchronized(diskWriteLock) {
                    file.parentFile?.mkdirs()
                    val temp = File(file.parentFile, "${file.name}.tmp")
                    temp.writeBytes(bytes)
                    if (!temp.renameTo(file)) {
                        file.writeBytes(bytes)
                        temp.delete()
                    }
                }
            }
        }
    }

    companion object {
        private const val MAX_SOURCES_CACHE_BYTES = 16 * 1024 * 1024
        private val diskWriteLock = Any()
    }

    fun loadAll() {
        loadMemories()
        loadLearnedPreferences()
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
                _state.update { it.copy(memoriesLoading = false, memoriesFailure = ContextFailure.Load) }
            }
        }
    }

    fun forgetMemory(memory: ContextMemory) {
        scope.launch {
            try {
                val opID = UUID.randomUUID().toString().lowercase()
                withContext(Dispatchers.IO) {
                    api.forgetMemory(connection, credential, memory.id, opID, memory.revision)
                }
                _state.update { current ->
                    current.copy(memories = current.memories.filterNot { it.id == memory.id })
                }
                loadMemories()
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(memoriesFailure = ContextFailure.Mutation) }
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
            restoreJob?.join()
            _state.update { it.copy(illustrationsLoading = true, illustrationFailure = false) }
            try {
                val items = fetchIllustrations()
                _state.update { it.copy(illustrations = items) }
                val settings = withContext(Dispatchers.IO) { api.lifeIllustrationSettings(connection, credential) }
                _state.update {
                    it.copy(
                        illustrationSettings = settings,
                        illustrationsLoading = false,
                    )
                }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                _state.update { it.copy(illustrationsLoading = false, illustrationFailure = true) }
            }
        }
    }

    fun loadLearnedPreferences() {
        learnedPreferencesJob?.cancel()
        learnedPreferencesJob = scope.launch {
            _state.update { it.copy(learnedPreferencesLoading = true, learnedPreferencesFailure = null) }
            try {
                val fetched = withContext(Dispatchers.IO) {
                    api.fetchLearnedPreferences(connection, credential)
                }
                _state.update { current ->
                    val fetchedIDs = fetched.items.map { it.id }.toSet()
                    val keptRevoked = current.learnedPreferences.items.filter {
                        it.id in current.locallyRevokedPreferenceIDs && it.id !in fetchedIDs
                    }
                    current.copy(
                        learnedPreferences = fetched.copy(items = fetched.items + keptRevoked),
                        learnedPreferencesLoading = false,
                        learnedPreferencesLoaded = true,
                        learnedPreferencesFailure = null,
                        learnedPreferencesActionError = null,
                    )
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update {
                    it.copy(
                        learnedPreferencesLoading = false,
                        learnedPreferencesFailure = error.message.orEmpty(),
                    )
                }
            }
        }
    }

    fun updateIllustrationEnabled(enabled: Boolean) = updateIllustrations {
        api.updateLifeIllustrationSettings(connection, credential, enabled = enabled)
    }

    fun updateIllustrationInterval(intervalHours: Int) {
        require(intervalHours in illustrationIntervals)
        updateIllustrations { api.updateLifeIllustrationSettings(connection, credential, intervalHours = intervalHours) }
    }

    fun retryIllustrations() = updateIllustrations { api.retryLifeIllustrations(connection, credential) }

    private fun updateIllustrations(request: () -> LifeIllustrationSettings) {
        scope.launch {
            try {
                val updated = withContext(Dispatchers.IO) { request() }
                _state.update { it.copy(illustrationSettings = updated, illustrationFailure = false) }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                _state.update { it.copy(illustrationFailure = true) }
            }
        }
    }

    fun deleteIllustration(id: String) {
        scope.launch {
            try {
                _state.update { it.copy(failedIllustrationDelete = null) }
                withContext(Dispatchers.IO) { api.deleteLifeIllustration(connection, credential, id) }
                _state.update { current ->
                    current.copy(illustrations = current.illustrations.filterNot { it.id == id })
                }
                persistCache()
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                _state.update { it.copy(failedIllustrationDelete = id) }
            }
        }
    }

    fun clearLearnedPreferenceError() {
        _state.update { it.copy(learnedPreferencesActionError = null) }
    }

    fun enterLearnedPreferencesPane() {
        learnedPreferencesPaneEpoch += 1
        learnedPreferencesPaneOpen = true
    }

    fun exitLearnedPreferencesPane() {
        learnedPreferencesPaneOpen = false
        learnedPreferencesPaneEpoch += 1
        _state.update { current ->
            if (current.locallyRevokedPreferenceIDs.isEmpty() &&
                current.learnedPreferences.items.none { it.status == "revoked" } &&
                current.learnedPreferencesActionError == null
            ) {
                current
            } else {
                val nextItems = current.learnedPreferences.items.filterNot {
                    it.id in current.locallyRevokedPreferenceIDs || it.status == "revoked"
                }
                val nextCounts = LearnedPreferencesCounts(
                    pending = current.learnedPreferences.pendingProposals.size,
                    active = nextItems.count { it.status == "active" },
                    observing = nextItems.count { it.status == "observing" },
                )
                current.copy(
                    learnedPreferences = current.learnedPreferences.copy(items = nextItems, counts = nextCounts),
                    locallyRevokedPreferenceIDs = emptySet(),
                    learnedPreferencesActionError = null,
                )
            }
        }
    }

    private fun extractPreferenceActionError(error: Exception): String =
        (error as? AgentHttpException)?.errorMessage.orEmpty()

    fun decideLearnedPreferenceProposal(proposalID: String, action: String) {
        if (proposalID.isBlank() || action !in setOf("approve", "reject")) return
        if (proposalID in _state.value.busyPreferenceIDs) return
        _state.update {
            it.copy(
                busyPreferenceIDs = it.busyPreferenceIDs + proposalID,
                learnedPreferencesActionError = null,
            )
        }
        val operationID = UUID.randomUUID().toString().lowercase()
        scope.launch {
            try {
                val result = withContext(Dispatchers.IO) {
                    api.decideLearnedPreferenceProposal(connection, credential, proposalID, action, operationID)
                }
                _state.update { current ->
                    val nextProposals = current.learnedPreferences.pendingProposals.filterNot { it.id == proposalID }
                    val nextItems = buildList {
                        result.item?.let { add(it) }
                        current.learnedPreferences.items
                            .filterNot { it.id == result.item?.id }
                            .forEach { add(it) }
                    }
                    val nextRevoked = result.item?.let { current.locallyRevokedPreferenceIDs - it.id }
                        ?: current.locallyRevokedPreferenceIDs
                    val nextCounts = LearnedPreferencesCounts(
                        pending = nextProposals.size,
                        active = nextItems.count { it.id !in nextRevoked && it.status == "active" },
                        observing = nextItems.count { it.id !in nextRevoked && it.status == "observing" },
                    )
                    current.copy(
                        learnedPreferences = LearnedPreferencesResponse(nextProposals, nextItems, nextCounts),
                        locallyRevokedPreferenceIDs = nextRevoked,
                        learnedPreferencesActionError = null,
                    )
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                val msg = extractPreferenceActionError(error)
                _state.update { it.copy(learnedPreferencesActionError = msg) }
            } finally {
                _state.update { it.copy(busyPreferenceIDs = it.busyPreferenceIDs - proposalID) }
            }
        }
    }

    suspend fun loadIllustrationImage(sha256: String): ByteArray? {
        if (sha256.length != 64) return null
        return try {
            imageLocks[Math.floorMod(sha256.hashCode(), imageLocks.size)].withLock {
                synchronized(illustrationImages) { illustrationImages[sha256] }?.let { return@withLock it }
                val bytes = withContext(Dispatchers.IO) {
                    api.downloadLifeIllustrationAsset(connection, credential, sha256)
                }
                synchronized(illustrationImages) {
                    illustrationImages[sha256] = bytes
                    imageBytes += bytes.size
                    while (imageBytes > 16L * 1024 * 1024 || illustrationImages.size > 48) {
                        val oldest = illustrationImages.entries.first()
                        imageBytes -= oldest.value.size
                        illustrationImages.remove(oldest.key)
                    }
                }
                bytes
            }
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

    private var pendingSpeakerRefresh: String? = null

    fun editLearnedPreference(ruleID: String, ruleText: String, onDone: (Boolean) -> Unit = {}) {
        val trimmed = ruleText.trim()
        if (ruleID.isBlank() || trimmed.isEmpty() || trimmed.length > 400) {
            onDone(false)
            return
        }
        if (ruleID in _state.value.busyPreferenceIDs) {
            onDone(false)
            return
        }
        _state.update {
            it.copy(
                busyPreferenceIDs = it.busyPreferenceIDs + ruleID,
                learnedPreferencesActionError = null,
            )
        }
        val operationID = UUID.randomUUID().toString().lowercase()
        scope.launch {
            var succeeded = false
            try {
                val result = withContext(Dispatchers.IO) {
                    api.editLearnedPreference(connection, credential, ruleID, trimmed, operationID)
                }
                _state.update { current ->
                    val nextItems = current.learnedPreferences.items.map { item ->
                        if (item.id == ruleID) {
                            result.item ?: item.copy(ruleText = trimmed, userEdited = true)
                        } else {
                            item
                        }
                    }
                    current.copy(
                        learnedPreferences = current.learnedPreferences.copy(items = nextItems),
                        learnedPreferencesActionError = null,
                    )
                }
                succeeded = true
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                succeeded = false
                val msg = extractPreferenceActionError(error)
                _state.update { it.copy(learnedPreferencesActionError = msg) }
            } finally {
                _state.update { it.copy(busyPreferenceIDs = it.busyPreferenceIDs - ruleID) }
                onDone(succeeded)
            }
        }
    }

    fun revokeLearnedPreference(ruleID: String, restore: Boolean) {
        if (ruleID.isBlank() || ruleID in _state.value.busyPreferenceIDs) return
        val paneEpochAtStart = learnedPreferencesPaneEpoch
        _state.update {
            it.copy(
                busyPreferenceIDs = it.busyPreferenceIDs + ruleID,
                learnedPreferencesActionError = null,
            )
        }
        val operationID = UUID.randomUUID().toString().lowercase()
        scope.launch {
            try {
                val result = withContext(Dispatchers.IO) {
                    api.revokeLearnedPreference(connection, credential, ruleID, restore, operationID)
                }
                _state.update { current ->
                    val stayInPane = learnedPreferencesPaneOpen && learnedPreferencesPaneEpoch == paneEpochAtStart
                    val nextRevoked = when {
                        restore -> current.locallyRevokedPreferenceIDs - ruleID
                        stayInPane -> current.locallyRevokedPreferenceIDs + ruleID
                        else -> current.locallyRevokedPreferenceIDs - ruleID
                    }
                    val mapped = current.learnedPreferences.items.map { item ->
                        if (item.id == ruleID) result.item ?: item else item
                    }
                    val nextItems = if (!restore && !stayInPane) {
                        mapped.filterNot { it.id == ruleID || it.status == "revoked" }
                    } else {
                        mapped
                    }
                    val nextCounts = LearnedPreferencesCounts(
                        pending = current.learnedPreferences.pendingProposals.size,
                        active = nextItems.count { it.id !in nextRevoked && it.status == "active" },
                        observing = nextItems.count { it.id !in nextRevoked && it.status == "observing" },
                    )
                    current.copy(
                        learnedPreferences = current.learnedPreferences.copy(items = nextItems, counts = nextCounts),
                        locallyRevokedPreferenceIDs = nextRevoked,
                        learnedPreferencesActionError = null,
                    )
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                val msg = extractPreferenceActionError(error)
                _state.update { it.copy(learnedPreferencesActionError = msg) }
            } finally {
                _state.update { it.copy(busyPreferenceIDs = it.busyPreferenceIDs - ruleID) }
            }
        }
    }

    fun loadSources() {
        sourcesJob?.cancel()
        sourcesJob = scope.launch {
            restoreJob?.join()
            hydrateJob?.join()
            _state.update { it.copy(sourcesLoading = it.sources.isEmpty(), sourcesFailure = null) }
            try {
                val items = fetchSources()
                hasLiveSources = true
                _state.update {
                    it.copy(sources = items, sourcesFailure = null)
                }
                persistSourcesDiskCache(items)
                _state.update {
                    it.copy(sourcesLoading = false)
                }
                val detail = _state.value.detail
                if (detail != null && detail.source.id == pendingSpeakerRefresh) {
                    val fresh = items.firstOrNull { it.id == detail.source.id }
                    if (fresh == null) closeDetail() else {
                        val window = fresh.windows.firstOrNull { it.id == detail.window?.id }
                            ?: fresh.windows.firstOrNull { (detail.window?.offset ?: -1) in it.offset until it.end }
                        openSource(fresh, window)
                    }
                } else if (detail != null) {
                    val fresh = items.firstOrNull { it.id == detail.source.id }
                    if (fresh != null && fresh.revision == detail.source.revision) {
                        val window = detail.window?.id?.let { wid -> fresh.windows.firstOrNull { it.id == wid } } ?: detail.window
                        _state.update { cur ->
                            cur.copy(detail = cur.detail?.copy(source = fresh, window = window))
                        }
                    }
                }
                pendingSpeakerRefresh = null
                persistCache()
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update {
                    val refreshing = pendingSpeakerRefresh != null && pendingSpeakerRefresh == it.detail?.source?.id
                    it.copy(
                        sourcesLoading = false, sourcesFailure = ContextFailure.Load,
                        detailLoading = !refreshing && it.detailLoading,
                        detailFailure = if (refreshing) ContextFailure.Load else it.detailFailure,
                    )
                }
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
        if (!detail.complete || detail.window == null || !detail.window.summary.isNullOrBlank()) return
        scope.launch {
            try {
                val text = withContext(Dispatchers.IO) {
                    val input = detail.summaryInput()
                    api.lookupRecordingSummaries(
                        connection, credential, input.library, mapOf(input.fingerprint to input.fingerprint),
                    )[input.fingerprint]?.text
                }
                _state.update {
                    if (it.detail != null && it.detail.summaryKey != detail.summaryKey) it
                    else it.copy(
                        summaryLookupFailed = false,
                        windowSummaries = if (text.isNullOrBlank()) it.windowSummaries else it.windowSummaries + (detail.summaryKey to text),
                    )
                }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                _state.update { if (it.detail?.summaryKey == detail.summaryKey) it.copy(summaryLookupFailed = true) else it }
            }
        }
    }

    suspend fun requestWindowSummary(detail: TranscriptDetail): Result<String> {
        return try {
            var receipt = withContext(Dispatchers.IO) {
                val input = detail.summaryInput()
                api.requestRecordingSummary(
                    connection = connection,
                    credential = credential,
                    libraryID = input.library,
                    windowID = input.window,
                    revision = input.fingerprint,
                    text = input.text,
                    userRequested = true,
                    sessionID = input.sessionID,
                    firstSpanID = input.firstSpanID,
                    windowEndAt = input.windowEndAt,
                )
            }
            for (attempt in 1..15) {
                if (!receipt.text.isNullOrBlank() || receipt.state !in setOf("pending", "running") || receipt.retryAt != null) break
                delay(2_000L)
                receipt = withContext(Dispatchers.IO) { api.recordingSummary(connection, credential, receipt.id) }
            }
            if (receipt.state == "needs_review" || receipt.state == "superseded") {
                throw IOException("Summary unavailable")
            }
            val finalText = receipt.text?.takeIf { it.isNotBlank() }
            if (finalText != null) {
                _state.update { it.copy(windowSummaries = it.windowSummaries + (detail.summaryKey to finalText)) }
                loadSources()
            } else if (receipt.state !in setOf("pending", "running")) {
                throw IOException("Missing summary")
            }
            Result.success(finalText ?: receipt.state)
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            Result.failure(error)
        }
    }

    fun loadVoiceprintProfiles() {
        scope.launch {
            try {
                val profiles = withContext(Dispatchers.IO) {
                    api.voiceprintProfiles(connection, credential, compact = true)
                }
                _state.update { it.copy(voiceprintProfiles = profiles) }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                // Profile suggestions are optional; manual attribution remains available.
                _state.update { it.copy(voiceprintProfiles = emptyList()) }
            }
        }
    }

    suspend fun bindTranscriptSpeaker(request: VoiceprintBindRequest): Result<VoiceprintBindResponse> = try {
        val res = withContext(Dispatchers.IO) { api.bindTranscriptSpeaker(connection, credential, request) }
        loadVoiceprintProfiles()
        refreshSpeakerSource(request.sourceID)
        Result.success(res)
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        Result.failure(error)
    }

    private fun refreshSpeakerSource(sourceID: String) {
        evictSourceCache(sourceID)
        if (_state.value.detail?.source?.id == sourceID) {
            detailJob?.cancel()
            _state.update { it.copy(detailLoading = true) }
        }
        pendingSpeakerRefresh = sourceID
        loadSources()
    }

    suspend fun rejectTranscriptSpeaker(request: VoiceprintRejectRequest): Result<VoiceprintRejectResponse> = try {
        val res = withContext(Dispatchers.IO) { api.rejectSpeakerMatch(connection, credential, request) }
        refreshSpeakerSource(request.sourceID)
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
        localStart = java.time.LocalDate.parse(dayISO).atStartOfDay(),
        localEndExclusive = java.time.LocalDate.parse(dayISO).plusDays(1).atStartOfDay(),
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
        localStart: LocalDateTime? = null,
        localEndExclusive: LocalDateTime? = null,
    ): String = withContext(Dispatchers.Default) {
        fun localTime(seconds: Double, offset: Int?): LocalDateTime {
            val zone = offset?.takeIf { it in -64_800..64_800 }?.let(ZoneOffset::ofTotalSeconds) ?: ZoneId.systemDefault()
            return Instant.ofEpochSecond(kotlin.math.floor(seconds).toLong()).atZone(zone).toLocalDateTime()
        }
        fun inRange(seconds: Double, offset: Int?): Boolean {
            val local = localTime(seconds, offset)
            return (localStart == null || local >= localStart) && (localEndExclusive == null || local < localEndExclusive) &&
                (startEpochSec == null || seconds >= startEpochSec) && (endEpochSec == null || seconds <= endEpochSec)
        }
        val dateTimeFmt = java.time.format.DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm:ss")
        val timeFmt = java.time.format.DateTimeFormatter.ofPattern("HH:mm:ss")
        val zone = java.time.ZoneId.systemDefault()
        val multiDay = localStart?.toLocalDate() != localEndExclusive?.minusSeconds(1)?.toLocalDate() ||
            startEpochSec != null && endEpochSec != null &&
            java.time.Instant.ofEpochSecond(startEpochSec.toLong()).atZone(zone).toLocalDate() !=
            java.time.Instant.ofEpochSecond(endEpochSec.toLong()).atZone(zone).toLocalDate()
        val activeFmt = if (multiDay) dateTimeFmt else timeFmt
        val sb = StringBuilder()
        sb.append("# MoMo Agent · ").append(titleLabel).append("\n\n")
        val headerLength = sb.length
        val candidateSources = sources.distinctBy { it.id }
            .filter { source ->
                if (localStart != null && localEndExclusive != null) {
                    return@filter source.windows.isEmpty() || source.windows.any { window ->
                        val start = window.recordedAt ?: return@any true
                        val end = window.endAt ?: return@any true
                        window.timezoneOffset == null || (localTime(start, window.timezoneOffset) < localEndExclusive &&
                            localTime(end, window.timezoneOffset) >= localStart)
                    }
                }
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
            val detail = loadFullSource(source)
            var position = 0
            var windowIndex = 0
            val lines = detail.spans.ifEmpty {
                listOf(ContextSpan(id = source.id, recordedAt = source.recordedAt, text = detail.text))
            }
            var wroteHeader = false
            for (span in lines) {
                while (windowIndex < source.windows.size && position >= source.windows[windowIndex].end) windowIndex++
                val window = source.windows.getOrNull(windowIndex)?.takeIf { position >= it.offset }
                position += span.text.codePointCount(0, span.text.length) + 1
                if (!span.text.hasTranscriptContent()) continue
                val seconds = span.recordedAt ?: window?.recordedAt ?: source.recordedAt
                val offset = span.timezoneOffset ?: window?.timezoneOffset
                if (seconds != null && !inRange(seconds, offset)) continue
                if (seconds == null && (localStart != null || startEpochSec != null)) continue
                val ts = seconds?.let { localTime(it, offset).format(activeFmt) }.orEmpty()
                if (!wroteHeader) {
                    sb.append("## ").append(ts.ifBlank { source.id }).append("\n\n")
                    wroteHeader = true
                }
                val speaker = span.speaker?.takeIf { it.isNotBlank() }
                    ?: if (span.isOwner == true) meLabel else null
                sb.append("- ")
                if (ts.isNotEmpty()) sb.append("`").append(ts).append("` ")
                if (!speaker.isNullOrBlank()) sb.append("**").append(speaker).append("**: ")
                sb.append(span.text.trim()).append("\n")
            }
            if (wroteHeader) sb.append("\n")
        }
        check(sb.length > headerLength) { "No transcript in selected range" }
        sb.toString()
    }

    private fun restoreCache() {
        val file = cacheFile ?: return
        if (!file.exists()) return
        runCatching {
            val cached = json.decodeFromString<ContextDiskCache>(file.readText())
            if ((cached.instanceID.isNotEmpty() && cached.instanceID != connection.instanceID) ||
                (cached.workspaceID.isNotEmpty() && cached.workspaceID != connection.workspaceID)
            ) {
                return
            }
            _state.update { current ->
                val hydrateSources = cacheDir == null && !hasLiveSources && current.sources.isEmpty() && cached.sources.isNotEmpty()
                val nextSources = if (hydrateSources) cached.sources else current.sources
                val nextMemories = if (current.memories.isEmpty()) cached.memories else current.memories
                val nextIllustrations = if (current.illustrations.isEmpty()) cached.illustrations else current.illustrations
                current.copy(
                    memories = nextMemories,
                    memoriesRevision = if (current.memories.isEmpty()) cached.memoriesRevision else current.memoriesRevision,
                    sources = nextSources,
                    illustrations = nextIllustrations,
                    memoriesLoading = nextMemories.isEmpty() && current.memoriesLoading,
                    sourcesLoading = nextSources.isEmpty() && current.sourcesLoading,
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
                    val text = json.encodeToString(
                        ContextDiskCache(
                            instanceID = connection.instanceID,
                            workspaceID = connection.workspaceID,
                            memoriesRevision = current.memoriesRevision,
                            memories = current.memories,
                            sources = current.sources,
                            illustrations = current.illustrations,
                        ),
                    )
                    tmp.writeText(text)
                    if (!tmp.renameTo(file)) {
                        file.writeText(text)
                        tmp.delete()
                    }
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
                            sinceRevision = cachedRevision,
                            limit = 200,
                        )
                    }
                    if (revision == null) {
                        revision = page.revision
                        if (cachedRevision != null && page.baseRevision == cachedRevision) {
                            isDelta = true
                        }
                    }
                    if (isDelta) page.removedIDs?.let(removed::addAll)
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
                return RecordingLinkResult.Failed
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
                            return RecordingLinkResult.Failed
                        } ?: return RecordingLinkResult.Missing
                        if (source.revision == current.revision) return RecordingLinkResult.Changed
                        refreshed = true
                        continue
                    }
                    else -> return RecordingLinkResult.Failed
                }
            } catch (error: Exception) {
                if (error !is TranscriptChanged) {
                    return RecordingLinkResult.Failed
                }
                evictSourceCache(current.id)
                if (refreshed) return RecordingLinkResult.Changed
                source = try {
                    refreshSourcesAndFind(link.sessionID)
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    return RecordingLinkResult.Failed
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
        hasLiveSources = true
        _state.update { it.copy(sources = items, sourcesFailure = null) }
        persistSourcesDiskCache(items)
        _state.update { it.copy(sourcesLoading = false) }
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
            MemoryLinkResult.Failed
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
        _state.update { it.copy(summaryLookupFailed = false) }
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
        if (current.source.id == pendingSpeakerRefresh) return loadSources()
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
                    _state.update { it.copy(searchLoading = false, searchFailure = ContextFailure.Load) }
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
                    throw TranscriptChanged()
                }
                text += page.text
                page.spans.forEach { spans.putIfAbsent(it.id, it) }
                val next = page.nextOffset
                if (next == null && page.truncated) throw IOException("Missing transcript cursor")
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
                if (next == null) break
                if (next <= offset) throw IOException("Invalid transcript cursor")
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
                _state.update { it.copy(detailLoading = false, detailFailure = ContextFailure.Load) }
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
                throw TranscriptChanged()
            }
            text += page.text
            page.spans.forEach { spans.putIfAbsent(it.id, it) }
            val next = page.nextOffset
            if (next == null && page.truncated) throw IOException("Missing transcript cursor")
            if (next == null) break
            if (next <= offset) throw IOException("Invalid transcript cursor")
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
