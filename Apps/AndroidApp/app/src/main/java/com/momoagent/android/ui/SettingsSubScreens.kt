package com.momoagent.android.ui

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.DeleteOutline
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.momoagent.android.R
import com.momoagent.android.data.MacSpeechSettings
import com.momoagent.android.data.TranscriptionStatusResponse
import com.momoagent.android.data.VoiceprintProfile
import android.content.ActivityNotFoundException
import androidx.lifecycle.viewmodel.compose.viewModel as settingsViewModel
import java.text.DateFormat
import java.util.Date
import java.util.Locale
@Composable
internal fun SubSettingsTopBar(
    title: String,
    onBack: () -> Unit,
    trailing: (@Composable () -> Unit)? = null,
) {
    val palette = LocalMoMoPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .statusBarsPadding()
            .padding(horizontal = 8.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(onClick = onBack) {
            Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.chat_task_back), tint = palette.ink)
        }
        Text(title, style = MoMoType.title, color = palette.ink, modifier = Modifier.weight(1f))
        trailing?.invoke()
    }
}

/** Mac CoreML Transcription Settings (`GET/PATCH /context/v1/speech/settings`). */
@Composable
fun MacSpeechSettingsScreen(
    viewModel: AppViewModel,
    onBack: () -> Unit,
) {
    BackHandler(onBack = onBack)
    val palette = LocalMoMoPalette.current
    val scope = rememberCoroutineScope()
    val requests = remember(viewModel, scope) { SettingsRequests(viewModel, scope) }
    val saved = viewModel.storedPairing
    var loading by remember { mutableStateOf(true) }
    val context = LocalContext.current
    var saving by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var status by remember { mutableStateOf<TranscriptionStatusResponse?>(null) }
    var settings by remember { mutableStateOf<MacSpeechSettings?>(null) }
    var hotwordsText by remember { mutableStateOf("") }

    fun reload() {
        if (saving) return
        loading = true
        error = null
        requests.launch({ error = context.getString(it); loading = false }) {
            val st = speech()
            status = st
            settings = st.settings
            hotwordsText = st.settings.customHotwords.joinToString(", ")
            loading = false
        }
    }

    fun applySettings(next: MacSpeechSettings) {
        if (saving || loading) return
        saving = true
        error = null
        requests.launch({
            error = context.getString(it)
            settings = status?.settings
            saving = false
        }) {
            val updated = save(next)
            status = status?.copy(settings = updated)
            settings = updated
            hotwordsText = updated.customHotwords.joinToString(", ")
            saving = false
        }
    }

    LaunchedEffect(saved?.credential) { reload() }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .navigationBarsPadding(),
    ) {
        SubSettingsTopBar(
            title = stringResource(R.string.settings_mac_speech),
            onBack = onBack,
            trailing = {
                IconButton(onClick = ::reload, enabled = !loading && !saving) {
                    Icon(Icons.Filled.Refresh, contentDescription = stringResource(R.string.memory_refresh), tint = palette.ink)
                }
            },
        )
        Column(
            modifier = Modifier
                .fillMaxSize()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            if (loading && settings == null) {
                Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.muted)
                }
            } else {
                error?.let { msg ->
                    Text(msg, style = MoMoType.caption, color = palette.failure)
                }
                status?.let { st ->
                    Surface(color = palette.surface, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(stringResource(R.string.speech_engine_status), style = MoMoType.section, color = palette.muted)
                            Text(
                                text = stringResource(
                                    R.string.speech_queue_summary,
                                    st.queue.pending + st.queue.processing,
                                    st.queue.done,
                                    st.queue.failed,
                                ),
                                style = MoMoType.body,
                                color = palette.ink,
                            )
                            Text(
                                text = stringResource(R.string.speech_storage_summary, String.format(Locale.US, "%.1f MB", st.storage.totalMb), st.storage.chunkCount),
                                style = MoMoType.caption,
                                color = palette.muted,
                            )
                        }
                    }
                }
                settings?.let { cfg ->
                    Surface(color = palette.surface, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                                Text(stringResource(R.string.speech_auto_transcribe), style = MoMoType.menu, color = palette.ink, modifier = Modifier.weight(1f))
                                Switch(
                                    checked = !cfg.paused,
                                    enabled = !saving && !loading,
                                    onCheckedChange = { applySettings(cfg.copy(paused = !it)) },
                                )
                            }
                            HorizontalDivider(color = palette.line)
                            Text(stringResource(R.string.speech_language), style = MoMoType.caption, color = palette.muted)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                listOf("auto" to "Auto", "zh" to "中文", "en" to "English", "ja" to "日本語", "ko" to "한국어").forEach { (code, label) ->
                                    FilterChip(
                                        enabled = !saving && !loading,
                                        selected = cfg.languageHint == code,
                                        onClick = { applySettings(cfg.copy(languageHint = code)) },
                                        label = { Text(label, style = MoMoType.caption) },
                                    )
                                }
                            }
                            HorizontalDivider(color = palette.line)
                            Text(stringResource(R.string.speech_hotwords), style = MoMoType.caption, color = palette.muted)
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                OutlinedTextField(
                                    value = hotwordsText,
                                    onValueChange = { hotwordsText = it },
                                    placeholder = { Text(stringResource(R.string.speech_hotwords_hint)) },
                                    singleLine = true,
                                    modifier = Modifier.weight(1f),
                                )
                                Button(
                                    onClick = {
                                        val words = hotwordsText.split(',', '，').map { it.trim() }.filter { it.isNotEmpty() }
                                        applySettings(cfg.copy(customHotwords = words))
                                    },
                                    enabled = !saving && !loading,
                                ) {
                                    Text(stringResource(R.string.manual_save))
                                }
                            }
                            HorizontalDivider(color = palette.line)
                            Text(stringResource(R.string.speech_retention), style = MoMoType.caption, color = palette.muted)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                listOf(7, 30, 90, 365, 0).forEach { days ->
                                    val label = if (days == 0) {
                                        stringResource(R.string.speech_retention_forever)
                                    } else {
                                        stringResource(R.string.speech_retention_days, days)
                                    }
                                    FilterChip(
                                        enabled = !saving && !loading,
                                        selected = cfg.audioRetentionDays == days,
                                        onClick = { applySettings(cfg.copy(audioRetentionDays = days)) },
                                        label = { Text(label, style = MoMoType.caption) },
                                    )
                                }
                            }
                            HorizontalDivider(color = palette.line)
                            Text(
                                text = stringResource(R.string.speech_vad_threshold, String.format(Locale.US, "%.2f", cfg.vadThreshold)),
                                style = MoMoType.caption,
                                color = palette.muted,
                            )
                            Slider(
                                enabled = !saving && !loading,
                                value = cfg.vadThreshold.toFloat().coerceIn(0.15f, 0.85f),
                                onValueChange = { settings = cfg.copy(vadThreshold = it.toDouble()) },
                                onValueChangeFinished = { settings?.let(::applySettings) },
                                valueRange = 0.15f..0.85f,
                            )
                            Text(
                                text = stringResource(R.string.speech_speaker_threshold, String.format(Locale.US, "%.2f", cfg.speakerLockThreshold)),
                                style = MoMoType.caption,
                                color = palette.muted,
                            )
                            Slider(
                                enabled = !saving && !loading,
                                value = cfg.speakerLockThreshold.toFloat().coerceIn(0.40f, 0.80f),
                                onValueChange = { settings = cfg.copy(speakerLockThreshold = it.toDouble()) },
                                onValueChangeFinished = { settings?.let(::applySettings) },
                                valueRange = 0.40f..0.80f,
                            )
                        }
                    }
                }
            }
            Spacer(Modifier.height(20.dp))
        }
    }
}

/** Voiceprints & Speaker Roster Management (`GET/POST/PATCH/DELETE /context/v1/voiceprints/...`). */
@Composable
fun SpeakerProfilesScreen(
    viewModel: AppViewModel,
    onBack: () -> Unit,
) {
    BackHandler(onBack = onBack)
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val requests = remember(viewModel, scope) { SettingsRequests(viewModel, scope) }
    val saved = viewModel.storedPairing
    val playback = viewModel.audioPlayback
    val playbackState = if (playback != null) {
        val v by playback.state.collectAsStateWithLifecycle()
        v
    } else {
        null
    }

    var loading by remember { mutableStateOf(true) }
    var profiles by remember { mutableStateOf<List<VoiceprintProfile>>(emptyList()) }
    var selected by remember { mutableStateOf<VoiceprintProfile?>(null) }
    var showCreate by rememberSaveable { mutableStateOf(false) }
    var newName by rememberSaveable { mutableStateOf("") }
    var newIsOwner by rememberSaveable { mutableStateOf(false) }
    var busyMessage by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var recordingForProfileID by remember { mutableStateOf<String?>(null) }
    var starting by remember { mutableStateOf(false) }

    DisposableEffect(requests) {
        onDispose {
            requests.cancelSample()
            playback?.stop()
        }
    }

    fun reload() {
        loading = true
        error = null
        requests.launch({ error = context.getString(it); loading = false }) {
            val list = requests.profiles()
            profiles = list
            selected = selected?.let { cur -> list.firstOrNull { it.id == cur.id } }
            loading = false
        }
    }

    fun finishSampleRecording(profileID: String) {
        recordingForProfileID = null
        busyMessage = context.getString(R.string.speakers_enrolling)
        error = null
        requests.launch({ error = context.getString(it); busyMessage = null }) {
            val enrolled = enroll(profileID)
            if (enrolled == null) {
                error = context.getString(R.string.chat_voice_too_short)
                busyMessage = null
            } else {
                if (selected?.id == profileID) selected = enrolled
                busyMessage = context.getString(R.string.speakers_enrolled_ok)
                reload()
            }
        }
    }

    val micPermLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (!granted) error = context.getString(R.string.chat_voice_permission_denied)
    }

    LaunchedEffect(saved?.credential) { reload() }

    Column(modifier = Modifier.fillMaxSize().navigationBarsPadding()) {
        SubSettingsTopBar(
            title = selected?.name ?: stringResource(R.string.settings_speakers),
            onBack = {
                if (selected != null) {
                    requests.cancelSample()
                    recordingForProfileID = null
                    selected = null
                } else {
                    onBack()
                }
            },
            trailing = {
                if (selected == null) {
                    IconButton(onClick = { showCreate = true }) {
                        Icon(Icons.Filled.Add, contentDescription = stringResource(R.string.speakers_add), tint = palette.ink)
                    }
                }
            },
        )
        Column(
            modifier = Modifier
                .fillMaxSize()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            error?.let { Text(it, style = MoMoType.caption, color = palette.failure) }
            busyMessage?.let { Text(it, style = MoMoType.caption, color = palette.muted) }

            val active = selected
            if (active != null) {
                Surface(color = palette.surface, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth()) {
                    Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text(
                            text = stringResource(
                                R.string.speakers_profile_stats,
                                active.sampleCount,
                                String.format(Locale.US, "%.1fs", active.totalCleanSeconds),
                            ),
                            style = MoMoType.metadata,
                            color = palette.muted,
                        )
                        val isRec = recordingForProfileID == active.id
                        Button(
                            enabled = !starting,
                            onClick = {
                                if (isRec) {
                                    finishSampleRecording(active.id)
                                } else {
                                    val granted = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) ==
                                        PackageManager.PERMISSION_GRANTED
                                    if (!granted) {
                                        micPermLauncher.launch(Manifest.permission.RECORD_AUDIO)
                                    } else {
                                        starting = true
                                        requests.launch({ error = context.getString(R.string.chat_voice_failed); starting = false }) {
                                            startSample {
                                                if (recordingForProfileID == active.id) finishSampleRecording(active.id)
                                            }
                                            starting = false
                                            if (selected?.id == active.id) recordingForProfileID = active.id else cancelSample()
                                        }
                                    }
                                }
                            },
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Icon(if (isRec) Icons.Filled.Stop else Icons.Filled.Mic, null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(8.dp))
                            Text(
                                stringResource(
                                    if (isRec) R.string.speakers_stop_record_sample
                                    else R.string.speakers_record_sample,
                                ),
                            )
                        }
                        if (active.samples.isNotEmpty()) {
                            HorizontalDivider(color = palette.line)
                            active.samples.forEach { sample ->
                                val key = "vp:${active.id}:${sample.id}"
                                val isPlaying = playbackState?.playingKey == key && playbackState.isPaused.not()
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    Column(Modifier.weight(1f)) {
                                        Text(
                                            text = "${String.format(Locale.US, "%.1fs", sample.cleanSeconds)} · ${sample.sourceDevice.ifBlank { sample.sourceKind }}",
                                            style = MoMoType.body,
                                            color = palette.ink,
                                        )
                                        Text(
                                            text = DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT)
                                                .format(Date((sample.createdAt * 1_000).toLong())),
                                            style = MoMoType.caption,
                                            color = palette.muted,
                                        )
                                    }
                                    if (sample.hasClip && playback != null && saved != null) {
                                        IconButton(onClick = {
                                            playback.togglePlayBytes(key, active.name) {
                                                requests.sampleAudio(active.id, sample.id)
                                            }
                                        }) {
                                            Icon(
                                                if (isPlaying) Icons.Filled.Pause else Icons.Filled.PlayArrow,
                                                contentDescription = stringResource(R.string.transcripts_audio_play),
                                                tint = palette.ink,
                                            )
                                        }
                                    }
                                    IconButton(onClick = {
                                        requests.launch({ error = context.getString(it) }) {
                                            deleteSample(active.id, sample.id)
                                            reload()
                                        }
                                    }) {
                                        Icon(Icons.Filled.DeleteOutline, null, tint = palette.failure)
                                    }
                                }
                            }
                        }
                        if (!active.isOwner) {
                            HorizontalDivider(color = palette.line)
                            TextButton(onClick = {
                                requests.launch({ error = context.getString(it) }) {
                                    deleteProfile(active.id)
                                    cancelSample()
                                    recordingForProfileID = null
                                    selected = null
                                    reload()
                                }
                            }) {
                                Text(stringResource(R.string.speakers_delete_profile), color = palette.failure)
                            }
                        }
                    }
                }
            } else if (loading && profiles.isEmpty()) {
                Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.muted)
                }
            } else {
                OutlinedButton(
                    onClick = {
                        busyMessage = context.getString(R.string.speakers_rematching)
                        error = null
                        requests.launch({ error = context.getString(it); busyMessage = null }) {
                            busyMessage = context.getString(R.string.speakers_rematch_done, rematch())
                        }
                    },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(stringResource(R.string.speakers_rematch_all))
                }
                if (profiles.isEmpty()) {
                    Text(stringResource(R.string.speakers_empty), style = MoMoType.body, color = palette.muted)
                } else {
                    Surface(color = palette.surface, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth()) {
                        Column(Modifier.fillMaxWidth()) {
                            profiles.forEachIndexed { idx, profile ->
                                if (idx > 0) HorizontalDivider(color = palette.line, modifier = Modifier.padding(start = 16.dp))
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clickable { selected = profile }
                                        .padding(horizontal = 16.dp, vertical = 14.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Column(Modifier.weight(1f)) {
                                        Text(
                                            text = if (profile.isOwner) "${profile.name} · ${stringResource(R.string.transcripts_speaker_me)}" else profile.name,
                                            style = MoMoType.menu,
                                            color = palette.ink,
                                        )
                                        Text(
                                            text = stringResource(
                                                R.string.speakers_profile_stats,
                                                profile.sampleCount,
                                                String.format(Locale.US, "%.1fs", profile.totalCleanSeconds),
                                            ),
                                            style = MoMoType.caption,
                                            color = palette.muted,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Spacer(Modifier.height(20.dp))
        }
    }

    if (showCreate) {
        GlassDialog(
            onDismiss = { showCreate = false },
            title = stringResource(R.string.speakers_add),
            confirmLabel = stringResource(R.string.manual_save),
            dismissLabel = stringResource(R.string.settings_cancel),
            onConfirm = {
                val trimmed = newName.trim()
                if (trimmed.isEmpty()) return@GlassDialog
                showCreate = false
                requests.launch({ error = context.getString(it) }) {
                    selected = create(trimmed, newIsOwner)
                    newName = ""
                    newIsOwner = false
                    reload()
                }
            },
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                OutlinedTextField(
                    value = newName,
                    onValueChange = { newName = it },
                    placeholder = { Text(stringResource(R.string.speaker_new_name_hint)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                    Text(stringResource(R.string.speakers_mark_owner), style = MoMoType.metadata, color = palette.ink, modifier = Modifier.weight(1f))
                    Switch(checked = newIsOwner, onCheckedChange = { newIsOwner = it })
                }
            }
        }
    }
}

/** Connectors Screen: Email (Gmail / Outlook via Composio) & Feishu (`GET/POST /context/v1/connectors/...`). */
@Composable
fun ConnectorsScreen(
    viewModel: AppViewModel,
    onBack: () -> Unit,
) {
    BackHandler(onBack = onBack)
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current
    val connectors = settingsViewModel { ConnectorSettings(viewModel) }
    val snapshot = connectors.snapshot
    val busy = connectors.busy
    var showKeyDialog by rememberSaveable { mutableStateOf(false) }
    var apiKeyInput by remember { mutableStateOf("") }

    LaunchedEffect(viewModel.storedPairing?.credential) { connectors.reload() }
    LaunchedEffect(connectors.authorizationUrl) {
        val url = connectors.authorizationUrl ?: return@LaunchedEffect
        val opened = try {
            context.startActivity(Intent(Intent.ACTION_VIEW, url.toUri()))
            true
        } catch (_: ActivityNotFoundException) {
            false
        } catch (_: SecurityException) {
            false
        }
        connectors.browserOpened(opened)
    }

    Column(modifier = Modifier.fillMaxSize().navigationBarsPadding()) {
        SubSettingsTopBar(
            title = stringResource(R.string.settings_connectors),
            onBack = onBack,
            trailing = {
                IconButton(onClick = connectors::reload, enabled = !busy) {
                    Icon(Icons.Filled.Refresh, contentDescription = stringResource(R.string.memory_refresh), tint = palette.ink)
                }
            },
        )
        Column(
            modifier = Modifier
                .fillMaxSize()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            connectors.error?.let { Text(stringResource(it), style = MoMoType.caption, color = palette.failure) }
            connectors.notice?.let { Text(stringResource(it), style = MoMoType.caption, color = palette.muted) }
            if (busy && snapshot == null) {
                Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.muted)
                }
            } else {
                val email = snapshot?.connectors?.email
                val feishu = snapshot?.connectors?.feishu
                if (email != null) {
                    Surface(color = palette.surface, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(stringResource(R.string.connectors_email), style = MoMoType.section, color = palette.ink)
                            Text(
                                text = when {
                                    email.connected -> "${email.accountLabel.ifBlank { email.provider }} · ${stringResource(R.string.connectors_items, email.itemCount)}"
                                    email.pending -> stringResource(R.string.connectors_pending)
                                    else -> stringResource(R.string.connectors_not_connected)
                                },
                                style = MoMoType.metadata,
                                color = palette.muted,
                            )
                            email.lastError?.takeIf { it.isNotBlank() }?.let {
                                Text(stringResource(R.string.task_hint_failed), style = MoMoType.caption, color = palette.failure)
                            }
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                if (!email.hasApiKey) {
                                    Button(onClick = { showKeyDialog = true }, enabled = !busy) {
                                        Text(stringResource(R.string.connectors_set_api_key))
                                    }
                                } else if (!email.connected) {
                                    Button(onClick = { connectors.startOAuth("gmail") }, enabled = !busy) {
                                        Text("Gmail")
                                    }
                                    OutlinedButton(onClick = { connectors.startOAuth("outlook") }, enabled = !busy) {
                                        Text("Outlook")
                                    }
                                    TextButton(onClick = { showKeyDialog = true }, enabled = !busy) {
                                        Text(stringResource(R.string.connectors_replace_key))
                                    }
                                } else {
                                    Button(
                                        onClick = { connectors.sync("email") },
                                        enabled = !busy,
                                    ) {
                                        Text(stringResource(R.string.connectors_sync_now))
                                    }
                                    TextButton(
                                        onClick = { connectors.disconnect("email") },
                                        enabled = !busy,
                                    ) {
                                        Text(stringResource(R.string.connectors_disconnect), color = palette.failure)
                                    }
                                }
                            }
                        }
                    }
                }
                if (feishu != null) {
                    Surface(color = palette.surface, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth()) {
                        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(stringResource(R.string.connectors_feishu), style = MoMoType.section, color = palette.ink)
                            Text(
                                text = if (feishu.connected) {
                                    "${feishu.accountLabel.ifBlank { feishu.domain }} · ${stringResource(R.string.connectors_items, feishu.itemCount)}"
                                } else {
                                    stringResource(R.string.connectors_not_connected)
                                },
                                style = MoMoType.metadata,
                                color = palette.muted,
                            )
                            feishu.lastError?.takeIf { it.isNotBlank() }?.let {
                                Text(stringResource(R.string.task_hint_failed), style = MoMoType.caption, color = palette.failure)
                            }
                            if (feishu.connected) {
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Button(
                                        onClick = { connectors.sync("feishu") },
                                        enabled = !busy,
                                    ) {
                                        Text(stringResource(R.string.connectors_sync_now))
                                    }
                                    TextButton(
                                        onClick = { connectors.disconnect("feishu") },
                                        enabled = !busy,
                                    ) {
                                        Text(stringResource(R.string.connectors_disconnect), color = palette.failure)
                                    }
                                }
                            } else {
                                Text(stringResource(R.string.connectors_feishu_mac_hint), style = MoMoType.caption, color = palette.muted)
                            }
                        }
                    }
                }
            }
        }
    }

    if (showKeyDialog) {
        GlassDialog(
            onDismiss = { showKeyDialog = false; apiKeyInput = "" },
            title = stringResource(R.string.connectors_set_api_key),
            confirmLabel = stringResource(R.string.manual_save),
            dismissLabel = stringResource(R.string.settings_cancel),
            onConfirm = {
                val key = apiKeyInput.trim()
                if (key.isEmpty()) return@GlassDialog
                showKeyDialog = false
                apiKeyInput = ""
                connectors.updateKey(key)
            },
        ) {
            OutlinedTextField(
                value = apiKeyInput,
                visualTransformation = androidx.compose.ui.text.input.PasswordVisualTransformation(),
                onValueChange = { apiKeyInput = it },
                placeholder = { Text("Composio API Key") },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
}

/** Local Storage Breakdown (`StorageUsageView.swift` counterpart). */
@Composable
fun StorageUsageScreen(
    viewModel: AppViewModel,
    onBack: () -> Unit,
) {
    BackHandler(onBack = onBack)
    val palette = LocalMoMoPalette.current
    val scope = rememberCoroutineScope()
    val requests = remember(viewModel, scope) { SettingsRequests(viewModel, scope) }
    var stats by remember { mutableStateOf<AppViewModel.LocalStorageStats?>(null) }
    var error by remember { mutableStateOf<Int?>(null) }

    fun refresh() {
        error = null
        requests.launch({ error = it }) { stats = storage() }
    }

    LaunchedEffect(Unit) { refresh() }

    Column(modifier = Modifier.fillMaxSize().navigationBarsPadding()) {
        SubSettingsTopBar(
            title = stringResource(R.string.settings_storage),
            onBack = onBack,
            trailing = {
                IconButton(onClick = ::refresh) {
                    Icon(Icons.Filled.Refresh, contentDescription = stringResource(R.string.memory_refresh), tint = palette.ink)
                }
            },
        )
        Column(
            modifier = Modifier
                .fillMaxSize()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            val s = stats
            val failure = error
            if (failure != null) {
                Text(stringResource(failure), style = MoMoType.caption, color = palette.failure)
            } else if (s == null) {
                Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.muted)
                }
            } else {
                Surface(color = palette.surface, shape = RoundedCornerShape(14.dp), modifier = Modifier.fillMaxWidth()) {
                    Column(Modifier.fillMaxWidth()) {
                        StorageRow(stringResource(R.string.storage_recordings), formatBytes(s.recordingsBytes))
                        HorizontalDivider(Modifier.padding(start = 16.dp), color = palette.line, thickness = 0.75.dp)
                        StorageRow(stringResource(R.string.storage_cache), formatBytes(s.cacheBytes))
                        HorizontalDivider(Modifier.padding(start = 16.dp), color = palette.line, thickness = 0.75.dp)
                        StorageRow(stringResource(R.string.storage_ledger), formatBytes(s.ledgerBytes))
                        HorizontalDivider(Modifier.padding(start = 16.dp), color = palette.line, thickness = 0.75.dp)
                        StorageRow(stringResource(R.string.storage_total), formatBytes(s.totalAppBytes))
                        HorizontalDivider(Modifier.padding(start = 16.dp), color = palette.line, thickness = 0.75.dp)
                        StorageRow(stringResource(R.string.storage_device_free), formatBytes(s.freeDeviceBytes))
                    }
                }
                Text(
                    text = stringResource(R.string.storage_policy_note),
                    style = MoMoType.caption,
                    color = palette.muted,
                    modifier = Modifier.padding(horizontal = 4.dp),
                )
            }
        }
    }
}

@Composable
private fun StorageRow(label: String, value: String) {
    val palette = LocalMoMoPalette.current
    Row(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(label, style = MoMoType.menu, color = palette.ink)
        Spacer(Modifier.weight(1f))
        Text(value, style = MoMoType.metadata, color = palette.muted)
    }
}

private fun formatBytes(bytes: Long): String = when {
    bytes >= 1_073_741_824L -> String.format(Locale.US, "%.2f GB", bytes / 1_073_741_824.0)
    bytes >= 1_048_576L -> String.format(Locale.US, "%.1f MB", bytes / 1_048_576.0)
    bytes >= 1_024L -> String.format(Locale.US, "%.1f KB", bytes / 1_024.0)
    else -> "$bytes B"
}
