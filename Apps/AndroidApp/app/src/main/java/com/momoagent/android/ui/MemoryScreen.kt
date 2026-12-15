package com.momoagent.android.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.outlined.AutoStories
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.momoagent.android.R
import com.momoagent.android.data.AgentLink
import com.momoagent.android.data.ContextMemory
import com.momoagent.android.data.parseAgentLink
import com.momoagent.android.remote.AudioPlaybackManager
import com.momoagent.android.remote.ContextStore
import com.momoagent.android.remote.resolveMemoryPath
import kotlinx.coroutines.launch

internal data class MemoryFolderGroup(
    val id: String,
    val label: String,
    val notes: List<ContextMemory>,
)

internal fun groupMemoriesByFolder(memories: List<ContextMemory>): List<MemoryFolderGroup> {
    val buckets = LinkedHashMap<String, MutableList<ContextMemory>>()
    for (memory in memories) {
        val clean = memory.path?.trim('/')?.takeIf { it.isNotBlank() }
        val folder = when {
            clean == null || !clean.contains('/') -> ""
            else -> clean.substringBeforeLast('/')
        }
        buckets.getOrPut(folder) { mutableListOf() }.add(memory)
    }
    val order = listOf("", "projects", "people", "topics", "journal")
    return buckets.entries
        .sortedWith(
            compareBy<Map.Entry<String, MutableList<ContextMemory>>> { entry ->
                val top = entry.key.substringBefore('/')
                val idx = order.indexOf(top)
                if (idx >= 0) idx else order.size
            }.thenBy { it.key },
        )
        .map { (key, list) ->
            MemoryFolderGroup(
                id = key.ifEmpty { "root" },
                label = key.ifEmpty { "root" },
                notes = list.sortedBy { it.path ?: it.id },
            )
        }
}

@Composable
fun MemoryScreen(
    contextStore: ContextStore?,
    audioPlayback: AudioPlaybackManager? = null,
    targetPath: String? = null,
    onTargetConsumed: () -> Unit = {},
    onOpenTranscripts: () -> Unit = {},
    onInstructMemory: (ContextMemory) -> Unit = {},
    onConnect: () -> Unit,
    onSettings: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val scope = rememberCoroutineScope()
    var selected by remember { mutableStateOf<ContextMemory?>(null) }
    var confirmForget by remember { mutableStateOf<ContextMemory?>(null) }
    var dreamTriggered by remember { mutableStateOf(false) }
    var dreamError by remember { mutableStateOf<String?>(null) }
    var query by rememberSaveable { mutableStateOf("") }
    val expandedFolders = remember { mutableStateMapOf<String, Boolean>() }

    Column(modifier = Modifier.fillMaxSize()) {
        PageHeader(
            title = stringResource(R.string.memory_title),
            onRefresh = contextStore?.let { { it.loadMemories() } },
            onSettings = onSettings,
        )
        if (contextStore == null) {
            EmptyPanel(
                title = stringResource(R.string.memory_no_notes),
                icon = Icons.Outlined.AutoStories,
                body = stringResource(R.string.memory_empty),
                action = stringResource(R.string.memory_connect),
                onAction = onConnect,
            )
        } else {
            val state by contextStore.state.collectAsStateWithLifecycle()
            LaunchedEffect(targetPath, state.memories) {
                if (!targetPath.isNullOrBlank() && state.memories.isNotEmpty()) {
                    resolveMemoryPath(targetPath, state.memories)?.let { found ->
                        selected = found
                        onTargetConsumed()
                    }
                }
            }
            when {
                state.memoriesLoading && state.memories.isEmpty() -> {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(22.dp),
                            strokeWidth = 2.dp,
                            color = palette.muted,
                        )
                    }
                }
                state.memoriesFailure != null && state.memories.isEmpty() -> {
                    EmptyPanel(
                        title = stringResource(R.string.memory_failed),
                        body = stringResource(R.string.connect_transient_failure),
                        action = stringResource(R.string.memory_refresh),
                        onAction = { contextStore.loadMemories() },
                    )
                }
                state.memories.isEmpty() -> {
                    EmptyPanel(
                        title = stringResource(R.string.memory_no_notes),
                        icon = Icons.Outlined.AutoStories,
                        body = stringResource(R.string.memory_synced_empty),
                    )
                }
                else -> {
                    val filtered = remember(state.memories, query) {
                        state.memories.filter { memory ->
                            query.isBlank() ||
                                memory.text.contains(query, ignoreCase = true) ||
                                memory.kind.contains(query, ignoreCase = true) ||
                                memory.path?.contains(query, ignoreCase = true) == true
                        }
                    }
                    val groups = remember(filtered) { groupMemoriesByFolder(filtered) }

                    val actionFailed = stringResource(R.string.task_hint_failed)
                    Column(modifier = Modifier.fillMaxSize()) {
                        state.memoriesFailure?.let { failure ->
                            TextButton(onClick = { contextStore.loadMemories() }) {
                                val reason = if (failure == com.momoagent.android.remote.ContextFailure.Mutation) {
                                    actionFailed
                                } else stringResource(R.string.memory_failed)
                                Text("$reason · ${stringResource(R.string.memory_refresh)}", color = palette.failure)
                            }
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(end = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Box(modifier = Modifier.weight(1f)) {
                                MemorySearch(query = query, onQueryChange = { query = it })
                            }
                            TextButton(
                                onClick = {
                                    dreamError = null
                                    scope.launch {
                                        val res = contextStore.triggerDream()
                                        res.fold(
                                            onSuccess = { dreamTriggered = true },
                                            onFailure = { dreamError = actionFailed },
                                        )
                                    }
                                },
                            ) {
                                Icon(Icons.Filled.AutoAwesome, null, modifier = Modifier.size(16.dp), tint = palette.ink)
                                Spacer(Modifier.width(4.dp))
                                Text(
                                    stringResource(if (dreamTriggered) R.string.memory_dream_started else R.string.memory_dream_action),
                                    style = MoMoType.caption,
                                    color = palette.ink,
                                )
                            }
                        }
                        dreamError?.let { err ->
                            Text(
                                text = err,
                                style = MoMoType.caption,
                                color = palette.failure,
                                modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp),
                            )
                        }
                        if (filtered.isEmpty()) {
                            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                                Text(stringResource(R.string.memory_search_empty), style = MoMoType.body, color = palette.muted)
                            }
                        } else if (query.isNotBlank()) {
                            LazyColumn(
                                modifier = Modifier.fillMaxSize(),
                                contentPadding = PaddingValues(horizontal = 20.dp, vertical = 8.dp),
                            ) {
                                items(filtered, key = { it.id }) { memory ->
                                    MemoryCard(memory) { selected = memory }
                                }
                            }
                        } else {
                            LazyColumn(
                                modifier = Modifier.fillMaxSize(),
                                contentPadding = PaddingValues(horizontal = 20.dp, vertical = 8.dp),
                            ) {
                                groups.forEach { group ->
                                    val expanded = expandedFolders[group.id] ?: (group.id == "root" || groups.size <= 3)
                                    item(key = "folder:${group.id}") {
                                        FolderHeaderRow(
                                            label = folderDisplayLabel(group.label),
                                            count = group.notes.size,
                                            expanded = expanded,
                                            onClick = { expandedFolders[group.id] = !expanded },
                                        )
                                    }
                                    if (expanded) {
                                        items(group.notes, key = { it.id }) { memory ->
                                            MemoryCard(memory) { selected = memory }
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

    selected?.let { memory ->
        val allMemories = contextStore?.state?.collectAsStateWithLifecycle()?.value?.memories.orEmpty()
        MemoryNoteDialog(
            memory = memory,
            audioPlayback = audioPlayback,
            onNavigateMemory = { path ->
                resolveMemoryPath(path, allMemories)?.let { selected = it }
            },
            onOpenTranscripts = {
                selected = null
                onOpenTranscripts()
            },
            onInstruct = {
                selected = null
                onInstructMemory(memory)
            },
            onForget = contextStore?.let { { confirmForget = memory } },
            onClose = {
                audioPlayback?.stop()
                selected = null
            },
        )
    }

    confirmForget?.let { memory ->
        GlassDialog(
            onDismiss = { confirmForget = null },
            title = stringResource(R.string.memory_forget_title),
            confirmLabel = stringResource(R.string.memory_forget_action),
            dismissLabel = stringResource(R.string.settings_cancel),
            onConfirm = {
                confirmForget = null
                selected = null
                contextStore?.forgetMemory(memory)
            },
        ) {
            Text(stringResource(R.string.memory_forget_body), color = palette.muted)
        }
    }
}

@Composable
private fun folderDisplayLabel(raw: String): String = when (raw) {
    "root" -> stringResource(R.string.memory_folder_root)
    "projects" -> stringResource(R.string.memory_folder_projects)
    "people" -> stringResource(R.string.memory_folder_people)
    "topics" -> stringResource(R.string.memory_folder_topics)
    "journal" -> stringResource(R.string.memory_folder_journal)
    else -> raw.replace("/", " / ")
}

@Composable
private fun FolderHeaderRow(
    label: String,
    count: Int,
    expanded: Boolean,
    onClick: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Icon(Icons.Outlined.Folder, contentDescription = null, tint = palette.muted, modifier = Modifier.size(18.dp))
        Text(label, style = MoMoType.section, color = palette.ink, modifier = Modifier.weight(1f))
        Text(count.toString(), style = MoMoType.caption, color = palette.muted)
        Icon(
            if (expanded) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
            contentDescription = null,
            tint = palette.muted,
            modifier = Modifier.size(18.dp),
        )
    }
    HorizontalDivider(color = palette.line)
}

@Composable
private fun MemorySearch(query: String, onQueryChange: (String) -> Unit) {
    val palette = LocalMoMoPalette.current
    GlassSurface(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 16.dp, end = 4.dp, top = 4.dp, bottom = 4.dp),
        shape = RoundedCornerShape(50),
        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 10.dp),
    ) {
        Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Filled.Search, contentDescription = null, tint = palette.muted, modifier = Modifier.size(18.dp))
            Spacer(Modifier.size(8.dp))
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
                            Text(stringResource(R.string.memory_search_hint), style = MoMoType.body, color = palette.muted)
                        }
                        inner()
                    }
                },
            )
        }
    }
}

@Composable
private fun MemoryCard(memory: ContextMemory, onClick: () -> Unit) {
    val palette = LocalMoMoPalette.current
    Column(
        modifier = Modifier.fillMaxWidth().clickable(onClick = onClick).padding(vertical = 14.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        memory.path?.takeIf { it.isNotBlank() }?.let { path ->
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Icon(
                    Icons.Outlined.Description,
                    contentDescription = null,
                    tint = palette.muted,
                    modifier = Modifier.size(14.dp),
                )
                Text(
                    text = memoryBreadcrumb(path),
                    style = MoMoType.caption,
                    color = palette.muted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        Text(memory.text, style = MoMoType.body, color = palette.ink, maxLines = 4, overflow = TextOverflow.Ellipsis)
        val metadata = listOfNotNull(
            memory.kind.takeIf { it.isNotBlank() },
            memory.basis.takeIf { it.isNotBlank() },
            if (memory.evidence.isEmpty()) null else stringResource(R.string.memory_evidence_count, memory.evidence.size),
        )
        if (metadata.isNotEmpty()) Text(metadata.joinToString(" · "), style = MoMoType.metadata, color = palette.muted)
    }
    HorizontalDivider(color = palette.line)
}

@Composable
fun MemoryNoteDialog(
    memory: ContextMemory,
    audioPlayback: AudioPlaybackManager? = null,
    onOpenInTab: (() -> Unit)? = null,
    onNavigateMemory: ((String) -> Unit)? = null,
    onOpenTranscripts: (() -> Unit)? = null,
    onInstruct: (() -> Unit)? = null,
    onForget: (() -> Unit)? = null,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current
    var showSource by remember(memory.id) { mutableStateOf(false) }
    val playbackState = if (audioPlayback != null) {
        val v by audioPlayback.state.collectAsStateWithLifecycle()
        v
    } else {
        null
    }
    val title = memory.path?.trim('/')?.substringAfterLast('/')?.removeSuffix(".md")
        ?.takeIf { it.isNotBlank() }
        ?: stringResource(R.string.memory_title)

    Dialog(
        onDismissRequest = onClose,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(palette.canvas)
                .safeDrawingPadding(),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = title,
                        style = MoMoType.subheading,
                        color = palette.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    memory.path?.takeIf { it.isNotBlank() }?.let { path ->
                        Text(
                            text = memoryBreadcrumb(path),
                            style = MoMoType.caption,
                            color = palette.muted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                IconButton(onClick = {
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    cm.setPrimaryClip(ClipData.newPlainText(title, memory.text))
                }) {
                    Icon(Icons.Filled.ContentCopy, contentDescription = stringResource(R.string.chat_copy_message), tint = palette.muted, modifier = Modifier.size(18.dp))
                }
                IconButton(onClick = {
                    val intent = Intent(Intent.ACTION_SEND).apply {
                        type = "text/plain"
                        putExtra(Intent.EXTRA_SUBJECT, title)
                        putExtra(Intent.EXTRA_TEXT, memory.text)
                    }
                    runCatching { context.startActivity(Intent.createChooser(intent, title)) }
                }) {
                    Icon(Icons.Filled.Share, contentDescription = stringResource(R.string.transcripts_share), tint = palette.muted, modifier = Modifier.size(18.dp))
                }
                TextButton(onClick = { showSource = !showSource }) {
                    Text(
                        text = stringResource(if (showSource) R.string.attachment_rendered else R.string.attachment_source),
                        style = MoMoType.caption,
                        color = palette.muted,
                    )
                }
                GlassIconButton(Icons.Filled.Close, stringResource(R.string.chat_dismiss), onClose)
            }
            HorizontalDivider(color = palette.line)
            Box(modifier = Modifier.fillMaxWidth().weight(1f)) {
                if (showSource) {
                    SelectionContainer {
                        Text(
                            text = memory.text,
                            style = MoMoType.body,
                            color = palette.ink,
                            modifier = Modifier
                                .fillMaxSize()
                                .verticalScroll(rememberScrollState())
                                .padding(20.dp),
                        )
                    }
                } else {
                    MarkdownDocumentWebView(
                        markdown = memory.text,
                        onOpenLink = { url ->
                            when (val parsed = parseAgentLink(url)) {
                                is AgentLink.Memory -> onNavigateMemory?.invoke(parsed.path)
                                is AgentLink.Recording -> onOpenTranscripts?.invoke()
                                is AgentLink.Web -> runCatching {
                                    context.startActivity(Intent(Intent.ACTION_VIEW, parsed.url.toUri()))
                                }
                                AgentLink.Unavailable -> Unit
                            }
                        },
                        modifier = Modifier.fillMaxSize(),
                    )
                }
            }
            if (memory.evidence.isNotEmpty()) {
                HorizontalDivider(color = palette.line)
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 180.dp)
                        .verticalScroll(rememberScrollState())
                        .padding(horizontal = 16.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(stringResource(R.string.memory_evidence), style = MoMoType.caption, color = palette.muted)
                    memory.evidence.forEachIndexed { idx, evidence ->
                        val audioKey = "mem:${memory.id}:$idx:${evidence.sourceID}"
                        val isPlaying = playbackState?.playingKey == audioKey && playbackState.isPaused.not()
                        val isLoading = playbackState?.loadingKey == audioKey
                        Surface(
                            color = palette.surface.copy(alpha = 0.7f),
                            shape = RoundedCornerShape(12.dp),
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Text(
                                    text = evidence.quote,
                                    style = MoMoType.metadata,
                                    color = palette.muted,
                                    modifier = Modifier.weight(1f),
                                )
                                if (audioPlayback != null && evidence.sourceID.isNotBlank()) {
                                    IconButton(
                                        onClick = {
                                            audioPlayback.togglePlay(
                                                key = audioKey,
                                                sourceID = evidence.sourceID,
                                                recordedAt = evidence.recordedAt,
                                                endAt = evidence.recordedAt?.plus(12.0),
                                                label = title,
                                            )
                                        },
                                        modifier = Modifier.size(28.dp),
                                    ) {
                                        when {
                                            isLoading -> CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 1.5.dp, color = palette.muted)
                                            isPlaying -> Icon(Icons.Filled.Pause, stringResource(R.string.transcripts_audio_stop), tint = palette.ink, modifier = Modifier.size(16.dp))
                                            else -> Icon(Icons.Filled.PlayArrow, stringResource(R.string.transcripts_audio_play), tint = palette.muted, modifier = Modifier.size(16.dp))
                                        }
                                    }
                                }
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
            if (onOpenInTab != null || onInstruct != null || onForget != null) {
                HorizontalDivider(color = palette.line)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 12.dp, vertical = 6.dp),
                    horizontalArrangement = Arrangement.SpaceEvenly,
                ) {
                    if (onOpenInTab != null) {
                        TextButton(onClick = onOpenInTab) {
                            Text(stringResource(R.string.link_open_memory))
                        }
                    }
                    if (onInstruct != null) {
                        TextButton(onClick = onInstruct) {
                            Text(stringResource(R.string.memory_instruct_edit))
                        }
                    }
                    if (onForget != null) {
                        TextButton(onClick = onForget) {
                            Text(stringResource(R.string.memory_forget_action), color = palette.failure)
                        }
                    }
                }
            }
        }
    }
}

private fun memoryBreadcrumb(path: String): String =
    path.trim('/').removeSuffix(".md").replace("/", " / ")
