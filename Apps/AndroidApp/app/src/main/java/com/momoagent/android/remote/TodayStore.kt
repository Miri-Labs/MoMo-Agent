package com.momoagent.android.remote

import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.InterestReadingItem
import com.momoagent.android.data.TodayEdition
import com.momoagent.android.data.TodayEditionSummary
import com.momoagent.android.data.TodayTodoItem
import java.io.File
import java.time.LocalDate
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

data class TodayPulseItem(
    val lead: String,
    val body: String,
)

data class ParsedTodayBriefing(
    val rhythmLead: String? = null,
    val pulseItems: List<TodayPulseItem> = emptyList(),
    val extraNarrative: String? = null,
)

data class TodayState(
    val selectedDay: String = "",
    val todayDay: String = "",
    val edition: TodayEdition? = null,
    val editionsByDay: Map<String, TodayEdition> = emptyMap(),
    val availableDays: List<String> = emptyList(),
    val summaries: List<TodayEditionSummary> = emptyList(),
    val pendingOutboxCount: Int = 0,
    val loading: Boolean = false,
    val regenerating: Boolean = false,
    val refreshingTodos: Boolean = false,
    val refreshingReading: Boolean = false,
    val failed: Boolean = false,
) {
    val pagerDays: List<String>
        get() = (availableDays + todayDay + selectedDay).filter { it.isNotBlank() }
            .distinct().sortedDescending().ifEmpty { listOf(LocalDate.now().toString()) }

    val isToday: Boolean
        get() = selectedDay.isEmpty() || todayDay.isEmpty() || selectedDay == todayDay

    val hasDeferredSync: Boolean
        get() = pendingOutboxCount > 0
}

@Serializable
data class TodayOutboxOp(
    val id: String = UUID.randomUUID().toString().lowercase(),
    val kind: String = "", // Missing kinds in older or damaged cache entries are rejected during replay.
    val day: String? = null,
    val itemID: String? = null,
    val completed: Boolean? = null,
    val category: String? = null,
    val title: String? = null,
    val detail: String? = null,
    val url: String? = null,
    val topicSlug: String? = null,
)

@Serializable
private data class TodayDiskCache(
    val todayDay: String = "",
    val editions: Map<String, TodayEdition> = emptyMap(),
    val outbox: List<TodayOutboxOp> = emptyList(),
)

/**
 * Offline-first single-RTT Today magazine store mirroring `InterestReadingStore.swift`:
 * - Single-RTT `/momo/v1/briefing/edition` with disk persistence & adjacent-day prefetch (`X-MoMo-Prefetch: 1`).
 * - Persistent FIFO outbox for todos & reading feedback: mutations survive offline restarts
 *   and replay automatically when the Mac link recovers.
 */
class TodayStore(
    private val api: AgentApi,
    private val scope: CoroutineScope,
    private val connectionProvider: () -> AgentConnection,
    private val credential: String,
    private val cacheFile: File? = null,
) {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }
    private val _state = MutableStateFlow(TodayState())
    val state: StateFlow<TodayState> = _state

    private val editionsMap = LinkedHashMap<String, TodayEdition>()
    private val outboxQueue = mutableListOf<TodayOutboxOp>()
    private val outboxMutex = Mutex()
    private val persistMutex = Mutex()
    private val readingImages = ConcurrentHashMap<String, ByteArray>()
    private val inFlight = mutableMapOf<String?, Deferred<Result<TodayEdition>>>()
    private var loadJob: Job? = null
    private var prefetchJob: Job? = null
    private var lastDefaultLoadMs = 0L
    private var lastDefaultDate: LocalDate? = null
    private val restoreJob: Job?

    init {
        restoreJob = if (cacheFile != null) {
            scope.launch(Dispatchers.IO) { restoreCache() }
        } else {
            null
        }
    }

    fun editionFor(day: String): TodayEdition? =
        synchronized(editionsMap) { editionsMap[day] } ?: _state.value.editionsByDay[day]

    fun refresh(day: String? = null, force: Boolean = false) {
        val targetDay = day?.takeIf { it.isNotBlank() }
        loadJob?.cancel()
        prefetchJob?.cancel()
        flushOutboxAsync()
        loadJob = scope.launch {
            restoreJob?.join()
            // Only the Mac knows the logical day boundary. Never pin a default request to disk's day.
            val key = targetDay ?: state.value.todayDay
            val cached = editionFor(key)
            val fresh = targetDay != null || (lastDefaultDate == LocalDate.now() &&
                System.currentTimeMillis() - lastDefaultLoadMs in 0L until 30_000L)
            if (!force && cached != null && fresh) {
                _state.update {
                    it.copy(selectedDay = key, edition = cached, loading = false, failed = false)
                }
                prefetchAdjacentDays(key)
                return@launch
            }
            _state.update {
                it.copy(selectedDay = key, edition = cached, loading = cached == null, failed = false)
            }
            try {
                val loaded = fetchEdition(targetDay, prefetch = false, force = force)
                if (targetDay == null) {
                    lastDefaultLoadMs = System.currentTimeMillis()
                    lastDefaultDate = LocalDate.now()
                }
                applyEdition(loaded, isDefaultDay = targetDay == null)
                prefetchAdjacentDays(loaded.day)
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                _state.update { it.copy(loading = false, failed = true) }
            }
        }
    }

    fun selectDay(day: String) {
        if (day.isBlank()) return
        refresh(day = day)
    }

    fun returnToToday() {
        refresh(force = true)
    }

    fun flushOutboxAsync() {
        scope.launch { flushOutbox() }
    }

    suspend fun flushOutbox() = outboxMutex.withLock {
        restoreJob?.join()
        val conn = connectionProvider()
        while (true) {
            if (synchronized(outboxQueue) { outboxQueue.isEmpty() }) break
            if (!writeCache()) break
            val op = synchronized(outboxQueue) { outboxQueue.firstOrNull() } ?: break
            val created = try {
                withContext(Dispatchers.IO) { executeOutboxOp(conn, op) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: AgentHttpException) {
                if (error.status !in 400..499 || error.status in setOf(401, 408, 425, 429)) break
                if (error.status != 404) {
                    _state.update { it.copy(failed = true) }
                }
                null
            } catch (_: Exception) {
                break
            }
            // Commit the acknowledgement and dependent IDs before sending the next operation.
            val committed = withContext(kotlinx.coroutines.NonCancellable) {
                synchronized(outboxQueue) {
                    val idx = outboxQueue.indexOfFirst { it.id == op.id }
                    if (idx >= 0) outboxQueue.removeAt(idx)
                    if (created != null && !op.itemID.isNullOrBlank()) {
                        for (i in outboxQueue.indices) {
                            if (outboxQueue[i].itemID == op.itemID) {
                                outboxQueue[i] = outboxQueue[i].copy(itemID = created.id)
                            }
                        }
                        reconcileAddedTodoID(op.day, op.itemID, created)
                    }
                }
                writeCache().also { syncOutboxCount() }
            }
            if (!committed) break
        }
    }

    private fun executeOutboxOp(conn: AgentConnection, op: TodayOutboxOp): TodayTodoItem? {
        val itemID = op.itemID.orEmpty()
        if (op.kind.isBlank() || op.id.isBlank() || op.id.any { it !in '!'..'~' } ||
            (op.kind != "add" && itemID.isBlank()) ||
            (op.kind == "toggle" && op.completed == null) ||
            (op.kind == "add" && op.title.isNullOrBlank())
        ) {
            _state.update { it.copy(failed = true) }
            return null
        }
        when (op.kind) {
            "toggle" -> api.toggleTodayTodo(conn, credential, op.day, itemID, op.completed == true)
            "delegate" -> try {
                api.delegateTodayTodo(conn, credential, op.day, itemID)
            } catch (http: AgentHttpException) {
                if (http.status == 404) api.confirmTodayTodo(conn, credential, op.day, itemID) else throw http
            }
            "renew" -> try {
                api.renewTodayTodo(conn, credential, op.day, itemID)
            } catch (http: AgentHttpException) {
                if (http.status == 404) api.confirmTodayTodo(conn, credential, op.day, itemID) else throw http
            }
            "dismiss" -> api.dismissTodayTodo(conn, credential, op.day, itemID)
            "add" -> return api.addTodayTodo(conn, credential, op.day, op.category ?: "work", op.title.orEmpty(), op.detail, operationID = op.id).item
            "reading_opened", "reading_dismissed", "reading_saved" -> {
                val action = when (op.kind) {
                    "reading_opened" -> "opened"
                    "reading_saved" -> "saved"
                    else -> "dismissed"
                }
                api.sendInterestReadingFeedback(
                    conn,
                    credential,
                    op.day,
                    InterestReadingItem(
                        id = op.itemID.orEmpty(),
                        title = op.title.orEmpty(),
                        url = op.url.orEmpty(),
                        topicSlug = op.topicSlug.orEmpty(),
                    ),
                    action,
                )
            }
        }
        return null
    }

    private fun reconcileAddedTodoID(day: String?, localID: String, serverItem: TodayTodoItem) {
        updateEditionForDay(day) { ed ->
            val replaced = ed.todos.map { existing ->
                if (existing.id == localID) {
                    serverItem.copy(completed = existing.completed)
                } else {
                    existing
                }
            }
            ed.copy(todos = replaced.distinctBy { it.id })
        }
    }

    private fun enqueueOutbox(op: TodayOutboxOp) {
        synchronized(outboxQueue) {
            outboxQueue += op
        }
        syncOutboxCount()
        persistCache()
        scope.launch { flushOutbox() }
    }

    private fun syncOutboxCount() {
        synchronized(outboxQueue) {
            _state.update { it.copy(pendingOutboxCount = outboxQueue.size) }
        }
    }

    // The store owns each fetch: switching pages cancels a waiter, not the shared request.
    private suspend fun fetchEdition(day: String?, prefetch: Boolean, force: Boolean = false): TodayEdition {
        val request = synchronized(inFlight) {
            // A prefetch may have finished between the initial cache lookup and joining its task.
            if (!force && day != null) editionFor(day)?.let { return it }
            inFlight[day] ?: scope.async(Dispatchers.IO, start = CoroutineStart.LAZY) {
                try {
                    val loaded = api.todayEdition(connectionProvider(), credential, day, prefetch = prefetch)
                    if (prefetch) {
                        val edition = applyPendingOutboxOverlay(loaded)
                        synchronized(editionsMap) {
                            editionsMap[edition.day] = edition
                            _state.update { it.copy(editionsByDay = HashMap(editionsMap)) }
                        }
                        persistCache()
                    }
                    Result.success(loaded)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    Result.failure(failure)
                }
            }.also { task ->
                inFlight[day] = task
                task.invokeOnCompletion { synchronized(inFlight) { inFlight.remove(day, task) } }
            }
        }
        return request.await().getOrThrow()
    }

    private fun prefetchAdjacentDays(activeDay: String) {
        prefetchJob = scope.launch {
            delay(250)
            val days = state.value.pagerDays
            val idx = days.indexOf(activeDay)
            if (idx < 0) return@launch
            for (day in listOfNotNull(days.getOrNull(idx - 1), days.getOrNull(idx + 1))) {
                if (editionFor(day) != null) continue
                launch {
                    try {
                        fetchEdition(day, prefetch = true)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        // Optional neighbors are retried on explicit selection.
                    }
                }
            }
        }
    }

    fun regenerateTodayBriefing() {
        if (_state.value.regenerating) return
        scope.launch {
            _state.update { it.copy(regenerating = true, failed = false) }
            try {
                withContext(Dispatchers.IO) {
                    api.regenerateBriefing(connectionProvider(), credential, silent = true)
                }
                val current = state.value
                refresh(day = current.selectedDay.takeUnless { current.isToday }, force = true)
                _state.update { it.copy(regenerating = false) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update {
                    it.copy(
                        regenerating = false,
                        failed = true,
                    )
                }
            }
        }
    }

    fun refreshTodos() {
        if (_state.value.refreshingTodos) return
        val day = _state.value.selectedDay.ifBlank { null }
        scope.launch {
            _state.update { it.copy(refreshingTodos = true, failed = false) }
            try {
                val response = withContext(Dispatchers.IO) {
                    api.refreshTodayTodos(connectionProvider(), credential, day = day, wait = false)
                }
                updateEditionForDay(day) { ed ->
                    ed.copy(todos = response.todos, todosGenerating = response.todosGenerating)
                }
                _state.update { it.copy(refreshingTodos = false) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(refreshingTodos = false, failed = true) }
            }
        }
    }

    fun refreshReading() {
        if (_state.value.refreshingReading) return
        val day = _state.value.selectedDay.ifBlank { null }
        scope.launch {
            _state.update { it.copy(refreshingReading = true, failed = false) }
            try {
                val response = withContext(Dispatchers.IO) {
                    api.refreshInterestReading(connectionProvider(), credential, day = day, wait = false)
                }
                updateEditionForDay(day) { ed ->
                    ed.copy(
                        reading = ed.reading.copy(
                            day = response.day.ifBlank { ed.reading.day },
                            status = response.status,
                            generatedAt = response.generatedAt,
                            items = response.items,
                            generating = response.generating,
                        ),
                    )
                }
                _state.update { it.copy(refreshingReading = false) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _state.update { it.copy(refreshingReading = false, failed = true) }
            }
        }
    }

    fun toggleTodo(item: TodayTodoItem) {
        val targetCompleted = !item.completed
        val day = _state.value.selectedDay.ifBlank { item.day.ifBlank { null } }
        updateEditionForDay(day) { ed ->
            ed.copy(
                todos = ed.todos.map {
                    if (it.id == item.id) {
                        it.copy(
                            completed = targetCompleted,
                            status = if (targetCompleted) "confirmed" else it.status,
                            completionHint = if (targetCompleted) "" else it.completionHint,
                        )
                    } else {
                        it
                    }
                },
            )
        }
        enqueueOutbox(TodayOutboxOp(kind = "toggle", day = day, itemID = item.id, completed = targetCompleted))
    }

    fun delegateTodo(item: TodayTodoItem) {
        val day = _state.value.selectedDay.ifBlank { item.day.ifBlank { null } }
        updateEditionForDay(day) { ed ->
            ed.copy(todos = ed.todos.map { if (it.id == item.id) it.copy(status = "confirmed") else it })
        }
        enqueueOutbox(TodayOutboxOp(kind = "delegate", day = day, itemID = item.id))
    }

    fun dismissTodo(item: TodayTodoItem) {
        val day = _state.value.selectedDay.ifBlank { item.day.ifBlank { null } }
        updateEditionForDay(day) { ed ->
            ed.copy(todos = ed.todos.filterNot { it.id == item.id })
        }
        enqueueOutbox(TodayOutboxOp(kind = "dismiss", day = day, itemID = item.id))
    }

    fun addTodo(category: String, title: String, detail: String? = null) {
        val trimmed = title.trim().take(120)
        if (trimmed.isEmpty()) return
        val cleanDetail = detail?.trim()?.takeIf { it.isNotEmpty() }?.take(180)
        val day = _state.value.selectedDay.ifBlank { LocalDate.now().toString() }
        val localItem = TodayTodoItem(
            id = "tdm_local_${UUID.randomUUID().toString().replace("-", "").take(12)}",
            day = day,
            category = category,
            title = trimmed,
            detail = cleanDetail.orEmpty(),
            status = "confirmed",
            origin = "manual",
            originDay = day,
        )
        updateEditionForDay(day) { ed -> ed.copy(todos = ed.todos + localItem) }
        enqueueOutbox(
            TodayOutboxOp(
                kind = "add",
                day = day,
                itemID = localItem.id,
                category = category,
                title = trimmed,
                detail = cleanDetail,
            ),
        )
    }

    fun markReadingOpened(item: InterestReadingItem) {
        val day = _state.value.selectedDay.ifBlank { item.day.ifBlank { null } }
        updateEditionForDay(day) { ed ->
            ed.copy(
                reading = ed.reading.copy(
                    items = ed.reading.items.map { if (it.id == item.id) it.copy(opened = true) else it },
                ),
            )
        }
        enqueueOutbox(
            TodayOutboxOp(
                kind = "reading_opened",
                day = day,
                itemID = item.id,
                title = item.title,
                url = item.url,
                topicSlug = item.topicSlug,
            ),
        )
    }

    fun toggleReadingSaved(item: InterestReadingItem) {
        val day = _state.value.selectedDay.ifBlank { item.day.ifBlank { null } }
        if (item.saved) {
            val removedPending = synchronized(outboxQueue) {
                outboxQueue.removeAll { it.kind == "reading_saved" && it.itemID == item.id && (it.day == null || it.day == day) }
            }
            if (!removedPending) return
            syncOutboxCount()
            updateEditionForDay(day) { ed ->
                ed.copy(
                    reading = ed.reading.copy(
                        items = ed.reading.items.map { if (it.id == item.id) it.copy(saved = false) else it },
                    ),
                )
            }
            return
        }
        updateEditionForDay(day) { ed ->
            ed.copy(
                reading = ed.reading.copy(
                    items = ed.reading.items.map { if (it.id == item.id) it.copy(saved = true) else it },
                ),
            )
        }
        enqueueOutbox(
            TodayOutboxOp(
                kind = "reading_saved",
                day = day,
                itemID = item.id,
                title = item.title,
                url = item.url,
                topicSlug = item.topicSlug,
            ),
        )
    }

    fun dismissReading(item: InterestReadingItem) {
        val day = _state.value.selectedDay.ifBlank { item.day.ifBlank { null } }
        updateEditionForDay(day) { ed ->
            ed.copy(reading = ed.reading.copy(items = ed.reading.items.filterNot { it.id == item.id }))
        }
        enqueueOutbox(
            TodayOutboxOp(
                kind = "reading_dismissed",
                day = day,
                itemID = item.id,
                title = item.title,
                url = item.url,
                topicSlug = item.topicSlug,
            ),
        )
    }

    suspend fun loadReadingImage(filename: String): ByteArray? {
        if (filename.isBlank()) return null
        readingImages[filename]?.let { return it }
        return try {
            val bytes = withContext(Dispatchers.IO) {
                api.downloadReadingImage(connectionProvider(), credential, filename)
            }
            if (readingImages.size > 48) {
                readingImages.keys.firstOrNull()?.let(readingImages::remove)
            }
            readingImages[filename] = bytes
            bytes
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            null
        }
    }

    private fun applyEdition(loaded: TodayEdition, isDefaultDay: Boolean) {
        val resolvedDay = loaded.day.ifBlank { _state.value.selectedDay }
        val overlaid = applyPendingOutboxOverlay(loaded)
        synchronized(editionsMap) {
            if (resolvedDay.isNotBlank()) {
                editionsMap[resolvedDay] = overlaid
                while (editionsMap.size > 14) {
                    val oldest = editionsMap.keys.firstOrNull() ?: break
                    editionsMap.remove(oldest)
                }
            }
        }
        val allCached = synchronized(editionsMap) { HashMap(editionsMap) }
        _state.update { current ->
            val nextToday = when {
                isDefaultDay && resolvedDay.isNotBlank() -> resolvedDay
                current.todayDay.isNotBlank() -> current.todayDay
                overlaid.availableDays.isNotEmpty() -> overlaid.availableDays.first()
                else -> resolvedDay
            }
            val days = overlaid.availableDays.ifEmpty {
                listOfNotNull(resolvedDay.takeIf { it.isNotBlank() })
            }
            current.copy(
                selectedDay = resolvedDay,
                todayDay = nextToday,
                edition = overlaid,
                editionsByDay = allCached,
                availableDays = days,
                summaries = overlaid.editionSummaries.ifEmpty { current.summaries },
                loading = false,
                failed = false,
            )
        }
        persistCache()
    }

    private fun applyPendingOutboxOverlay(edition: TodayEdition): TodayEdition {
        val pending = synchronized(outboxQueue) { outboxQueue.filter { it.day == null || it.day == edition.day } }
        if (pending.isEmpty()) return edition
        var result = edition
        for (op in pending) {
            result = when (op.kind) {
                "add" -> {
                    val localID = op.itemID.orEmpty()
                    if (localID.isNotBlank() && result.todos.none { it.id == localID }) {
                        result.copy(
                            todos = result.todos + TodayTodoItem(
                                id = localID,
                                day = op.day ?: result.day,
                                category = op.category ?: "work",
                                title = op.title.orEmpty(),
                                detail = op.detail.orEmpty(),
                                status = "confirmed",
                                origin = "manual",
                                originDay = op.day ?: result.day,
                            ),
                        )
                    } else {
                        result
                    }
                }
                "delegate" -> result.copy(
                    todos = result.todos.map {
                        if (it.id == op.itemID) it.copy(status = "confirmed") else it
                    },
                )
                "toggle" -> result.copy(
                    todos = result.todos.map {
                        if (it.id == op.itemID) it.copy(completed = op.completed == true) else it
                    },
                )
                "dismiss" -> result.copy(todos = result.todos.filterNot { it.id == op.itemID })
                "renew" -> result.copy(
                    todos = result.todos.map {
                        if (it.id == op.itemID) it.copy(carriedDays = 0, status = "confirmed") else it
                    },
                )
                "reading_opened" -> result.copy(
                    reading = result.reading.copy(
                        items = result.reading.items.map {
                            if (it.id == op.itemID) it.copy(opened = true) else it
                        },
                    ),
                )
                "reading_saved" -> result.copy(
                    reading = result.reading.copy(
                        items = result.reading.items.map {
                            if (it.id == op.itemID) it.copy(saved = true) else it
                        },
                    ),
                )
                "reading_dismissed" -> result.copy(
                    reading = result.reading.copy(
                        items = result.reading.items.filterNot { it.id == op.itemID },
                    ),
                )
                else -> result
            }
        }
        return result
    }

    private fun updateEditionForDay(day: String?, transform: (TodayEdition) -> TodayEdition) {
        _state.update { current ->
            val key = day?.takeIf { it.isNotBlank() } ?: current.selectedDay
            val base = synchronized(editionsMap) { editionsMap[key] } ?: current.edition ?: return@update current
            val updated = transform(base)
            if (updated.day.isNotBlank()) {
                synchronized(editionsMap) { editionsMap[updated.day] = updated }
            }
            current.copy(
                edition = if (current.selectedDay == updated.day || current.selectedDay.isEmpty()) updated else current.edition,
                editionsByDay = synchronized(editionsMap) { HashMap(editionsMap) },
            )
        }
        persistCache()
    }

    private fun restoreCache() {
        val file = cacheFile ?: return
        if (!file.exists()) return
        try {
            val cached = json.decodeFromString<TodayDiskCache>(file.readText())
            synchronized(outboxQueue) {
                // New edits can arrive while disk IO is pending. Older operations must replay first.
                outboxQueue.addAll(0, cached.outbox)
                val restored = cached.editions.mapValues { applyPendingOutboxOverlay(it.value) }
                synchronized(editionsMap) { editionsMap.putAll(restored) }
                val latest = restored[cached.todayDay] ?: restored.values.lastOrNull()
                _state.value = TodayState(
                    selectedDay = latest?.day.orEmpty(),
                    todayDay = cached.todayDay.ifBlank { latest?.day.orEmpty() },
                    edition = latest,
                    editionsByDay = restored,
                    availableDays = latest?.availableDays.orEmpty(),
                    summaries = latest?.editionSummaries.orEmpty(),
                    pendingOutboxCount = outboxQueue.size,
                )
            }
        } catch (_: Exception) {
            _state.update { it.copy(failed = true) }
        }
    }

    private fun persistCache() {
        if (cacheFile == null) return
        scope.launch(Dispatchers.IO) {
            restoreJob?.join()
            writeCache()
        }
    }

    private suspend fun writeCache(): Boolean {
        val file = cacheFile ?: return true
        return withContext(Dispatchers.IO) {
            persistMutex.withLock {
                try {
                    val snapshot = synchronized(outboxQueue) {
                        TodayDiskCache(
                            todayDay = _state.value.todayDay,
                            editions = synchronized(editionsMap) { LinkedHashMap(editionsMap) },
                            outbox = outboxQueue.toList(),
                        )
                    }
                    file.parentFile?.mkdirs()
                    val tmp = File(file.parentFile, file.name + ".tmp")
                    val text = json.encodeToString(snapshot)
                    tmp.writeText(text)
                    if (!tmp.renameTo(file)) {
                        file.writeText(text)
                        tmp.delete()
                    }
                    true
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    _state.update { it.copy(failed = true) }
                    false
                }
            }
        }
    }

    companion object {
        fun buildDelegatePrompt(
            item: TodayTodoItem,
            prefix: String = "帮我推进这项待办：",
        ): String {
            val title = item.title.trim()
            val detail = item.detail.trim()
            return if (detail.isNotEmpty()) {
                "$prefix「$title」（$detail）"
            } else {
                "$prefix「$title」"
            }
        }

        fun parseBriefingMarkdown(markdown: String?): ParsedTodayBriefing {
            if (markdown.isNullOrBlank()) return ParsedTodayBriefing()
            val lines = markdown.replace("\r\n", "\n").split("\n")
            var currentHeading: String? = null
            val sections = LinkedHashMap<String, MutableList<String>>()
            val preamble = mutableListOf<String>()
            for (line in lines) {
                val trimmed = line.trim()
                if (trimmed.startsWith("## ")) {
                    currentHeading = trimmed.removePrefix("## ").trim()
                    sections.getOrPut(currentHeading) { mutableListOf() }
                } else if (trimmed.startsWith("# ") && currentHeading == null) {
                    continue
                } else if (currentHeading == null) {
                    if (trimmed.isNotEmpty()) preamble += line
                } else {
                    sections.getOrPut(currentHeading) { mutableListOf() }.add(line)
                }
            }

            var rhythmLead: String? = null
            val pulseItems = mutableListOf<TodayPulseItem>()
            val extra = mutableListOf<String>()
            if (preamble.isNotEmpty()) extra += preamble.joinToString("\n").trim()

            for ((heading, bodyLines) in sections) {
                val body = bodyLines.joinToString("\n").trim()
                if (body.isEmpty()) continue
                val low = heading.lowercase()
                when {
                    heading.contains("卡片：") || heading.contains("建议：") ||
                        heading.contains("待办") || low.contains("todo") || low.contains("action") ||
                        heading.contains("タスク") || heading.contains("할 일") -> Unit
                    heading.contains("节律") || heading.contains("状态与节律") || heading.contains("精力") ||
                        low.contains("rhythm") || low.contains("energy") || low.contains("state") ||
                        heading.contains("リズム") || heading.contains("리듬") -> {
                        rhythmLead = body.replace(Regex("^[-*]\\s+", RegexOption.MULTILINE), "").trim()
                    }
                    heading.contains("脉络") || heading.contains("进展") || heading.contains("留意") ||
                        low.contains("pulse") || low.contains("progress") || low.contains("highlights") ||
                        low.contains("worth noting") ||
                        heading.contains("流れ") || heading.contains("脉絡") || heading.contains("흐름") ||
                        heading.contains("살펴볼") -> {
                        val sectionItems = mutableListOf<TodayPulseItem>()
                        for (raw in bodyLines) {
                            val item = raw.trim()
                            if (item.startsWith("- ") || item.startsWith("* ")) {
                                sectionItems += parsePulseBullet(item.substring(2).trim())
                            } else if (item.isNotEmpty() && sectionItems.isNotEmpty()) {
                                val cleanedLine = item.removePrefix(">").trim()
                                val last = sectionItems.removeAt(sectionItems.lastIndex)
                                val nextBody = if (last.body.isBlank()) cleanedLine else "${last.body}\n$cleanedLine"
                                sectionItems += last.copy(body = nextBody)
                            }
                        }
                        if (sectionItems.isNotEmpty()) {
                            pulseItems += sectionItems
                        } else {
                            extra += body
                        }
                    }
                    else -> extra += "$heading\n$body"
                }
            }

            val cleanedExtra = extra.joinToString("\n\n")
                .replace(Regex("""^#{1,6}\s+""", RegexOption.MULTILINE), "")
                .replace(Regex("""\*\*(.+?)\*\*"""), "$1")
                .trim()
                .takeIf { it.isNotBlank() }

            return ParsedTodayBriefing(
                rhythmLead = rhythmLead?.takeIf { it.isNotBlank() },
                pulseItems = pulseItems,
                extraNarrative = cleanedExtra,
            )
        }

        private fun parsePulseBullet(raw: String): TodayPulseItem {
            val boldMatch = Regex("""^\*\*(.+?)\*\*[:：·\s-]*(.*)$""").find(raw)
            if (boldMatch != null) {
                return TodayPulseItem(
                    lead = boldMatch.groupValues[1].trim(),
                    body = boldMatch.groupValues[2].trim(),
                )
            }
            val colonIdx = raw.indexOfAny(charArrayOf('：', ':'))
            if (colonIdx in 1..24) {
                return TodayPulseItem(
                    lead = raw.substring(0, colonIdx).trim(),
                    body = raw.substring(colonIdx + 1).trim(),
                )
            }
            return TodayPulseItem(lead = "", body = raw)
        }
    }
}
