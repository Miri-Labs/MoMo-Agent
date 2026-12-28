package com.momoagent.android.ui

import android.Manifest
import android.app.DatePickerDialog
import android.app.TimePickerDialog
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.ChevronLeft
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.outlined.GraphicEq
import androidx.compose.material3.AssistChip
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.momoagent.android.R
import com.momoagent.android.capture.CaptureLiveState
import com.momoagent.android.data.ContextSource
import com.momoagent.android.data.ContextSpan
import com.momoagent.android.data.ContextWindow
import com.momoagent.android.data.VoiceprintBindRequest
import com.momoagent.android.data.VoiceprintProfile
import com.momoagent.android.data.VoiceprintRejectRequest
import com.momoagent.android.remote.AudioPlaybackManager
import com.momoagent.android.remote.AudioPlaybackState
import com.momoagent.android.remote.AudioUploadState
import com.momoagent.android.remote.ContextStore
import com.momoagent.android.remote.RecordingSelection
import com.momoagent.android.remote.TranscriptDetail
import com.momoagent.android.remote.TranscriptSearchHit
import com.momoagent.android.remote.recordingSelection
import java.io.File
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.LocalDateTime
import com.momoagent.android.remote.hasTranscriptContent
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private data class TranscriptWindowItem(
    val source: ContextSource,
    val window: ContextWindow,
) {
    val start: Double get() = window.recordedAt ?: source.recordedAt ?: 0.0
    val end: Double get() = window.endAt ?: start
    val preview: String?
        get() = window.summary?.takeIf { it.isNotBlank() }
            ?: window.preview?.takeIf { it.isNotBlank() }
            ?: source.summary?.takeIf { it.isNotBlank() }
            ?: source.preview
    val day: LocalDate get() = naturalDayFor(window, start)
}

private data class SpanLine(val time: String, val speaker: String?, val body: String)

@Composable
fun TranscriptsScreen(
    contextStore: ContextStore?,
    audioPlayback: AudioPlaybackManager? = null,
    dayStartHour: Int = 8,
    captureState: CaptureLiveState = CaptureLiveState(),
    uploadState: AudioUploadState = AudioUploadState(),
    onStartCapture: () -> Unit = {},
    onStopCapture: () -> Unit = {},
    onRetryUploads: () -> Unit = {},
    onConnect: () -> Unit,
    onSettings: () -> Unit,
    onDiscuss: (RecordingSelection) -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    if (contextStore == null) {
        Column(modifier = Modifier.fillMaxSize()) {
            PageHeader(stringResource(R.string.transcripts_title), onSettings = onSettings)
            EmptyPanel(
                title = stringResource(R.string.transcripts_title),
                body = stringResource(R.string.transcripts_empty),
                action = stringResource(R.string.memory_connect),
                onAction = onConnect,
            )
        }
        return
    }

    val state by contextStore.state.collectAsStateWithLifecycle()
    var selectedDay by rememberSaveable { mutableStateOf(LocalDate.now().toString()) }
    var searchOpen by rememberSaveable { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    var sharingDay by remember { mutableStateOf(false) }
    var showShareDialog by rememberSaveable { mutableStateOf(false) }
    var earlyMorningExpanded by rememberSaveable(selectedDay) { mutableStateOf(false) }
    val selectedDate = remember(selectedDay) { LocalDate.parse(selectedDay) }
    val meLabel = stringResource(R.string.transcripts_speaker_me)
    val listState = rememberLazyListState()

    val permissionsLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { grants ->
        val micGranted = grants[Manifest.permission.RECORD_AUDIO] == true ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        if (micGranted) onStartCapture()
    }

    fun requestStartCapture() {
        val needed = buildList {
            if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                add(Manifest.permission.RECORD_AUDIO)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) {
                add(Manifest.permission.POST_NOTIFICATIONS)
            }
        }
        if (needed.isEmpty()) onStartCapture() else permissionsLauncher.launch(needed.toTypedArray())
    }

    LaunchedEffect(selectedDate) { listState.scrollToItem(0) }

    LaunchedEffect(searchOpen, query) {
        if (!searchOpen || query.isBlank()) {
            contextStore.search("")
        } else {
            delay(300)
            contextStore.search(query)
        }
    }

    BackHandler(enabled = searchOpen && state.detail == null) {
        searchOpen = false
        query = ""
    }

    val detail = state.detail
    if (detail != null) {
        TranscriptDetailView(
            store = contextStore,
            audioPlayback = audioPlayback,
            detail = detail,
            loading = state.detailLoading,
            failure = state.detailFailure,
            meLabel = meLabel,
            onBack = {
                audioPlayback?.stop()
                contextStore.closeDetail()
            },
            onSettings = onSettings,
            onDiscuss = onDiscuss,
        )
        return
    }

    val windows = remember(state.sources) {
        state.sources
            .filterNot { it.totalCharacters == 0 && it.windows.isEmpty() }
            .flatMap { source -> windowsOf(source).map { TranscriptWindowItem(source, it) } }
    }
    val dayWindows = remember(windows, selectedDate) {
        windows.filter { it.day == selectedDate }.sortedBy { it.start }
    }
    val earlyWindows = remember(dayWindows, dayStartHour) {
        if (dayStartHour <= 0) emptyList()
        else dayWindows.filter { localHourFor(it.window, it.start) < dayStartHour }
    }
    val regularWindows = remember(dayWindows, dayStartHour) {
        if (dayStartHour <= 0) dayWindows
        else dayWindows.filter { localHourFor(it.window, it.start) >= dayStartHour }
    }
    val dayIllustrations = remember(state.illustrations, selectedDay) {
        state.illustrations.filter { item ->
            !item.deleted && (item.logicalDay == selectedDay || selectedDay in item.sourceDays)
        }
    }
    val today = remember { LocalDate.now() }

    Column(modifier = Modifier.fillMaxSize().imePadding()) {
        PageHeader(
            title = stringResource(R.string.transcripts_title),
            onRefresh = {
                contextStore.loadSources()
                contextStore.loadIllustrations()
                onRetryUploads()
            },
            onSettings = onSettings,
        )
        TranscriptDateBar(
            selectedDate = selectedDate,
            searchOpen = searchOpen,
            canGoNext = selectedDate < today,
            canShare = windows.isNotEmpty() && !sharingDay,
            onPrevious = { selectedDay = selectedDate.minusDays(1).toString() },
            onNext = { if (selectedDate < today) selectedDay = selectedDate.plusDays(1).toString() },
            onPickDate = { selectedDay = it.toString() },
            onShare = { showShareDialog = true },
            onToggleSearch = {
                searchOpen = !searchOpen
                if (!searchOpen) query = ""
            },
        )
        CaptureSyncStrip(
            captureState = captureState,
            uploadState = uploadState,
            onStartCapture = ::requestStartCapture,
            onStopCapture = onStopCapture,
            onRetryUploads = onRetryUploads,
        )
        if (searchOpen) {
            TranscriptSearchField(
                query = query,
                onQueryChange = { query = it },
                onClear = { query = "" },
            )
        }
        Box(modifier = Modifier.fillMaxWidth().weight(1f)) {
            when {
                state.sourcesLoading && windows.isEmpty() -> Loading()
                state.sourcesFailure != null && windows.isEmpty() -> EmptyPanel(
                    title = stringResource(R.string.transcripts_failed),
                    body = stringResource(R.string.connect_transient_failure),
                    action = stringResource(R.string.chat_retry),
                    onAction = { contextStore.loadSources() },
                )
                searchOpen && query.isNotBlank() -> SearchResults(
                    hits = state.searchHits,
                    loading = state.searchLoading,
                    failure = state.searchFailure,
                    onOpen = { hit -> contextStore.openSource(hit.source, hit.window) },
                    onRetry = { contextStore.search(query) },
                )
                windows.isEmpty() -> EmptyPanel(
                    title = stringResource(R.string.transcripts_no_recordings),
                    icon = Icons.Outlined.GraphicEq,
                    body = stringResource(R.string.transcripts_synced_empty),
                )
                dayWindows.isEmpty() && dayIllustrations.isEmpty() -> EmptyPanel(
                    title = stringResource(R.string.transcripts_title),
                    body = stringResource(R.string.transcripts_no_day),
                )
                else -> LazyColumn(
                    state = listState,
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(16.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    if (dayIllustrations.isNotEmpty()) {
                        item(key = "illustrations-strip") {
                            LifeIllustrationStrip(
                                store = contextStore,
                                items = dayIllustrations,
                                onJumpToSource = { sourceID ->
                                    state.sources.firstOrNull { it.id == sourceID }?.let { src ->
                                        contextStore.openSource(src, src.windows.firstOrNull())
                                    }
                                },
                                modifier = Modifier.padding(bottom = 8.dp),
                            )
                        }
                    }
                    item {
                        Text(
                            text = stringResource(R.string.transcripts_remote_hint),
                            style = MoMoType.caption,
                            color = palette.muted,
                            modifier = Modifier.padding(bottom = 4.dp),
                        )
                    }
                    if (earlyWindows.isNotEmpty()) {
                        item(key = "early-morning-toggle") {
                            Surface(
                                color = palette.surface,
                                shape = RoundedCornerShape(12.dp),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(12.dp))
                                    .clickable { earlyMorningExpanded = !earlyMorningExpanded },
                            ) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(horizontal = 14.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Text(
                                        text = stringResource(
                                            R.string.transcripts_early_morning_fold,
                                            String.format(Locale.US, "%02d:00", dayStartHour),
                                            earlyWindows.size,
                                        ),
                                        style = MoMoType.caption,
                                        color = palette.muted,
                                        modifier = Modifier.weight(1f),
                                    )
                                    Icon(
                                        imageVector = if (earlyMorningExpanded) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
                                        contentDescription = null,
                                        tint = palette.muted,
                                        modifier = Modifier.size(18.dp),
                                    )
                                }
                            }
                        }
                        if (earlyMorningExpanded) {
                            items(earlyWindows, key = { "early:" + it.source.id + "@" + it.window.id }) { item ->
                                TranscriptWindowRow(item) { contextStore.openSource(item.source, item.window) }
                            }
                        }
                    }
                    items(regularWindows, key = { it.source.id + "@" + it.window.id }) { item ->
                        TranscriptWindowRow(item) { contextStore.openSource(item.source, item.window) }
                    }
                }
            }
        }
        audioPlayback?.let { player ->
            val pb by player.state.collectAsStateWithLifecycle()
            AudioMiniPlayerBar(state = pb, player = player)
        }
    }

    if (showShareDialog) {
        TranscriptShareRangeDialog(
            initialDate = selectedDate,
            sharing = sharingDay,
            onDismiss = { if (!sharingDay) showShareDialog = false },
            onConfirm = { startDate, startTime, endDate, endTime ->
                if (sharingDay) return@TranscriptShareRangeDialog
                sharingDay = true
                scope.launch {
                    try {
                        val titleLabel = if (startDate == endDate) {
                            "$startDate ${startTime.format(DateTimeFormatter.ofPattern("HH:mm"))}–${endTime.format(DateTimeFormatter.ofPattern("HH:mm"))}"
                        } else {
                            "$startDate–$endDate"
                        }
                        val filename = if (startDate == endDate) {
                            "MoMo-Transcripts-$startDate.md"
                        } else {
                            "MoMo-Transcripts-$startDate-to-$endDate.md"
                        }
                        val markdown = contextStore.buildRangeTranscriptMarkdown(
                            titleLabel = titleLabel,
                            startEpochSec = null,
                            endEpochSec = null,
                            localStart = LocalDateTime.of(startDate, startTime),
                            localEndExclusive = LocalDateTime.of(endDate, endTime).plusMinutes(1),
                            sources = state.sources,
                            meLabel = meLabel,
                        )
                        shareMarkdownFile(context, filename, markdown)
                        showShareDialog = false
                    } catch (error: kotlinx.coroutines.CancellationException) {
                        throw error
                    } catch (_: Exception) {
                        android.widget.Toast.makeText(context, R.string.transcripts_failed, android.widget.Toast.LENGTH_LONG).show()
                    } finally {
                        sharingDay = false
                    }
                }
            },
        )
    }
}

@Composable
private fun CaptureSyncStrip(
    captureState: CaptureLiveState,
    uploadState: AudioUploadState,
    onStartCapture: () -> Unit,
    onStopCapture: () -> Unit,
    onRetryUploads: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    GlassSurface(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 4.dp),
        shape = RoundedCornerShape(16.dp),
        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Box(
                Modifier
                    .size(8.dp)
                    .background(
                        when {
                            captureState.isRecording -> palette.success
                            uploadState.lastError != null -> palette.failure
                            uploadState.isUploading || uploadState.pendingCount > 0 || uploadState.macQueuePending > 0 ->
                                androidx.compose.ui.graphics.Color(0xFFE0A63A)
                            else -> palette.muted
                        },
                        CircleShape,
                    ),
            )
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = when {
                        captureState.isRecording -> stringResource(R.string.capture_status_recording_body, captureState.chunksSealed)
                        uploadState.isUploading -> stringResource(R.string.capture_sync_uploading, uploadState.pendingCount)
                        uploadState.pendingCount > 0 -> stringResource(R.string.capture_sync_pending, uploadState.pendingCount)
                        uploadState.macQueuePending > 0 -> stringResource(R.string.capture_sync_transcribing, uploadState.macQueuePending)
                        else -> stringResource(R.string.capture_status_idle)
                    },
                    style = MoMoType.caption,
                    color = palette.ink,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (uploadState.lastError != null) {
                    Text(
                        text = stringResource(R.string.capture_sync_retry_hint),
                        style = MoMoType.caption,
                        color = palette.failure,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (uploadState.isUploading) {
                CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 1.8.dp, color = palette.ink)
            } else if (uploadState.pendingCount > 0 || uploadState.lastError != null) {
                TextButton(
                    onClick = onRetryUploads,
                    contentPadding = PaddingValues(horizontal = 8.dp, vertical = 2.dp),
                ) {
                    Text(stringResource(R.string.chat_retry), style = MoMoType.caption)
                }
            }
            AssistChip(
                onClick = if (captureState.isRecording) onStopCapture else onStartCapture,
                label = {
                    Text(
                        stringResource(if (captureState.isRecording) R.string.capture_stop else R.string.capture_start),
                        style = MoMoType.caption,
                    )
                },
                leadingIcon = {
                    Icon(
                        imageVector = if (captureState.isRecording) Icons.Filled.Stop else Icons.Filled.Mic,
                        contentDescription = null,
                        tint = if (captureState.isRecording) palette.failure else palette.ink,
                        modifier = Modifier.size(16.dp),
                    )
                },
            )
        }
    }
}

@Composable
private fun TranscriptDateBar(
    selectedDate: LocalDate,
    searchOpen: Boolean,
    canGoNext: Boolean,
    canShare: Boolean,
    onPrevious: () -> Unit,
    onNext: () -> Unit,
    onPickDate: (LocalDate) -> Unit,
    onShare: () -> Unit,
    onToggleSearch: () -> Unit,
) {
    val context = LocalContext.current
    Row(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(onClick = onPrevious) {
            Icon(
                Icons.Filled.ChevronLeft,
                contentDescription = stringResource(R.string.transcripts_previous_day),
            )
        }
        TextButton(
            onClick = {
                DatePickerDialog(
                    context,
                    { _, year, month, day -> onPickDate(LocalDate.of(year, month + 1, day)) },
                    selectedDate.year,
                    selectedDate.monthValue - 1,
                    selectedDate.dayOfMonth,
                ).apply { datePicker.maxDate = System.currentTimeMillis() }.show()
            },
            modifier = Modifier.weight(1f),
        ) {
            Text(formatDay(selectedDate))
            Icon(
                Icons.Filled.KeyboardArrowDown,
                contentDescription = stringResource(R.string.transcripts_pick_date),
                modifier = Modifier.size(18.dp),
            )
        }
        IconButton(onClick = onNext, enabled = canGoNext) {
            Icon(
                Icons.Filled.ChevronRight,
                contentDescription = stringResource(R.string.transcripts_next_day),
            )
        }
        if (canShare) {
            TextButton(
                onClick = onShare,
                contentPadding = PaddingValues(horizontal = 8.dp, vertical = 4.dp),
            ) {
                Icon(
                    Icons.Filled.Share,
                    contentDescription = null,
                    modifier = Modifier.size(16.dp),
                )
                Spacer(Modifier.width(4.dp))
                Text(stringResource(R.string.transcripts_share), style = MoMoType.caption)
            }
        }
        IconButton(onClick = onToggleSearch) {
            Icon(
                if (searchOpen) Icons.Filled.Close else Icons.Filled.Search,
                contentDescription = stringResource(
                    if (searchOpen) R.string.transcripts_close_search else R.string.transcripts_search_hint,
                ),
            )
        }
    }
}

private suspend fun shareMarkdownFile(context: Context, filename: String, markdown: String) {
    val uri = withContext(Dispatchers.IO) {
        val dir = File(context.cacheDir, "shares").apply { mkdirs() }
        val file = File(dir, filename)
        file.writeText(markdown, Charsets.UTF_8)
        FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
    }
    val intent = Intent(Intent.ACTION_SEND).apply {
        type = "text/markdown"
        putExtra(Intent.EXTRA_STREAM, uri)
        putExtra(Intent.EXTRA_SUBJECT, filename)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }
    context.startActivity(Intent.createChooser(intent, filename))
}

@Composable
private fun TranscriptSearchField(query: String, onQueryChange: (String) -> Unit, onClear: () -> Unit) {
    val palette = LocalMoMoPalette.current
    GlassSurface(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
        shape = RoundedCornerShape(50),
        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 10.dp),
    ) {
        Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Filled.Search, contentDescription = null, tint = palette.muted, modifier = Modifier.size(18.dp))
            Spacer(Modifier.width(8.dp))
            BasicTextField(
                value = query,
                onValueChange = onQueryChange,
                singleLine = true,
                textStyle = MoMoType.body.copy(color = palette.ink),
                cursorBrush = SolidColor(palette.ink),
                modifier = Modifier.weight(1f),
                decorationBox = { inner ->
                    Box {
                        if (query.isEmpty()) {
                            Text(
                                stringResource(R.string.transcripts_search_hint),
                                style = MoMoType.body,
                                color = palette.muted,
                            )
                        }
                        inner()
                    }
                },
            )
            if (query.isNotEmpty()) {
                IconButton(onClick = onClear, modifier = Modifier.size(32.dp)) {
                    Icon(
                        Icons.Filled.Close,
                        contentDescription = stringResource(R.string.transcripts_clear_search),
                        tint = palette.muted,
                        modifier = Modifier.size(18.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun SearchResults(
    hits: List<TranscriptSearchHit>,
    loading: Boolean,
    failure: com.momoagent.android.remote.ContextFailure?,
    onOpen: (TranscriptSearchHit) -> Unit,
    onRetry: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    when {
        loading && hits.isEmpty() -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                CircularProgressIndicator(
                    modifier = Modifier.size(22.dp),
                    strokeWidth = 2.dp,
                    color = palette.muted,
                )
                Text(stringResource(R.string.transcripts_searching), style = MoMoType.caption, color = palette.muted)
            }
        }
        failure != null && hits.isEmpty() -> EmptyPanel(
            title = stringResource(R.string.transcripts_search_failed),
            body = stringResource(R.string.connect_transient_failure),
            action = stringResource(R.string.chat_retry),
            onAction = onRetry,
        )
        hits.isEmpty() -> EmptyPanel(
            title = stringResource(R.string.transcripts_title),
            body = stringResource(R.string.transcripts_search_empty),
        )
        else -> LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(16.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            items(hits, key = { it.source.id + "@" + it.window.id }) { hit ->
                TranscriptWindowRow(
                    item = TranscriptWindowItem(hit.source, hit.window),
                    previewOverride = hit.snippet.ifBlank { null },
                    showDate = true,
                ) { onOpen(hit) }
            }
        }
    }
}

@Composable
private fun TranscriptWindowRow(
    item: TranscriptWindowItem,
    previewOverride: String? = null,
    showDate: Boolean = false,
    onClick: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    Row(
        modifier = Modifier.fillMaxWidth().clickable(onClick = onClick).padding(vertical = 16.dp),
        horizontalArrangement = Arrangement.spacedBy(14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(
            Icons.Outlined.GraphicEq,
            contentDescription = null,
            tint = palette.ink,
            modifier = Modifier.background(palette.surface, RoundedCornerShape(12.dp)).padding(10.dp).size(22.dp),
        )
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(5.dp)) {
            Text(
                text = if (showDate) {
                    formatDay(item.day) + " · " + formatTimeRange(item.start, item.end)
                } else {
                    formatTimeRange(item.start, item.end)
                },
                style = MoMoType.section,
                color = palette.ink,
            )
            val preview = previewOverride?.takeIf { it.isNotBlank() } ?: item.preview
            if (!preview.isNullOrBlank()) {
                Text(
                    text = preview,
                    style = MoMoType.menu,
                    color = palette.ink,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Text(
                text = stringResource(R.string.transcripts_characters, item.window.totalCharacters),
                style = MoMoType.caption,
                color = palette.muted,
            )
        }
        Icon(Icons.Filled.ChevronRight, contentDescription = null, tint = palette.muted, modifier = Modifier.size(18.dp))
    }
    HorizontalDivider(color = palette.line)
}

@Composable
private fun TranscriptDetailView(
    store: ContextStore,
    audioPlayback: AudioPlaybackManager?,
    detail: TranscriptDetail,
    loading: Boolean,
    failure: com.momoagent.android.remote.ContextFailure?,
    meLabel: String,
    onBack: () -> Unit,
    onSettings: () -> Unit,
    onDiscuss: (RecordingSelection) -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val ctxState by store.state.collectAsStateWithLifecycle()
    var discussFailure by remember { mutableStateOf<String?>(null) }
    var actionStatus by remember { mutableStateOf<String?>(null) }
    var summarizing by remember { mutableStateOf(false) }
    var retranscribing by remember { mutableStateOf(false) }
    var speakerEditSpan by remember { mutableStateOf<ContextSpan?>(null) }
    val playbackState = if (audioPlayback != null) {
        val v by audioPlayback.state.collectAsStateWithLifecycle()
        v
    } else {
        null
    }
    BackHandler(onBack = onBack)
    val listState = rememberLazyListState()
    val windowKey = detail.summaryKey
    var scrolledKey by remember { mutableStateOf<String?>(null) }
    val spans = remember(detail.spans) { detail.spans.filter { it.text.hasTranscriptContent() } }
    val chapters = detail.window?.chapters.orEmpty()
    val citations = remember(detail) { citationsForWindow(detail) }
    val windowStart = detail.window?.recordedAt ?: detail.source.recordedAt ?: 0.0
    val windowEnd = detail.window?.endAt ?: detail.window?.recordedAt ?: windowStart
    val resolvedSummary = ctxState.windowSummaries[windowKey]
        ?: detail.window?.summary?.takeIf { it.isNotBlank() }
        ?: detail.source.summary?.takeIf { detail.window == null && it.isNotBlank() }

    LaunchedEffect(windowKey, detail.complete) {
        if (detail.complete) store.lookupWindowSummary(detail)
    }
    LaunchedEffect(windowKey) { store.loadVoiceprintProfiles() }
    val actionFailed = stringResource(R.string.task_hint_failed)
    val referenceName = stringResource(
        R.string.transcripts_reference_name,
        formatDay(naturalDayFor(detail.window, windowStart)) + " · " + formatTimeRange(windowStart, windowEnd),
    )
    val referenceChanged = stringResource(R.string.transcripts_reference_changed)
    val summaryQueuedLabel = stringResource(R.string.transcripts_summary_requested)
    val retranscribeQueuedLabel = stringResource(R.string.transcripts_retranscribe_requested)

    LaunchedEffect(windowKey, detail.complete) {
        if (!detail.complete || scrolledKey == windowKey) return@LaunchedEffect
        val index = spanIndexForWindow(detail) ?: return@LaunchedEffect
        listState.scrollToItem(index + 1)
        scrolledKey = windowKey
    }

    Column(modifier = Modifier.fillMaxSize()) {
        PageHeader(
            title = detail.window?.let { formatTimeRange(it.recordedAt ?: detail.source.recordedAt ?: 0.0, it.endAt ?: it.recordedAt ?: 0.0) }
                ?: stringResource(R.string.transcripts_detail_title),
            onBack = onBack,
            onRefresh = if (!detail.complete || failure != null) ({ store.retryDetail() }) else null,
            onSettings = onSettings,
        )
        if (chapters.isNotEmpty() && spans.isNotEmpty()) {
            LazyRow(
                modifier = Modifier.fillMaxWidth(),
                contentPadding = PaddingValues(horizontal = 20.dp, vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                itemsIndexed(chapters, key = { idx, ch -> "${idx}_${ch.at}_${ch.title}" }) { _, chapter ->
                    Row(
                        modifier = Modifier
                            .clip(RoundedCornerShape(50))
                            .background(palette.surface, RoundedCornerShape(50))
                            .clickable {
                                val targetIdx = spans.indexOfFirst { (it.recordedAt ?: 0.0) >= chapter.at - 1.0 }
                                    .takeIf { it >= 0 }
                                    ?: spans.indexOfLast { (it.recordedAt ?: 0.0) <= windowEnd + 1.0 }.takeIf { it >= 0 }
                                    ?: spans.lastIndex
                                if (targetIdx >= 0) {
                                    scope.launch { listState.animateScrollToItem(targetIdx + 1) }
                                }
                            }
                            .padding(horizontal = 12.dp, vertical = 6.dp),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(formatTime(chapter.at), style = MoMoType.caption, color = palette.muted)
                        Text(
                            chapter.title,
                            style = MoMoType.caption,
                            color = palette.ink,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
            HorizontalDivider(color = palette.line)
        }
        when {
            spans.isEmpty() && detail.text.isEmpty() && loading -> Loading()
            spans.isEmpty() && detail.text.isEmpty() && failure != null -> EmptyPanel(
                title = stringResource(R.string.transcripts_detail_failed),
                body = stringResource(R.string.connect_transient_failure),
                action = stringResource(R.string.chat_retry),
                onAction = { store.retryDetail() },
            )
            else -> {
                LazyColumn(
                    state = listState,
                    modifier = Modifier.fillMaxWidth().weight(1f),
                    contentPadding = PaddingValues(horizontal = 20.dp, vertical = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    item(key = "detail-header") {
                        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                            TranscriptDetailHeader(detail, resolvedSummary)
                            if (ctxState.summaryLookupFailed && resolvedSummary == null) {
                                TextButton(onClick = { store.lookupWindowSummary(detail) }) {
                                    Text(stringResource(R.string.chat_retry))
                                }
                            }
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                if (detail.window != null && detail.complete) {
                                    AssistChip(
                                        onClick = {
                                            if (summarizing) return@AssistChip
                                            summarizing = true
                                            actionStatus = null
                                            scope.launch {
                                                val res = store.requestWindowSummary(detail)
                                                summarizing = false
                                                actionStatus = res.fold(
                                                    onSuccess = { summaryQueuedLabel },
                                                    onFailure = { actionFailed },
                                                )
                                            }
                                        },
                                        enabled = !summarizing,
                                        label = {
                                            Text(
                                                stringResource(
                                                    if (summarizing) R.string.today_generating
                                                    else R.string.transcripts_generate_summary,
                                                ),
                                                style = MoMoType.caption,
                                            )
                                        },
                                        leadingIcon = { Icon(Icons.Filled.AutoAwesome, null, modifier = Modifier.size(16.dp)) },
                                    )
                                }
                                AssistChip(
                                    onClick = {
                                        if (retranscribing) return@AssistChip
                                        retranscribing = true
                                        actionStatus = null
                                        scope.launch {
                                            val res = store.requestRetranscribe(detail.source.id)
                                            retranscribing = false
                                            actionStatus = res.fold(
                                                onSuccess = { retranscribeQueuedLabel },
                                                onFailure = { actionFailed },
                                            )
                                        }
                                    },
                                    enabled = !retranscribing,
                                    label = { Text(stringResource(R.string.transcripts_retranscribe), style = MoMoType.caption) },
                                    leadingIcon = { Icon(Icons.Filled.Refresh, null, modifier = Modifier.size(16.dp)) },
                                )
                            }
                            actionStatus?.let { msg ->
                                Text(msg, style = MoMoType.caption, color = palette.muted)
                            }
                        }
                    }
                    if (spans.isNotEmpty()) {
                        itemsIndexed(spans, key = { _, span -> span.id }) { _, span ->
                            val spanKey = "${detail.source.id}:${span.id}"
                            SpanRow(
                                span = span,
                                meLabel = meLabel,
                                isPlaying = playbackState?.playingKey == spanKey && playbackState.isPaused.not(),
                                isLoadingAudio = playbackState?.loadingKey == spanKey,
                                onTapSpeaker = { speakerEditSpan = span },
                                onTogglePlay = audioPlayback?.let { player ->
                                    {
                                        player.togglePlay(
                                            key = spanKey,
                                            sourceID = detail.source.id,
                                            recordedAt = span.recordedAt,
                                            endAt = span.endAt,
                                            label = formatTime(span.recordedAt, withSeconds = true),
                                        )
                                    }
                                },
                            )
                        }
                    } else if (detail.spans.isEmpty() && detail.text.hasTranscriptContent()) {
                        item(key = "detail-text") {
                            SelectionContainer {
                                Text(detail.text, style = MoMoType.body, color = palette.ink)
                            }
                        }
                    }
                    if (loading) {
                        item(key = "detail-loading") {
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(16.dp),
                                    strokeWidth = 2.dp,
                                    color = palette.muted,
                                )
                                Text(
                                    stringResource(R.string.transcripts_loading),
                                    style = MoMoType.caption,
                                    color = palette.muted,
                                )
                            }
                        }
                    }
                    val currentFailure = failure
                    if (currentFailure != null) {
                        item(key = "detail-failure") {
                            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                Text(
                                    stringResource(R.string.transcripts_partial_failed),
                                    style = MoMoType.caption,
                                    color = palette.failure,
                                )
                                TextButton(onClick = { store.retryDetail() }) {
                                    Text(stringResource(R.string.chat_retry))
                                }
                            }
                        }
                    }
                }
                audioPlayback?.let { player ->
                    playbackState?.let { pb ->
                        AudioMiniPlayerBar(state = pb, player = player)
                    }
                }
                if (detail.window != null && citations.isNotEmpty() && detail.complete && !loading) {
                    Button(
                        onClick = {
                            val selection = recordingSelection(detail, referenceName)
                            if (selection == null) {
                                discussFailure = referenceChanged
                            } else {
                                onDiscuss(selection)
                            }
                        },
                        modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 12.dp),
                    ) {
                        Text(stringResource(R.string.transcripts_discuss))
                    }
                }
            }
        }
    }

    discussFailure?.let { message ->
        GlassDialog(
            onDismiss = { discussFailure = null },
            title = stringResource(R.string.transcripts_discuss_failed),
        ) {
            Text(message)
        }
    }

    speakerEditSpan?.let { targetSpan ->
        SpeakerAttributionDialog(
            sourceID = detail.source.id,
            span = targetSpan,
            profiles = ctxState.voiceprintProfiles,
            meLabel = meLabel,
            onBind = { req ->
                scope.launch {
                    val res = store.bindTranscriptSpeaker(req)
                    actionStatus = res.fold(
                        onSuccess = { context.getString(R.string.speaker_updated) },
                        onFailure = { actionFailed },
                    )
                    speakerEditSpan = null
                }
            },
            onReject = { req ->
                scope.launch {
                    val res = store.rejectTranscriptSpeaker(req)
                    actionStatus = res.fold(
                        onSuccess = { context.getString(R.string.speaker_rejected) },
                        onFailure = { actionFailed },
                    )
                    speakerEditSpan = null
                }
            },
            onDismiss = { speakerEditSpan = null },
        )
    }
}

@Composable
private fun TranscriptDetailHeader(detail: TranscriptDetail, resolvedSummary: String?) {
    val palette = LocalMoMoPalette.current
    val start = detail.window?.recordedAt ?: detail.source.recordedAt ?: 0.0
    val end = detail.window?.endAt ?: detail.window?.recordedAt ?: start
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(
            formatDay(naturalDayFor(detail.window, start)) + " · " + formatTimeRange(start, end),
            style = MoMoType.section,
            color = palette.ink,
        )
        Text(
            stringResource(R.string.transcripts_characters, detail.source.totalCharacters),
            style = MoMoType.caption,
            color = palette.muted,
        )
        if (!resolvedSummary.isNullOrBlank()) {
            Surface(
                color = palette.surface,
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .border(0.75.dp, palette.line, RoundedCornerShape(14.dp)),
            ) {
                Column(
                    modifier = Modifier.padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Text(
                        text = stringResource(R.string.transcripts_summary_card_title),
                        style = MoMoType.caption,
                        color = palette.muted,
                    )
                    SelectionContainer {
                        Text(resolvedSummary, style = MoMoType.body, color = palette.ink)
                    }
                }
            }
        }
    }
}

@Composable
private fun SpanRow(
    span: ContextSpan,
    meLabel: String,
    isPlaying: Boolean = false,
    isLoadingAudio: Boolean = false,
    onTapSpeaker: (() -> Unit)? = null,
    onTogglePlay: (() -> Unit)? = null,
) {
    val palette = LocalMoMoPalette.current
    val line = remember(span, meLabel) { spanLine(span, meLabel) }
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(line.time, style = MoMoType.caption, color = palette.muted)
            Surface(
                color = palette.surface,
                shape = RoundedCornerShape(999.dp),
                modifier = Modifier
                    .clip(RoundedCornerShape(999.dp))
                    .then(if (onTapSpeaker != null) Modifier.clickable(onClick = onTapSpeaker) else Modifier),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Icon(Icons.Filled.Person, null, tint = palette.muted, modifier = Modifier.size(12.dp))
                    Text(
                        text = line.speaker ?: stringResource(R.string.speaker_unknown),
                        style = MoMoType.caption,
                        color = if (line.speaker != null) palette.ink else palette.muted,
                    )
                }
            }
            Spacer(Modifier.weight(1f))
            if (onTogglePlay != null && span.recordedAt != null) {
                IconButton(onClick = onTogglePlay, modifier = Modifier.size(28.dp)) {
                    when {
                        isLoadingAudio -> CircularProgressIndicator(
                            modifier = Modifier.size(14.dp),
                            strokeWidth = 1.5.dp,
                            color = palette.muted,
                        )
                        isPlaying -> Icon(
                            Icons.Filled.Pause,
                            contentDescription = stringResource(R.string.transcripts_audio_stop),
                            tint = palette.ink,
                            modifier = Modifier.size(16.dp),
                        )
                        else -> Icon(
                            Icons.Filled.PlayArrow,
                            contentDescription = stringResource(R.string.transcripts_audio_play),
                            tint = palette.muted,
                            modifier = Modifier.size(16.dp),
                        )
                    }
                }
            }
        }
        SelectionContainer {
            Text(line.body, style = MoMoType.body, color = palette.ink)
        }
    }
}

@Composable
fun AudioMiniPlayerBar(
    state: AudioPlaybackState,
    player: AudioPlaybackManager,
) {
    val palette = LocalMoMoPalette.current
    if (!state.isActive && state.error == null) return
    GlassSurface(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 6.dp),
        shape = RoundedCornerShape(16.dp),
        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
    ) {
        if (state.error != null && !state.isActive) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    text = state.error,
                    style = MoMoType.caption,
                    color = palette.failure,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                TextButton(onClick = player::dismissError) {
                    Text(stringResource(R.string.chat_dismiss), style = MoMoType.caption)
                }
            }
        } else {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (state.loadingKey != null) {
                        CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp, color = palette.ink)
                    } else {
                        IconButton(
                            onClick = { if (state.isPaused) player.resume() else player.pause() },
                            modifier = Modifier.size(30.dp),
                        ) {
                            Icon(
                                imageVector = if (state.isPaused) Icons.Filled.PlayArrow else Icons.Filled.Pause,
                                contentDescription = stringResource(R.string.transcripts_audio_play),
                                tint = palette.ink,
                                modifier = Modifier.size(20.dp),
                            )
                        }
                    }
                    Text(
                        text = state.label?.takeIf { it.isNotBlank() } ?: stringResource(R.string.transcripts_audio_play),
                        style = MoMoType.caption,
                        color = palette.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    Text(
                        text = "${formatDurationMs(state.positionMs)} / ${formatDurationMs(state.durationMs)}",
                        style = MoMoType.caption,
                        color = palette.muted,
                    )
                    TextButton(
                        onClick = player::cycleSpeed,
                        contentPadding = PaddingValues(horizontal = 6.dp, vertical = 0.dp),
                    ) {
                        Text(
                            text = if (state.speed == 1.0f) "1×" else "${state.speed}×",
                            style = MoMoType.caption,
                            color = palette.ink,
                        )
                    }
                    IconButton(onClick = player::stop, modifier = Modifier.size(28.dp)) {
                        Icon(
                            Icons.Filled.Close,
                            contentDescription = stringResource(R.string.transcripts_audio_stop),
                            tint = palette.muted,
                            modifier = Modifier.size(16.dp),
                        )
                    }
                }
                if (state.durationMs > 0) {
                    Slider(
                        value = state.positionMs.toFloat().coerceIn(0f, state.durationMs.toFloat()),
                        onValueChange = { player.seekTo(it.toInt()) },
                        valueRange = 0f..state.durationMs.toFloat(),
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
            }
        }
    }
}

@Composable
private fun TranscriptShareRangeDialog(
    initialDate: LocalDate,
    sharing: Boolean,
    onDismiss: () -> Unit,
    onConfirm: (LocalDate, LocalTime, LocalDate, LocalTime) -> Unit,
) {
    val context = LocalContext.current
    val palette = LocalMoMoPalette.current
    var startDate by remember(initialDate) { mutableStateOf(initialDate) }
    var startTime by remember { mutableStateOf(LocalTime.of(0, 0)) }
    var endDate by remember(initialDate) { mutableStateOf(initialDate) }
    var endTime by remember { mutableStateOf(LocalTime.of(23, 59)) }
    val fmtTime = remember { DateTimeFormatter.ofPattern("HH:mm") }
    val validRange = !endDate.isBefore(startDate) &&
        (endDate.isAfter(startDate) || !endTime.isBefore(startTime))

    GlassDialog(
        onDismiss = onDismiss,
        title = stringResource(R.string.transcripts_share_range_title),
        confirmLabel = stringResource(if (sharing) R.string.today_generating else R.string.transcripts_share),
        dismissLabel = stringResource(R.string.settings_cancel),
        onConfirm = {
            if (!sharing && validRange) onConfirm(startDate, startTime, endDate, endTime)
        },
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(stringResource(R.string.transcripts_share_range_hint), style = MoMoType.caption, color = palette.muted)
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(stringResource(R.string.transcripts_share_start), style = MoMoType.menu, color = palette.ink)
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    AssistChip(
                        onClick = {
                            DatePickerDialog(
                                context,
                                { _, y, m, d ->
                                    startDate = LocalDate.of(y, m + 1, d)
                                    if (endDate.isBefore(startDate)) endDate = startDate
                                },
                                startDate.year,
                                startDate.monthValue - 1,
                                startDate.dayOfMonth,
                            ).show()
                        },
                        label = { Text(startDate.toString(), style = MoMoType.caption) },
                    )
                    AssistChip(
                        onClick = {
                            TimePickerDialog(
                                context,
                                { _, h, min -> startTime = LocalTime.of(h, min) },
                                startTime.hour,
                                startTime.minute,
                                true,
                            ).show()
                        },
                        label = { Text(startTime.format(fmtTime), style = MoMoType.caption) },
                    )
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(stringResource(R.string.transcripts_share_end), style = MoMoType.menu, color = palette.ink)
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    AssistChip(
                        onClick = {
                            DatePickerDialog(
                                context,
                                { _, y, m, d -> endDate = LocalDate.of(y, m + 1, d) },
                                endDate.year,
                                endDate.monthValue - 1,
                                endDate.dayOfMonth,
                            ).show()
                        },
                        label = { Text(endDate.toString(), style = MoMoType.caption) },
                    )
                    AssistChip(
                        onClick = {
                            TimePickerDialog(
                                context,
                                { _, h, min -> endTime = LocalTime.of(h, min) },
                                endTime.hour,
                                endTime.minute,
                                true,
                            ).show()
                        },
                        label = { Text(endTime.format(fmtTime), style = MoMoType.caption) },
                    )
                }
            }
            if (!validRange) {
                Text(stringResource(R.string.transcripts_share_range_invalid), style = MoMoType.caption, color = palette.failure)
            }
        }
    }
}

@Composable
private fun SpeakerAttributionDialog(
    sourceID: String,
    span: ContextSpan,
    profiles: List<VoiceprintProfile>,
    meLabel: String,
    onBind: (VoiceprintBindRequest) -> Unit,
    onReject: (VoiceprintRejectRequest) -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    var scopeCluster by remember { mutableStateOf(true) }
    var enrollVoiceprint by remember { mutableStateOf(true) }
    var customName by remember { mutableStateOf("") }

    fun submitBind(profileID: String?, targetName: String?, isOwner: Boolean) {
        onBind(
            VoiceprintBindRequest(
                sourceID = sourceID,
                spanIDs = listOf(span.id),
                clusterKey = if (scopeCluster) span.clusterKey else null,
                profileID = profileID,
                targetName = targetName,
                isOwner = isOwner,
                enrollVoiceprint = enrollVoiceprint,
                rematchHistory = true,
                asyncRematch = true,
                scope = if (scopeCluster) "cluster" else "span",
            ),
        )
    }

    GlassDialog(
        onDismiss = onDismiss,
        title = stringResource(R.string.speaker_assign_title),
        confirmLabel = stringResource(R.string.chat_dismiss),
    ) {
        Column(
            modifier = Modifier
                .heightIn(max = 420.dp)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(
                    selected = scopeCluster,
                    onClick = { scopeCluster = true },
                    label = { Text(stringResource(R.string.speaker_scope_session), style = MoMoType.caption) },
                )
                FilterChip(
                    selected = !scopeCluster,
                    onClick = { scopeCluster = false },
                    label = { Text(stringResource(R.string.speaker_scope_turn), style = MoMoType.caption) },
                )
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.speaker_enroll_voiceprint),
                    style = MoMoType.metadata,
                    color = palette.ink,
                    modifier = Modifier.weight(1f),
                )
                Switch(checked = enrollVoiceprint, onCheckedChange = { enrollVoiceprint = it })
            }
            HorizontalDivider(color = palette.line)
            val ownerProfile = profiles.firstOrNull { it.isOwner }
            TextButton(
                onClick = { submitBind(ownerProfile?.id, ownerProfile?.name ?: meLabel, isOwner = true) },
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(meLabel, style = MoMoType.body, color = palette.ink, modifier = Modifier.weight(1f))
            }
            profiles.filterNot { it.isOwner }.forEach { profile ->
                TextButton(
                    onClick = { submitBind(profile.id, profile.name, isOwner = false) },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(profile.name, style = MoMoType.body, color = palette.ink, modifier = Modifier.weight(1f))
                }
            }
            HorizontalDivider(color = palette.line)
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                OutlinedTextField(
                    value = customName,
                    onValueChange = { customName = it },
                    placeholder = { Text(stringResource(R.string.speaker_new_name_hint)) },
                    singleLine = true,
                    modifier = Modifier.weight(1f),
                )
                Button(
                    onClick = {
                        val trimmed = customName.trim()
                        if (trimmed.isNotEmpty()) submitBind(null, trimmed, isOwner = false)
                    },
                    enabled = customName.isNotBlank(),
                ) {
                    Text(stringResource(R.string.manual_save))
                }
            }
            if (!span.speaker.isNullOrBlank() || !span.voiceProfileID.isNullOrBlank()) {
                TextButton(
                    onClick = {
                        onReject(
                            VoiceprintRejectRequest(
                                sourceID = sourceID,
                                profileID = span.voiceProfileID,
                                speakerName = span.speaker,
                                spanIDs = listOf(span.id),
                                clusterKey = if (scopeCluster) span.clusterKey else null,
                            ),
                        )
                    },
                ) {
                    Text(
                        text = stringResource(R.string.speaker_not_this_person, span.speaker ?: meLabel),
                        color = palette.failure,
                    )
                }
            }
        }
    }
}

private fun localHourFor(window: ContextWindow?, seconds: Double): Int {
    val zone = window?.timezoneOffset?.takeIf { it in -64_800..64_800 }
        ?.let { ZoneOffset.ofTotalSeconds(it) }
        ?: ZoneId.systemDefault()
    return Instant.ofEpochSecond(seconds.toLong()).atZone(zone).hour
}

private fun formatDurationMs(ms: Int): String {
    val totalSec = (ms / 1000).coerceAtLeast(0)
    val min = totalSec / 60
    val sec = totalSec % 60
    return String.format(Locale.US, "%d:%02d", min, sec)
}

@Composable
private fun Loading() {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        CircularProgressIndicator(
            modifier = Modifier.size(22.dp),
            strokeWidth = 2.dp,
            color = LocalMoMoPalette.current.muted,
        )
    }
}

private fun windowsOf(source: ContextSource): List<ContextWindow> =
    source.windows.ifEmpty {
        listOf(
            ContextWindow(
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
            ),
        )
    }

/**
 * Groups transcripts by Mac v0.8.38 natural calendar date: prefers authoritative
 * `window.naturalDay`, then `window.timezoneOffset`, falling back to device timezone.
 */
internal fun naturalDayFor(window: ContextWindow?, seconds: Double): LocalDate {
    window?.naturalDay?.takeIf { it.isNotBlank() }?.let { raw ->
        runCatching { LocalDate.parse(raw) }.getOrNull()?.let { return it }
    }
    val zone = window?.timezoneOffset?.takeIf { it in -64_800..64_800 }
        ?.let { ZoneOffset.ofTotalSeconds(it) }
        ?: ZoneId.systemDefault()
    return Instant.ofEpochSecond(seconds.toLong()).atZone(zone).toLocalDate()
}

private val dayFormatter: DateTimeFormatter = DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM)
private val timeFormatter: DateTimeFormatter = DateTimeFormatter.ofPattern("HH:mm")
private val fullTimeFormatter: DateTimeFormatter = DateTimeFormatter.ofPattern("HH:mm:ss")

private fun formatDay(date: LocalDate): String = date.format(dayFormatter)

private fun formatTime(seconds: Double?, withSeconds: Boolean = false): String {
    if (seconds == null) return "—"
    val time = Instant.ofEpochSecond(seconds.toLong()).atZone(ZoneId.systemDefault())
    return (if (withSeconds) fullTimeFormatter else timeFormatter).format(time)
}

private fun formatTimeRange(start: Double, end: Double): String {
    val from = formatTime(start)
    if (end <= start) return from
    return from + "–" + formatTime(end)
}

private fun spanLine(span: ContextSpan, meLabel: String): SpanLine {
    val match = SPEAKER_PREFIX.find(span.text)
    val prefix = match?.groupValues?.getOrNull(1)?.takeIf { it.isNotBlank() }
    val speaker = span.speaker?.takeIf { it.isNotBlank() }
        ?: prefix
        ?: if (span.isOwner == true) meLabel else null
    val body = if (match != null) span.text.substring(match.range.last + 1) else span.text
    return SpanLine(
        time = formatTime(span.recordedAt, withSeconds = true),
        speaker = speaker,
        body = body.ifBlank { span.text },
    )
}

private val SPEAKER_PREFIX = Regex("^\\[([^\\]\\r\\n]{1,32})\\]\\s+")

private fun spanIndexForWindow(detail: TranscriptDetail): Int? {
    val window = detail.window ?: return null
    var offset = 0
    var index = 0
    detail.spans.forEach { span ->
        val length = span.text.codePointCount(0, span.text.length)
        if (span.text.hasTranscriptContent()) {
            if (offset + length > window.offset && offset < window.end) return index
            index++
        }
        offset += length + 1
    }
    return null
}

private fun citationsForWindow(detail: TranscriptDetail): List<String> {
    val window = detail.window ?: return emptyList()
    val result = mutableListOf<String>()
    var offset = 0
    for (span in detail.spans) {
        val length = span.text.codePointCount(0, span.text.length)
        if (offset + length > window.offset && offset < window.end && span.text.hasTranscriptContent()) {
            span.citationURL?.let { result.add(it) }
        }
        offset += length + 1
    }
    return result
}
