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
import com.momoagent.android.data.ConnectorsStatusSnapshot
import com.momoagent.android.data.MacSpeechSettings
import com.momoagent.android.data.TranscriptionStatusResponse
import com.momoagent.android.data.VoiceprintProfile
import com.momoagent.android.remote.VoiceDictationRecorder
import java.text.DateFormat
import java.util.Date
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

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
    val saved = viewModel.storedPairing
    var loading by remember { mutableStateOf(true) }
    var saving by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var status by remember { mutableStateOf<TranscriptionStatusResponse?>(null) }
    var settings by remember { mutableStateOf<MacSpeechSettings?>(null) }
    var hotwordsText by remember { mutableStateOf("") }

    fun reload() {
        val pair = saved ?: return
        loading = true
        error = null
        scope.launch {
            try {
                val (st, cfg) = withContext(Dispatchers.IO) {
                    val s = runCatching { viewModel.api.transcriptionStatus(pair.connection, pair.credential) }.getOrNull()
                    val c = viewModel.api.speechSettings(pair.connection, pair.credential)
                    s to c
                }
                status = st
                settings = cfg
                hotwordsText = cfg.customHotwords.joinToString(", ")
                loading = false
            } catch (e: Exception) {
                error = e.message
                loading = false
            }
        }
    }

    fun applySettings(next: MacSpeechSettings) {
        val pair = saved ?: return
        saving = true
        error = null
        settings = next
        scope.launch {
            try {
                val updated = withContext(Dispatchers.IO) {
                    viewModel.api.updateSpeechSettings(pair.connection, pair.credential, next)
                }
                settings = updated
                hotwordsText = updated.customHotwords.joinToString(", ")
            } catch (e: Exception) {
                error = e.message
            } finally {
                saving = false
            }
        }
    }

    LaunchedEffect(saved) { reload() }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .navigationBarsPadding(),
    ) {
        SubSettingsTopBar(
            title = stringResource(R.string.settings_mac_speech),
            onBack = onBack,
            trailing = {
                IconButton(onClick = ::reload) {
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
                                    enabled = !saving,
                                    onCheckedChange = { applySettings(cfg.copy(paused = !it)) },
                                )
                            }
                            HorizontalDivider(color = palette.line)
                            Text(stringResource(R.string.speech_language), style = MoMoType.caption, color = palette.muted)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                listOf("auto" to "Auto", "zh" to "中文", "en" to "English", "ja" to "日本語", "ko" to "한국어").forEach { (code, label) ->
                                    FilterChip(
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
                                    enabled = !saving,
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
    val recorder = remember(context) { VoiceDictationRecorder(context) }

    DisposableEffect(recorder) {
        onDispose {
            recorder.cancel()
            playback?.stop()
        }
    }

    fun reload() {
        val pair = saved ?: return
        loading = true
        error = null
        scope.launch {
            try {
                val list = withContext(Dispatchers.IO) {
                    viewModel.api.voiceprintProfiles(pair.connection, pair.credential, compact = false)
                }
                profiles = list
                selected = selected?.let { cur -> list.firstOrNull { it.id == cur.id } }
                loading = false
            } catch (e: Exception) {
                error = e.message
                loading = false
            }
        }
    }

    fun finishSampleRecording(profileID: String) {
        val pair = saved ?: return
        val bytes = recorder.stopAndReadBytes()
        recordingForProfileID = null
        if (bytes == null || bytes.isEmpty()) {
            error = context.getString(R.string.chat_voice_too_short)
            return
        }
        busyMessage = context.getString(R.string.speakers_enrolling)
        error = null
        scope.launch {
            try {
                val enrolled = withContext(Dispatchers.IO) {
                    viewModel.api.enrollVoiceprintSample(pair.connection, pair.credential, profileID, bytes)
                }
                selected = enrolled.profile
                busyMessage = context.getString(R.string.speakers_enrolled_ok)
                reload()
            } catch (e: Exception) {
                error = e.message
                busyMessage = null
            }
        }
    }

    val micPermLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (!granted) error = context.getString(R.string.chat_voice_permission_denied)
    }

    LaunchedEffect(saved) { reload() }

    Column(modifier = Modifier.fillMaxSize().navigationBarsPadding()) {
        SubSettingsTopBar(
            title = selected?.name ?: stringResource(R.string.settings_speakers),
            onBack = {
                if (selected != null) {
                    recorder.cancel()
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
                            onClick = {
                                if (isRec) {
                                    finishSampleRecording(active.id)
                                } else {
                                    val granted = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) ==
                                        PackageManager.PERMISSION_GRANTED
                                    if (!granted) {
                                        micPermLauncher.launch(Manifest.permission.RECORD_AUDIO)
                                    } else {
                                        runCatching {
                                            recorder.start(onMaxDurationReached = {
                                                scope.launch {
                                                    if (recordingForProfileID == active.id) finishSampleRecording(active.id)
                                                }
                                            })
                                            recordingForProfileID = active.id
                                        }.onFailure { error = it.message }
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
                                                viewModel.api.downloadVoiceprintSampleAudio(
                                                    saved.connection,
                                                    saved.credential,
                                                    active.id,
                                                    sample.id,
                                                )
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
                                        val pair = saved ?: return@IconButton
                                        scope.launch {
                                            runCatching {
                                                withContext(Dispatchers.IO) {
                                                    viewModel.api.deleteVoiceprintSample(pair.connection, pair.credential, active.id, sample.id)
                                                }
                                                reload()
                                            }.onFailure { error = it.message }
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
                                val pair = saved ?: return@TextButton
                                scope.launch {
                                    runCatching {
                                        withContext(Dispatchers.IO) {
                                            viewModel.api.deleteVoiceprintProfile(pair.connection, pair.credential, active.id)
                                        }
                                        selected = null
                                        reload()
                                    }.onFailure { error = it.message }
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
                        val pair = saved ?: return@OutlinedButton
                        busyMessage = context.getString(R.string.speakers_rematching)
                        error = null
                        scope.launch {
                            try {
                                val summary = withContext(Dispatchers.IO) {
                                    viewModel.api.rematchVoiceprints(pair.connection, pair.credential)
                                }
                                busyMessage = context.getString(R.string.speakers_rematch_done, summary.updatedSpans)
                                viewModel.contextStore?.loadSources()
                            } catch (e: Exception) {
                                error = e.message
                                busyMessage = null
                            }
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
                val pair = saved ?: return@GlassDialog
                val trimmed = newName.trim()
                if (trimmed.isEmpty()) return@GlassDialog
                showCreate = false
                scope.launch {
                    try {
                        val created = withContext(Dispatchers.IO) {
                            viewModel.api.createVoiceprintProfile(pair.connection, pair.credential, name = trimmed, isOwner = newIsOwner)
                        }
                        newName = ""
                        newIsOwner = false
                        selected = created
                        reload()
                    } catch (e: Exception) {
                        error = e.message
                    }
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
    val scope = rememberCoroutineScope()
    val saved = viewModel.storedPairing
    var loading by remember { mutableStateOf(true) }
    var snapshot by remember { mutableStateOf<ConnectorsStatusSnapshot?>(null) }
    var busy by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var showKeyDialog by rememberSaveable { mutableStateOf(false) }
    var apiKeyInput by rememberSaveable { mutableStateOf("") }

    fun reload() {
        val pair = saved ?: return
        loading = true
        error = null
        scope.launch {
            try {
                val res = withContext(Dispatchers.IO) {
                    viewModel.api.connectorsStatus(pair.connection, pair.credential)
                }
                snapshot = res
                loading = false
            } catch (e: Exception) {
                error = e.message
                loading = false
            }
        }
    }

    fun startOAuth(provider: String) {
        val pair = saved ?: return
        busy = true
        error = null
        scope.launch {
            try {
                val authUrl = withContext(Dispatchers.IO) {
                    viewModel.api.startEmailConnectorOAuth(pair.connection, pair.credential, provider)
                }
                if (authUrl.isNotBlank()) {
                    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, authUrl.toUri())) }
                    notice = context.getString(R.string.connectors_oauth_opened)
                    repeat(12) {
                        delay(4_000L)
                        val check = runCatching {
                            withContext(Dispatchers.IO) { viewModel.api.checkEmailConnectorOAuth(pair.connection, pair.credential) }
                        }.getOrNull()
                        if (check != null && check.connected) {
                            notice = context.getString(R.string.connectors_connected)
                            reload()
                            return@launch
                        }
                    }
                }
            } catch (e: Exception) {
                error = e.message
            } finally {
                busy = false
            }
        }
    }

    LaunchedEffect(saved) { reload() }

    Column(modifier = Modifier.fillMaxSize().navigationBarsPadding()) {
        SubSettingsTopBar(
            title = stringResource(R.string.settings_connectors),
            onBack = onBack,
            trailing = {
                IconButton(onClick = ::reload) {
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
            error?.let { Text(it, style = MoMoType.caption, color = palette.failure) }
            notice?.let { Text(it, style = MoMoType.caption, color = palette.muted) }
            if (loading && snapshot == null) {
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
                                Text(it, style = MoMoType.caption, color = palette.failure)
                            }
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                if (!email.hasApiKey) {
                                    Button(onClick = { showKeyDialog = true }, enabled = !busy) {
                                        Text(stringResource(R.string.connectors_set_api_key))
                                    }
                                } else if (!email.connected) {
                                    Button(onClick = { startOAuth("gmail") }, enabled = !busy) {
                                        Text("Gmail")
                                    }
                                    OutlinedButton(onClick = { startOAuth("outlook") }, enabled = !busy) {
                                        Text("Outlook")
                                    }
                                    TextButton(onClick = { showKeyDialog = true }, enabled = !busy) {
                                        Text(stringResource(R.string.connectors_replace_key))
                                    }
                                } else {
                                    Button(
                                        onClick = {
                                            val pair = saved ?: return@Button
                                            busy = true
                                            scope.launch {
                                                try {
                                                    val err = withContext(Dispatchers.IO) {
                                                        viewModel.api.syncConnector(pair.connection, pair.credential, "email")
                                                    }
                                                    if (!err.isNullOrBlank()) error = err else notice = context.getString(R.string.connectors_synced)
                                                    reload()
                                                } catch (e: Exception) {
                                                    error = e.message
                                                } finally {
                                                    busy = false
                                                }
                                            }
                                        },
                                        enabled = !busy,
                                    ) {
                                        Text(stringResource(R.string.connectors_sync_now))
                                    }
                                    TextButton(
                                        onClick = {
                                            val pair = saved ?: return@TextButton
                                            busy = true
                                            scope.launch {
                                                runCatching {
                                                    withContext(Dispatchers.IO) {
                                                        viewModel.api.disconnectConnector(pair.connection, pair.credential, "email")
                                                    }
                                                    reload()
                                                }.onFailure { error = it.message }
                                                busy = false
                                            }
                                        },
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
                                Text(it, style = MoMoType.caption, color = palette.failure)
                            }
                            if (feishu.connected) {
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Button(
                                        onClick = {
                                            val pair = saved ?: return@Button
                                            busy = true
                                            scope.launch {
                                                try {
                                                    val err = withContext(Dispatchers.IO) {
                                                        viewModel.api.syncConnector(pair.connection, pair.credential, "feishu")
                                                    }
                                                    if (!err.isNullOrBlank()) error = err else notice = context.getString(R.string.connectors_synced)
                                                    reload()
                                                } catch (e: Exception) {
                                                    error = e.message
                                                } finally {
                                                    busy = false
                                                }
                                            }
                                        },
                                        enabled = !busy,
                                    ) {
                                        Text(stringResource(R.string.connectors_sync_now))
                                    }
                                    TextButton(
                                        onClick = {
                                            val pair = saved ?: return@TextButton
                                            busy = true
                                            scope.launch {
                                                runCatching {
                                                    withContext(Dispatchers.IO) {
                                                        viewModel.api.disconnectConnector(pair.connection, pair.credential, "feishu")
                                                    }
                                                    reload()
                                                }.onFailure { error = it.message }
                                                busy = false
                                            }
                                        },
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
            onDismiss = { showKeyDialog = false },
            title = stringResource(R.string.connectors_set_api_key),
            confirmLabel = stringResource(R.string.manual_save),
            dismissLabel = stringResource(R.string.settings_cancel),
            onConfirm = {
                val pair = saved ?: return@GlassDialog
                val key = apiKeyInput.trim()
                if (key.isEmpty()) return@GlassDialog
                showKeyDialog = false
                busy = true
                scope.launch {
                    runCatching {
                        withContext(Dispatchers.IO) {
                            viewModel.api.updateEmailConnectorKey(pair.connection, pair.credential, key)
                        }
                        apiKeyInput = ""
                        reload()
                    }.onFailure { error = it.message }
                    busy = false
                }
            },
        ) {
            OutlinedTextField(
                value = apiKeyInput,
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
    var stats by remember { mutableStateOf<AppViewModel.LocalStorageStats?>(null) }

    fun refresh() {
        scope.launch {
            stats = withContext(Dispatchers.IO) { viewModel.computeLocalStorageStats() }
        }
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
            if (s == null) {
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
