package com.momoagent.android.ui

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.OpenInNew
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.filled.BookmarkBorder
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.ChevronLeft
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.outlined.Circle
import androidx.compose.material.icons.outlined.WbSunny
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.momoagent.android.R
import com.momoagent.android.data.InterestReadingItem
import com.momoagent.android.data.TodayEdition
import com.momoagent.android.data.TodayEditionSummary
import com.momoagent.android.data.TodayTodoItem
import com.momoagent.android.remote.TodayPulseItem
import com.momoagent.android.remote.TodayStore
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.TextStyle
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
fun TodayScreen(
    todayStore: TodayStore?,
    onConnect: () -> Unit,
    onSettings: () -> Unit,
    onDispatchTodo: (TodayTodoItem) -> Unit,
    onOpenMemory: (String) -> Unit = {},
    onOpenTranscripts: () -> Unit = {},
) {
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current

    if (todayStore == null) {
        Column(modifier = Modifier.fillMaxSize()) {
            PageHeader(stringResource(R.string.today_title), onSettings = onSettings)
            EmptyPanel(
                title = stringResource(R.string.today_title),
                icon = Icons.Outlined.WbSunny,
                body = stringResource(R.string.today_empty_disconnected),
                action = stringResource(R.string.memory_connect),
                onAction = onConnect,
            )
        }
        return
    }

    val state by todayStore.state.collectAsStateWithLifecycle()
    var showDayMenu by remember { mutableStateOf(false) }
    var showRefreshMenu by remember { mutableStateOf(false) }
    var showAddTodo by rememberSaveable { mutableStateOf(false) }
    var agingExpanded by rememberSaveable { mutableStateOf(false) }

    LaunchedEffect(todayStore) {
        todayStore.refresh(force = false)
    }

    val daysNewestFirst = remember(state.availableDays, state.todayDay, state.selectedDay) {
        state.pagerDays
    }
    val chronologicalDays = daysNewestFirst.asReversed()
    val selectedChronoIndex = chronologicalDays.indexOf(state.selectedDay).takeIf { it >= 0 }
        ?: chronologicalDays.lastIndex
    val pagerState = rememberPagerState(initialPage = selectedChronoIndex) { chronologicalDays.size }
    var syncedDaysKey by remember { mutableStateOf<List<String>>(emptyList()) }

    LaunchedEffect(chronologicalDays, selectedChronoIndex) {
        val daysChanged = syncedDaysKey != chronologicalDays
        if (selectedChronoIndex in chronologicalDays.indices && pagerState.currentPage != selectedChronoIndex) {
            if (daysChanged) {
                pagerState.scrollToPage(selectedChronoIndex)
            } else {
                pagerState.animateScrollToPage(selectedChronoIndex)
            }
        }
        syncedDaysKey = chronologicalDays
    }
    LaunchedEffect(pagerState.settledPage, syncedDaysKey) {
        if (syncedDaysKey != chronologicalDays || state.availableDays.isEmpty()) return@LaunchedEffect
        val settledDay = chronologicalDays.getOrNull(pagerState.settledPage)
        if (settledDay != null && settledDay != state.selectedDay) {
            todayStore.selectDay(settledDay)
        }
    }

    val currentDayIndex = daysNewestFirst.indexOf(state.selectedDay)
    val canGoOlder = currentDayIndex >= 0 && currentDayIndex + 1 < daysNewestFirst.size
    val canGoNewer = currentDayIndex > 0
    val edition = state.edition
    val summaryByDay = remember(state.summaries) { state.summaries.associateBy { it.day } }

    Column(modifier = Modifier.fillMaxSize()) {
        // Editorial top bar
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .statusBarsPadding()
                .padding(horizontal = 12.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            GlassIconButton(
                icon = Icons.Filled.Settings,
                label = stringResource(R.string.chat_settings),
                onClick = onSettings,
            )
            if (!state.isToday) {
                TextButton(onClick = { todayStore.returnToToday() }) {
                    Text(stringResource(R.string.today_return_today), style = MoMoType.metadata, color = palette.ink)
                }
            }
            Spacer(Modifier.weight(1f))
            // Edition Switcher
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(
                    onClick = {
                        if (canGoOlder) todayStore.selectDay(daysNewestFirst[currentDayIndex + 1])
                    },
                    enabled = canGoOlder,
                    modifier = Modifier.size(32.dp),
                ) {
                    Icon(
                        Icons.Filled.ChevronLeft,
                        contentDescription = stringResource(R.string.today_previous_edition),
                        tint = if (canGoOlder) palette.ink else palette.muted.copy(alpha = 0.35f),
                    )
                }
                Box {
                    TextButton(onClick = { if (daysNewestFirst.isNotEmpty()) showDayMenu = true }) {
                        Text(
                            text = formatEditionChip(state.selectedDay.ifBlank { LocalDate.now().toString() }, state.todayDay),
                            style = MoMoType.menu,
                            color = palette.ink,
                        )
                        if (daysNewestFirst.size > 1) {
                            Icon(
                                Icons.Filled.KeyboardArrowDown,
                                contentDescription = null,
                                tint = palette.muted,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                    }
                    DropdownMenu(
                        expanded = showDayMenu,
                        onDismissRequest = { showDayMenu = false },
                    ) {
                        daysNewestFirst.forEach { day ->
                            val summary = summaryByDay[day]
                            DropdownMenuItem(
                                text = {
                                    val suffix = if (summary != null && summary.readingCount > 0) {
                                        " · ${stringResource(R.string.today_reading_count, summary.readingCount)}"
                                    } else {
                                        ""
                                    }
                                    Text(
                                        text = formatEditionChip(day, state.todayDay) + suffix,
                                        fontWeight = if (day == state.selectedDay) FontWeight.SemiBold else FontWeight.Normal,
                                    )
                                },
                                onClick = {
                                    showDayMenu = false
                                    todayStore.selectDay(day)
                                },
                            )
                        }
                    }
                }
                IconButton(
                    onClick = {
                        if (canGoNewer) todayStore.selectDay(daysNewestFirst[currentDayIndex - 1])
                    },
                    enabled = canGoNewer,
                    modifier = Modifier.size(32.dp),
                ) {
                    Icon(
                        Icons.Filled.ChevronRight,
                        contentDescription = stringResource(R.string.today_next_edition),
                        tint = if (canGoNewer) palette.ink else palette.muted.copy(alpha = 0.35f),
                    )
                }
            }
            Spacer(Modifier.weight(1f))
            Box {
                GlassIconButton(
                    icon = Icons.Filled.Refresh,
                    label = stringResource(R.string.memory_refresh),
                    onClick = { showRefreshMenu = true },
                )
                DropdownMenu(
                    expanded = showRefreshMenu,
                    onDismissRequest = { showRefreshMenu = false },
                ) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.today_action_regenerate)) },
                        onClick = {
                            showRefreshMenu = false
                            todayStore.regenerateTodayBriefing()
                        },
                    )
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.today_action_refresh_todos)) },
                        onClick = {
                            showRefreshMenu = false
                            todayStore.refreshTodos()
                        },
                    )
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.today_action_refresh_reading)) },
                        onClick = {
                            showRefreshMenu = false
                            todayStore.refreshReading()
                        },
                    )
                    HorizontalDivider()
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.today_action_sync)) },
                        onClick = {
                            showRefreshMenu = false
                            todayStore.refresh(day = state.selectedDay.takeUnless { state.isToday }, force = true)
                        },
                    )
                }
            }
        }

        Box(modifier = Modifier.fillMaxWidth().weight(1f)) {
            when {
                state.loading && edition == null -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.muted)
                        Text(stringResource(R.string.today_loading), style = MoMoType.caption, color = palette.muted)
                    }
                }
                edition == null && state.failed -> EmptyPanel(
                    title = stringResource(R.string.today_failed),
                    body = stringResource(R.string.connect_transient_failure),
                    action = stringResource(R.string.chat_retry),
                    onAction = { todayStore.refresh(day = state.selectedDay.takeUnless { state.isToday }, force = true) },
                )
                else -> HorizontalPager(
                    state = pagerState,
                    modifier = Modifier.fillMaxSize(),
                    key = { index -> chronologicalDays.getOrElse(index) { index.toString() } },
                ) { pageIndex ->
                    val pageDay = chronologicalDays.getOrElse(pageIndex) { state.selectedDay }
                    val pageEdition = state.editionsByDay[pageDay]
                        ?: if (pageDay == state.selectedDay) edition else null
                    val pageIsToday = pageDay == state.todayDay || state.todayDay.isEmpty()
                    val pageParsed = remember(pageEdition?.briefingMarkdown) {
                        TodayStore.parseBriefingMarkdown(pageEdition?.briefingMarkdown)
                    }
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(horizontal = 20.dp, vertical = 12.dp),
                        verticalArrangement = Arrangement.spacedBy(20.dp),
                    ) {
                        // 1. Masthead
                        item(key = "masthead") {
                            TodayMasthead(
                                day = pageDay.ifBlank { LocalDate.now().toString() },
                                edition = pageEdition,
                                isToday = pageIsToday,
                                busy = (pageDay == state.selectedDay && (state.loading || state.regenerating)) ||
                                    pageEdition == null,
                            )
                        }

                        if (pageDay == state.selectedDay) {
                            if (state.failed) {
                                item(key = "error") {
                                    Surface(
                                        color = palette.failure.copy(alpha = 0.08f),
                                        shape = RoundedCornerShape(12.dp),
                                        modifier = Modifier.fillMaxWidth(),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.today_failed),
                                            style = MoMoType.caption,
                                            color = palette.failure,
                                            modifier = Modifier.padding(12.dp),
                                        )
                                    }
                                }
                            }
                        }

                        val hasBriefing = !pageEdition?.briefingMarkdown.isNullOrBlank()
                        val hasTodos = pageEdition?.todos?.isNotEmpty() == true
                        val hasReading = pageEdition?.reading?.items?.isNotEmpty() == true

                        if (pageEdition == null) {
                            item(key = "page-loading") {
                                Box(Modifier.fillMaxWidth().padding(vertical = 48.dp), contentAlignment = Alignment.Center) {
                                    CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = palette.muted)
                                }
                            }
                        } else if (!hasBriefing && !hasTodos && !hasReading) {
                            item(key = "empty_edition") {
                                Surface(
                                    color = palette.surface,
                                    shape = RoundedCornerShape(16.dp),
                                    modifier = Modifier.fillMaxWidth(),
                                ) {
                                    Column(
                                        modifier = Modifier.fillMaxWidth().padding(24.dp),
                                        horizontalAlignment = Alignment.CenterHorizontally,
                                        verticalArrangement = Arrangement.spacedBy(12.dp),
                                    ) {
                                        Text(
                                            text = stringResource(R.string.today_edition_empty),
                                            style = MoMoType.subheading,
                                            color = palette.ink,
                                        )
                                        Text(
                                            text = stringResource(R.string.today_edition_empty_hint),
                                            style = MoMoType.metadata,
                                            color = palette.muted,
                                        )
                                        if (pageIsToday) {
                                            Button(
                                                onClick = { todayStore.regenerateTodayBriefing() },
                                                enabled = !state.regenerating,
                                            ) {
                                                Text(
                                                    stringResource(
                                                        if (state.regenerating) R.string.today_generating
                                                        else R.string.today_generate_now,
                                                    ),
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        // 2. Rhythm Lead
                        pageParsed.rhythmLead?.let { lead ->
                            item(key = "rhythm") {
                                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                    Text(stringResource(R.string.today_section_rhythm), style = MoMoType.section, color = palette.muted)
                                    Text(
                                        text = lead,
                                        style = MoMoType.body.copy(lineHeight = 24.sp),
                                        color = palette.ink,
                                    )
                                }
                            }
                        }

                        // 3. Today Pulse
                        if (pageParsed.pulseItems.isNotEmpty() || !pageParsed.extraNarrative.isNullOrBlank()) {
                            item(key = "pulse") {
                                TodayPulseSection(
                                    items = pageParsed.pulseItems,
                                    extra = pageParsed.extraNarrative,
                                    onOpenMemory = onOpenMemory,
                                    onOpenTranscripts = onOpenTranscripts,
                                )
                            }
                        }

                        // 4. Today Todos
                        if (pageIsToday || hasTodos || pageEdition?.todosGenerating == true) {
                            item(key = "todos") {
                                TodayTodosSection(
                                    todos = pageEdition?.todos.orEmpty(),
                                    editable = pageIsToday,
                                    generating = pageEdition?.todosGenerating == true || state.refreshingTodos,
                                    hasDeferredSync = state.hasDeferredSync,
                                    agingExpanded = agingExpanded,
                                    onToggleAging = { agingExpanded = !agingExpanded },
                                    onFlushOutbox = { todayStore.flushOutboxAsync() },
                                    onRefresh = { todayStore.refreshTodos() },
                                    onAdd = { showAddTodo = true },
                                    onToggle = { todayStore.toggleTodo(it) },
                                    onDelegate = { item ->
                                        todayStore.delegateTodo(item)
                                        onDispatchTodo(item)
                                    },
                                    onRenew = { todayStore.renewTodo(it) },
                                    onDismiss = { todayStore.dismissTodo(it) },
                                )
                            }
                        }

                        // 5. Interest Reading
                        if (pageEdition != null) {
                            item(key = "reading") {
                                InterestReadingSection(
                                    store = todayStore,
                                    items = pageEdition.reading.items,
                                    generating = pageEdition.reading.generating || state.refreshingReading,
                                    editable = pageIsToday,
                                    onRefresh = { todayStore.refreshReading() },
                                    onOpen = { item ->
                                        todayStore.markReadingOpened(item)
                                        runCatching {
                                            context.startActivity(Intent(Intent.ACTION_VIEW, item.url.toUri()))
                                        }
                                    },
                                    onToggleSave = { todayStore.toggleReadingSaved(it) },
                                    onDismiss = { todayStore.dismissReading(it) },
                                )
                            }
                        }

                        item(key = "spacer") { Spacer(Modifier.height(16.dp)) }
                    }
                }
            }
        }
    }

    if (showAddTodo) {
        AddTodoDialog(
            onDismiss = { showAddTodo = false },
            onAdd = { category, title, detail ->
                showAddTodo = false
                todayStore.addTodo(category, title, detail)
            },
        )
    }
}

@Composable
private fun TodayMasthead(
    day: String,
    edition: TodayEdition?,
    isToday: Boolean,
    busy: Boolean,
) {
    val palette = LocalMoMoPalette.current
    val date = remember(day) { runCatching { LocalDate.parse(day) }.getOrNull() ?: LocalDate.now() }
    val locale = Locale.getDefault()
    val weekday = date.dayOfWeek.getDisplayName(TextStyle.FULL, locale)
    val dateTitle = if (locale.language == "zh") {
        date.format(DateTimeFormatter.ofPattern("M 月 d 日", Locale.CHINA))
    } else {
        date.format(DateTimeFormatter.ofPattern("MMMM d", locale))
    }
    val statusText = when {
        busy -> stringResource(R.string.today_status_updating)
        !isToday -> stringResource(R.string.today_status_archive)
        edition?.updatedAt != null -> {
            val time = Instant.ofEpochMilli((edition.updatedAt * 1_000).toLong())
                .atZone(ZoneId.systemDefault())
                .format(DateTimeFormatter.ofPattern("HH:mm"))
            stringResource(R.string.today_status_updated_at, time)
        }
        else -> ""
    }

    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(weekday, style = MoMoType.caption, color = palette.muted)
            Spacer(Modifier.weight(1f))
            if (statusText.isNotEmpty()) {
                Text(statusText, style = MoMoType.caption, color = palette.muted)
            }
        }
        Text(
            text = dateTitle,
            style = MoMoType.title.copy(fontSize = 28.sp, fontFamily = FontFamily.Serif),
            color = palette.ink,
        )
        HorizontalDivider(color = palette.line, thickness = 1.dp)
    }
}

@Composable
private fun TodayPulseSection(
    items: List<TodayPulseItem>,
    extra: String?,
    onOpenMemory: (String) -> Unit,
    onOpenTranscripts: () -> Unit = {},
) {
    val palette = LocalMoMoPalette.current
    val memoryRefRegex = remember { Regex("""momoagent://memory/([^\s)\]]+)""") }
    val sourceRefRegex = remember { Regex("""momoagent://source/([^\s)\]]+)""") }
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.today_section_pulse), style = MoMoType.section, color = palette.muted)
        items.forEach { item ->
            val linkedMemory = memoryRefRegex.find(item.body)?.groupValues?.getOrNull(1)
            val linkedSource = sourceRefRegex.find(item.body)?.groupValues?.getOrNull(1)
            val displayBody = item.body
                .replace(Regex("""\[([^\]]+)]\(momoagent://(?:memory|source)/[^)]+\)"""), "$1")
                .replace(Regex("""\*\*(.+?)\*\*"""), "$1")
            Surface(
                color = palette.surface,
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .then(
                        when {
                            linkedMemory != null -> Modifier.clickable { onOpenMemory(linkedMemory) }
                            linkedSource != null -> Modifier.clickable { onOpenTranscripts() }
                            else -> Modifier
                        },
                    ),
            ) {
                Column(
                    modifier = Modifier.padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    if (item.lead.isNotBlank()) {
                        Text(item.lead, style = MoMoType.subheading, color = palette.ink)
                    }
                    if (displayBody.isNotBlank()) {
                        Text(displayBody, style = MoMoType.body, color = palette.ink.copy(alpha = 0.88f))
                    }
                }
            }
        }
        if (!extra.isNullOrBlank()) {
            Text(extra, style = MoMoType.body, color = palette.ink)
        }
    }
}

@Composable
private fun TodayTodosSection(
    todos: List<TodayTodoItem>,
    editable: Boolean,
    generating: Boolean,
    hasDeferredSync: Boolean,
    agingExpanded: Boolean,
    onToggleAging: () -> Unit,
    onFlushOutbox: () -> Unit,
    onRefresh: () -> Unit,
    onAdd: () -> Unit,
    onToggle: (TodayTodoItem) -> Unit,
    onDelegate: (TodayTodoItem) -> Unit,
    onRenew: (TodayTodoItem) -> Unit,
    onDismiss: (TodayTodoItem) -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val active = todos.filterNot { it.isAgingBacklog }
    val aging = todos.filter { it.isAgingBacklog }
    val work = active.filter { it.category != "life" }
    val life = active.filter { it.category == "life" }
    val completedCount = active.count { it.completed }

    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.today_section_todos), style = MoMoType.section, color = palette.muted)
            Spacer(Modifier.width(8.dp))
            if (active.isNotEmpty()) {
                Text("$completedCount / ${active.size}", style = MoMoType.caption, color = palette.muted)
            }
            if (hasDeferredSync) {
                Spacer(Modifier.width(8.dp))
                Surface(
                    color = palette.ink.copy(alpha = 0.08f),
                    shape = RoundedCornerShape(999.dp),
                    modifier = Modifier.clickable(onClick = onFlushOutbox),
                ) {
                    Text(
                        text = stringResource(R.string.today_pending_sync),
                        style = MoMoType.caption,
                        color = palette.muted,
                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
                    )
                }
            }
            Spacer(Modifier.weight(1f))
            if (editable) {
                IconButton(onClick = onAdd, modifier = Modifier.size(32.dp)) {
                    Icon(
                        Icons.Filled.Add,
                        contentDescription = stringResource(R.string.today_todo_add),
                        tint = palette.ink,
                        modifier = Modifier.size(18.dp),
                    )
                }
                TextButton(onClick = onRefresh, enabled = !generating) {
                    Text(
                        text = stringResource(
                            if (generating) R.string.today_todos_refreshing
                            else if (todos.isEmpty()) R.string.today_todos_extract
                            else R.string.today_todos_reextract,
                        ),
                        style = MoMoType.caption,
                        color = palette.muted,
                    )
                }
            }
        }

        if (generating && todos.isEmpty()) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = palette.muted)
                Text(stringResource(R.string.today_todos_refreshing), style = MoMoType.caption, color = palette.muted)
            }
        } else if (active.isEmpty() && aging.isEmpty()) {
            Text(stringResource(R.string.today_todos_empty), style = MoMoType.metadata, color = palette.muted)
        } else {
            if (work.isNotEmpty()) {
                TodoBand(
                    label = stringResource(R.string.today_todo_work),
                    items = work,
                    editable = editable,
                    onToggle = onToggle,
                    onDelegate = onDelegate,
                    onDismiss = onDismiss,
                )
            }
            if (life.isNotEmpty()) {
                TodoBand(
                    label = stringResource(R.string.today_todo_life),
                    items = life,
                    editable = editable,
                    onToggle = onToggle,
                    onDelegate = onDelegate,
                    onDismiss = onDismiss,
                )
            }
            if (aging.isNotEmpty()) {
                Surface(
                    color = palette.surface.copy(alpha = 0.7f),
                    shape = RoundedCornerShape(14.dp),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(modifier = Modifier.fillMaxWidth()) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable(onClick = onToggleAging)
                                .padding(horizontal = 14.dp, vertical = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(
                                text = stringResource(R.string.today_todos_aging, aging.size),
                                style = MoMoType.metadata,
                                color = palette.muted,
                                modifier = Modifier.weight(1f),
                            )
                            Icon(
                                if (agingExpanded) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
                                contentDescription = null,
                                tint = palette.muted,
                                modifier = Modifier.size(18.dp),
                            )
                        }
                        if (agingExpanded) {
                            HorizontalDivider(color = palette.line)
                            aging.forEachIndexed { idx, item ->
                                if (idx > 0) HorizontalDivider(color = palette.line, modifier = Modifier.padding(start = 14.dp))
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(horizontal = 14.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(item.title, style = MoMoType.body, color = palette.ink)
                                        val catLabel = if (item.category == "life") {
                                            stringResource(R.string.today_todo_life)
                                        } else {
                                            stringResource(R.string.today_todo_work)
                                        }
                                        Text(catLabel, style = MoMoType.caption, color = palette.muted)
                                    }
                                    if (editable) {
                                        TextButton(onClick = { onRenew(item) }) {
                                            Text(stringResource(R.string.today_todo_renew), style = MoMoType.caption, color = palette.ink)
                                        }
                                        IconButton(onClick = { onDismiss(item) }, modifier = Modifier.size(28.dp)) {
                                            Icon(Icons.Filled.Close, null, tint = palette.muted, modifier = Modifier.size(16.dp))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun TodoBand(
    label: String,
    items: List<TodayTodoItem>,
    editable: Boolean,
    onToggle: (TodayTodoItem) -> Unit,
    onDelegate: (TodayTodoItem) -> Unit,
    onDismiss: (TodayTodoItem) -> Unit,
) {
    val palette = LocalMoMoPalette.current
    Surface(
        color = palette.surface,
        shape = RoundedCornerShape(14.dp),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(modifier = Modifier.fillMaxWidth()) {
            Text(
                text = label,
                style = MoMoType.caption,
                color = palette.muted,
                modifier = Modifier.padding(start = 14.dp, top = 12.dp, bottom = 4.dp),
            )
            items.forEachIndexed { index, item ->
                if (index > 0) {
                    HorizontalDivider(color = palette.line, modifier = Modifier.padding(start = 46.dp))
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 10.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.Top,
                ) {
                    IconButton(
                        onClick = { if (editable) onToggle(item) },
                        enabled = editable,
                        modifier = Modifier.size(32.dp),
                    ) {
                        Icon(
                            imageVector = if (item.completed) Icons.Filled.CheckCircle else Icons.Outlined.Circle,
                            contentDescription = item.title,
                            tint = if (item.completed) palette.success else palette.muted,
                            modifier = Modifier.size(20.dp),
                        )
                    }
                    Column(
                        modifier = Modifier.weight(1f).padding(top = 4.dp, end = 4.dp),
                        verticalArrangement = Arrangement.spacedBy(3.dp),
                    ) {
                        Text(
                            text = item.title,
                            style = MoMoType.body.copy(
                                textDecoration = if (item.completed) TextDecoration.LineThrough else TextDecoration.None,
                            ),
                            color = if (item.completed) palette.muted else palette.ink,
                        )
                        if (item.detail.isNotBlank()) {
                            Text(item.detail, style = MoMoType.caption, color = palette.muted)
                        }
                        val meta = listOfNotNull(
                            item.due.takeIf { it.isNotBlank() },
                            item.source.takeIf { it.isNotBlank() },
                        )
                        if (meta.isNotEmpty()) {
                            Text(meta.joinToString(" · "), style = MoMoType.caption, color = palette.muted.copy(alpha = 0.8f))
                        }
                        if (editable && !item.completed && item.completionHint.isNotBlank()) {
                            Surface(
                                color = palette.success.copy(alpha = 0.12f),
                                shape = RoundedCornerShape(999.dp),
                                modifier = Modifier
                                    .padding(top = 4.dp)
                                    .clickable { onToggle(item) },
                            ) {
                                Text(
                                    text = stringResource(R.string.today_todo_hint_complete, item.completionHint),
                                    style = MoMoType.caption,
                                    color = palette.success,
                                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                                )
                            }
                        }
                    }
                    if (editable && !item.completed) {
                        IconButton(onClick = { onDelegate(item) }, modifier = Modifier.size(30.dp)) {
                            Icon(
                                Icons.AutoMirrored.Filled.OpenInNew,
                                contentDescription = stringResource(R.string.today_todo_delegate),
                                tint = palette.ink,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                    }
                    if (editable) {
                        IconButton(onClick = { onDismiss(item) }, modifier = Modifier.size(30.dp)) {
                            Icon(
                                Icons.Filled.Close,
                                contentDescription = stringResource(R.string.chat_remove_attachment),
                                tint = palette.muted,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun InterestReadingSection(
    store: TodayStore,
    items: List<InterestReadingItem>,
    generating: Boolean,
    editable: Boolean,
    onRefresh: () -> Unit,
    onOpen: (InterestReadingItem) -> Unit,
    onToggleSave: (InterestReadingItem) -> Unit,
    onDismiss: (InterestReadingItem) -> Unit,
) {
    val palette = LocalMoMoPalette.current
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(stringResource(R.string.today_section_reading), style = MoMoType.section, color = palette.muted)
            Spacer(Modifier.weight(1f))
            if (editable) {
                TextButton(onClick = onRefresh, enabled = !generating) {
                    Text(
                        text = stringResource(
                            when {
                                generating -> R.string.today_reading_curating
                                items.isEmpty() -> R.string.today_reading_discover
                                else -> R.string.today_reading_more
                            },
                        ),
                        style = MoMoType.caption,
                        color = palette.muted,
                    )
                }
            }
        }
        when {
            generating && items.isEmpty() -> Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = palette.muted)
                Text(stringResource(R.string.today_reading_curating_hint), style = MoMoType.caption, color = palette.muted)
            }
            items.isEmpty() -> Text(
                text = stringResource(R.string.today_reading_empty),
                style = MoMoType.metadata,
                color = palette.muted,
            )
            else -> Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
                items.forEach { item ->
                    InterestReadingCard(
                        store = store,
                        item = item,
                        onOpen = { onOpen(item) },
                        onToggleSave = { onToggleSave(item) },
                        onDismiss = { onDismiss(item) },
                    )
                }
            }
        }
    }
}

@Composable
private fun InterestReadingCard(
    store: TodayStore,
    item: InterestReadingItem,
    onOpen: () -> Unit,
    onToggleSave: () -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val coverBitmap by produceState<Bitmap?>(initialValue = null, key1 = item.imageFile, key2 = item.imageIsTitleCard) {
        val file = item.imageFile
        if (!file.isNullOrBlank() && !item.imageIsTitleCard) {
            val bytes = store.loadReadingImage(file)
            value = bytes?.let {
                withContext(Dispatchers.Default) { BitmapFactory.decodeByteArray(it, 0, it.size) }
            }
        }
    }

    Surface(
        color = palette.surface,
        shape = RoundedCornerShape(16.dp),
        modifier = Modifier
            .fillMaxWidth()
            .border(0.75.dp, palette.line, RoundedCornerShape(16.dp))
            .clip(RoundedCornerShape(16.dp))
            .clickable(onClick = onOpen),
    ) {
        Column(modifier = Modifier.fillMaxWidth()) {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .aspectRatio(16f / 10f)
                    .background(
                        Brush.linearGradient(
                            colors = listOf(
                                palette.ink.copy(alpha = 0.08f),
                                palette.ink.copy(alpha = 0.03f),
                            ),
                        ),
                    ),
            ) {
                if (coverBitmap != null) {
                    Image(
                        bitmap = coverBitmap!!.asImageBitmap(),
                        contentDescription = item.title,
                        contentScale = ContentScale.Crop,
                        modifier = Modifier.fillMaxSize(),
                    )
                } else {
                    Box(
                        modifier = Modifier.fillMaxSize().padding(20.dp),
                        contentAlignment = Alignment.BottomStart,
                    ) {
                        Text(
                            text = item.hook.ifBlank { item.title },
                            style = MoMoType.title.copy(fontSize = 20.sp, fontFamily = FontFamily.Serif),
                            color = palette.ink,
                            maxLines = 3,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                Row(
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(10.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .background(Color.Black.copy(alpha = 0.55f))
                            .clickable(onClick = onToggleSave),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            imageVector = if (item.saved) Icons.Filled.Bookmark else Icons.Filled.BookmarkBorder,
                            contentDescription = stringResource(R.string.today_reading_save),
                            tint = Color.White,
                            modifier = Modifier.size(16.dp),
                        )
                    }
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .background(Color.Black.copy(alpha = 0.55f))
                            .clickable(onClick = onDismiss),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            Icons.Filled.Close,
                            contentDescription = stringResource(R.string.chat_dismiss),
                            tint = Color.White,
                            modifier = Modifier.size(16.dp),
                        )
                    }
                }
            }
            Column(
                modifier = Modifier.padding(14.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    text = if (coverBitmap != null && item.hook.isNotBlank()) item.hook else item.title,
                    style = MoMoType.subheading,
                    color = palette.ink,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                if (item.reason.isNotBlank()) {
                    Text(
                        text = item.reason,
                        style = MoMoType.metadata,
                        color = palette.muted,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                val meta = buildList {
                    if (item.source.isNotBlank()) add(item.source)
                    item.minutes?.takeIf { it > 0 }?.let { add(stringResource(R.string.today_reading_minutes, it)) }
                    if (item.opened) add(stringResource(R.string.today_reading_opened))
                }
                if (meta.isNotEmpty()) {
                    Text(meta.joinToString(" · "), style = MoMoType.caption, color = palette.muted)
                }
            }
        }
    }
}

@Composable
private fun AddTodoDialog(
    onDismiss: () -> Unit,
    onAdd: (category: String, title: String, detail: String?) -> Unit,
) {
    var category by rememberSaveable { mutableStateOf("work") }
    var title by rememberSaveable { mutableStateOf("") }
    var detail by rememberSaveable { mutableStateOf("") }

    GlassDialog(
        onDismiss = onDismiss,
        title = stringResource(R.string.today_todo_add),
        confirmLabel = stringResource(R.string.manual_save),
        dismissLabel = stringResource(R.string.settings_cancel),
        onConfirm = {
            if (title.isNotBlank()) onAdd(category, title, detail.takeIf { it.isNotBlank() })
        },
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(
                    selected = category == "work",
                    onClick = { category = "work" },
                    label = { Text(stringResource(R.string.today_todo_work)) },
                )
                FilterChip(
                    selected = category == "life",
                    onClick = { category = "life" },
                    label = { Text(stringResource(R.string.today_todo_life)) },
                )
            }
            OutlinedTextField(
                value = title,
                onValueChange = { title = it.take(120) },
                label = { Text(stringResource(R.string.today_todo_title_hint)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
            OutlinedTextField(
                value = detail,
                onValueChange = { detail = it.take(180) },
                label = { Text(stringResource(R.string.today_todo_detail_hint)) },
                maxLines = 3,
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
}

private fun formatEditionChip(day: String, todayDay: String): String {
    val parsed = runCatching { LocalDate.parse(day) }.getOrNull() ?: return day
    val today = runCatching { LocalDate.parse(todayDay) }.getOrNull() ?: LocalDate.now()
    val zh = Locale.getDefault().language == "zh"
    val short = if (zh) "${parsed.monthValue}月${parsed.dayOfMonth}日" else parsed.format(DateTimeFormatter.ofPattern("MMM d"))
    return when (parsed) {
        today -> if (zh) "今天 · $short" else "Today · $short"
        today.minusDays(1) -> if (zh) "昨天 · $short" else "Yesterday · $short"
        else -> short
    }
}
