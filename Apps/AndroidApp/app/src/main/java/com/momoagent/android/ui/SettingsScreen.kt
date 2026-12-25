package com.momoagent.android.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.momoagent.android.BuildConfig
import com.momoagent.android.R
import com.momoagent.android.remote.AudioUploadState
import com.momoagent.android.remote.ConnectionState
import com.momoagent.android.remote.DeviceTelemetryState
import java.util.Locale

private enum class SettingsSubPage { None, MacSpeech, Speakers, Connectors, Storage }

@Composable
fun SettingsScreen(
    viewModel: AppViewModel,
    onClose: () -> Unit,
    onRepair: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val saved = viewModel.storedPairing
    val conversation = viewModel.conversationStore
    val contextStore = viewModel.contextStore
    val captureState by viewModel.captureState.collectAsStateWithLifecycle()
    val uploadState = viewModel.audioUploadCoordinator?.state?.collectAsStateWithLifecycle()?.value
        ?: AudioUploadState()
    val telemetryState = viewModel.deviceTelemetry?.state?.collectAsStateWithLifecycle()?.value
        ?: DeviceTelemetryState()
    val chatState = if (conversation != null) {
        val value by conversation.state.collectAsStateWithLifecycle()
        value
    } else {
        null
    }
    val ctxState = if (contextStore != null) {
        val value by contextStore.state.collectAsStateWithLifecycle()
        value
    } else {
        null
    }
    var manual by rememberSaveable { mutableStateOf(false) }
    var confirmUnpair by rememberSaveable { mutableStateOf(false) }
    var confirmForceUnpair by rememberSaveable { mutableStateOf(false) }
    var showDayStartDialog by rememberSaveable { mutableStateOf(false) }
    var subPage by rememberSaveable { mutableStateOf(SettingsSubPage.None) }

    when (subPage) {
        SettingsSubPage.MacSpeech -> {
            MacSpeechSettingsScreen(viewModel = viewModel, onBack = { subPage = SettingsSubPage.None })
            return
        }
        SettingsSubPage.Speakers -> {
            SpeakerProfilesScreen(viewModel = viewModel, onBack = { subPage = SettingsSubPage.None })
            return
        }
        SettingsSubPage.Connectors -> {
            ConnectorsScreen(viewModel = viewModel, onBack = { subPage = SettingsSubPage.None })
            return
        }
        SettingsSubPage.Storage -> {
            StorageUsageScreen(viewModel = viewModel, onBack = { subPage = SettingsSubPage.None })
            return
        }
        SettingsSubPage.None -> Unit
    }
    androidx.activity.compose.BackHandler(onBack = onClose)

    val connectionLabel = when (chatState?.connection) {
        ConnectionState.Ready -> stringResource(R.string.settings_connected)
        ConnectionState.Connecting -> stringResource(R.string.settings_connecting)
        ConnectionState.Retrying -> stringResource(R.string.settings_retrying)
        ConnectionState.AuthenticationRequired -> stringResource(R.string.settings_auth_required)
        ConnectionState.Unavailable, null -> stringResource(R.string.settings_unavailable)
    }
    val route = when (saved?.connection?.network) {
        "lan" -> stringResource(R.string.settings_lan)
        "tailscale" -> stringResource(R.string.settings_tailscale)
        "relay" -> stringResource(R.string.settings_relay)
        else -> "HTTPS"
    }
    val version = BuildConfig.VERSION_NAME

    Surface(color = androidx.compose.ui.graphics.Color.Transparent, modifier = Modifier.fillMaxSize()) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .statusBarsPadding()
                .navigationBarsPadding()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 12.dp),
        ) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    stringResource(R.string.settings_title),
                    style = MoMoType.title,
                    color = palette.ink,
                    modifier = Modifier.weight(1f),
                )
                TextButton(onClick = onClose) {
                    Text(stringResource(R.string.settings_done), style = MoMoType.menu, color = palette.ink)
                }
            }
            SettingsSection(stringResource(R.string.settings_mac)) {
                SettingsSurface {
                    SettingsValue(
                        title = stringResource(R.string.settings_pairing_status),
                        value = if (saved != null) stringResource(R.string.settings_paired)
                        else stringResource(R.string.settings_unpaired),
                    )
                    Divider()
                    SettingsValue(
                        title = stringResource(R.string.settings_connection_status),
                        value = connectionLabel,
                    )
                    Divider()
                    if (saved != null) {
                        SettingsAction(stringResource(R.string.settings_reconnect)) { viewModel.reconnect() }
                        Divider()
                    }
                    SettingsAction(stringResource(R.string.settings_repair)) { onRepair() }
                    Divider()
                    SettingsAction(stringResource(R.string.connect_manual)) { manual = true }
                }
            }
            if (saved != null) {
                SettingsSection(stringResource(R.string.settings_network)) {
                    SettingsSurface {
                        SettingsValue(stringResource(R.string.settings_route), route)
                        val alternates = saved.connection.alternateRoutes.orEmpty()
                        if (alternates.isNotEmpty()) {
                            Divider()
                            SettingsValue(
                                stringResource(R.string.settings_alternate_routes),
                                alternates.joinToString(", ") { it.kind.name },
                            )
                        }
                        chatState?.runtimeEpoch?.takeIf { it.isNotBlank() }?.let { epoch ->
                            Divider()
                            SettingsValue(stringResource(R.string.settings_runtime_epoch), epoch.take(12))
                        }
                        chatState?.lastStall?.takeIf { it.durationMs > 0 }?.let { stall ->
                            Divider()
                            SettingsValue(
                                stringResource(R.string.settings_host_stall),
                                "${stall.durationMs} ms",
                            )
                        }
                        Divider()
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable(enabled = !viewModel.probingRoutes) { viewModel.probeBestRoute() }
                                .padding(horizontal = 16.dp, vertical = 14.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(stringResource(R.string.settings_probe_routes), style = MoMoType.menu, color = palette.ink)
                            Spacer(Modifier.weight(1f))
                            if (viewModel.probingRoutes) {
                                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = palette.muted)
                            } else {
                                Icon(Icons.Filled.ChevronRight, contentDescription = null, tint = palette.muted)
                            }
                        }
                        viewModel.routeProbeMessage?.let { msg ->
                            Text(
                                text = msg,
                                style = MoMoType.caption,
                                color = palette.muted,
                                modifier = Modifier.padding(start = 16.dp, end = 16.dp, bottom = 10.dp),
                            )
                        }
                        Divider()
                        Column(modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) {
                            Text(stringResource(R.string.settings_address), style = MoMoType.menu, color = palette.ink)
                            Spacer(Modifier.padding(top = 4.dp))
                            SelectionContainer {
                                Text(saved.connection.baseURL, style = MoMoType.metadata, color = palette.muted)
                            }
                        }
                    }
                }
                SettingsSection(stringResource(R.string.settings_capture)) {
                    SettingsSurface {
                        SettingsValue(
                            title = stringResource(R.string.settings_capture_state),
                            value = stringResource(
                                if (captureState.isRecording) R.string.capture_status_recording
                                else R.string.capture_status_idle,
                            ),
                        )
                        Divider()
                        SettingsValue(
                            title = stringResource(R.string.settings_capture_pending),
                            value = uploadState.pendingCount.toString(),
                        )
                        Divider()
                        SettingsValue(
                            title = stringResource(R.string.settings_capture_mac_queue),
                            value = uploadState.macQueuePending.toString(),
                        )
                        if (uploadState.pendingCount > 0 || uploadState.lastError != null) {
                            Divider()
                            SettingsAction(stringResource(R.string.settings_capture_retry_sync)) {
                                viewModel.retryAudioUploads()
                            }
                        }
                        Divider()
                        SettingsAction(stringResource(R.string.settings_mac_speech)) {
                            subPage = SettingsSubPage.MacSpeech
                        }
                        Divider()
                        SettingsAction(stringResource(R.string.settings_speakers)) {
                            subPage = SettingsSubPage.Speakers
                        }
                    }
                }
                SettingsSection(stringResource(R.string.settings_personal_data)) {
                    SettingsSurface {
                        SettingsAction(stringResource(R.string.settings_connectors)) {
                            subPage = SettingsSubPage.Connectors
                        }
                        Divider()
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 16.dp, vertical = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Column(Modifier.weight(1f)) {
                                Text(stringResource(R.string.settings_device_telemetry), style = MoMoType.menu, color = palette.ink)
                                if (telemetryState.lastError != null) {
                                    Text(stringResource(R.string.task_hint_failed), style = MoMoType.caption, color = palette.failure)
                                }
                            }
                            Switch(
                                checked = telemetryState.enabled,
                                onCheckedChange = { viewModel.deviceTelemetry?.setEnabled(it) },
                            )
                        }
                        if (telemetryState.enabled) {
                            Divider()
                            SettingsAction(
                                title = stringResource(R.string.settings_device_telemetry_sync),
                                value = if (telemetryState.syncing) stringResource(R.string.settings_connecting) else null,
                            ) {
                                viewModel.deviceTelemetry?.syncNow(force = true)
                            }
                        }
                    }
                }
                SettingsSection(stringResource(R.string.settings_general)) {
                    SettingsSurface {
                        if (conversation != null && chatState?.chatModeSupported == true) {
                            val isCreator = chatState.chatMode == "creator"
                            SettingsAction(
                                title = stringResource(R.string.settings_chat_mode),
                                value = stringResource(
                                    if (isCreator) R.string.settings_chat_mode_creator
                                    else R.string.settings_chat_mode_standard,
                                ),
                            ) {
                                conversation.setChatMode(if (isCreator) "standard" else "creator")
                            }
                            Divider()
                        }
                        val dayStartLabel = if (viewModel.dayStartHour == 0) {
                            stringResource(R.string.settings_day_start_all)
                        } else {
                            String.format(Locale.US, "%02d:00", viewModel.dayStartHour)
                        }
                        SettingsAction(
                            title = stringResource(R.string.settings_day_start_hour),
                            value = dayStartLabel,
                        ) {
                            showDayStartDialog = true
                        }
                    }
                }
                val illSettings = ctxState?.illustrationSettings
                if (contextStore != null && illSettings != null) {
                    SettingsSection(stringResource(R.string.settings_illustrations)) {
                        SettingsSurface {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 16.dp, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text(
                                    stringResource(R.string.settings_illustrations_enable),
                                    style = MoMoType.menu,
                                    color = palette.ink,
                                    modifier = Modifier.weight(1f),
                                )
                                Switch(
                                    checked = illSettings.enabled,
                                    onCheckedChange = { contextStore.updateIllustrationEnabled(it) },
                                )
                            }
                            Divider()
                            Column(modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text(stringResource(R.string.settings_illustrations_interval), style = MoMoType.caption, color = palette.muted)
                                FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    com.momoagent.android.remote.illustrationIntervals.forEach { hours ->
                                        FilterChip(
                                            selected = illSettings.intervalHours == hours,
                                            onClick = { contextStore.updateIllustrationInterval(hours) },
                                            label = { Text("${hours}h", style = MoMoType.caption) },
                                        )
                                    }
                                }
                            }
                            if (ctxState.illustrationFailure) {
                                Text(stringResource(R.string.task_hint_failed), color = palette.failure, modifier = Modifier.padding(16.dp))
                            }
                            if (illSettings.retryableCount > 0) {
                                Divider()
                                SettingsAction(stringResource(R.string.settings_illustrations_retry)) {
                                    contextStore.retryIllustrations()
                                }
                            }
                        }
                    }
                }
            }
            SettingsSection(stringResource(R.string.settings_about)) {
                SettingsSurface {
                    SettingsAction(stringResource(R.string.settings_storage)) {
                        subPage = SettingsSubPage.Storage
                    }
                    Divider()
                    SettingsValue(stringResource(R.string.settings_version), version)
                }
            }
            if (saved != null) SettingsSection(stringResource(R.string.settings_data)) {
                SettingsSurface {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable { confirmUnpair = true }
                            .padding(horizontal = 16.dp, vertical = 14.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = stringResource(R.string.settings_unpair),
                            style = MoMoType.menu,
                            color = palette.failure,
                        )
                    }
                    Text(
                        text = stringResource(R.string.settings_unpair_mac_note),
                        style = MoMoType.caption,
                        color = palette.muted,
                        modifier = Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp),
                    )
                    if (viewModel.unpairFailed) {
                        Text(
                            text = stringResource(R.string.settings_unpair_failed),
                            style = MoMoType.caption,
                            color = palette.failure,
                            modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
                        )
                        TextButton(
                            onClick = { confirmForceUnpair = true },
                            modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                        ) {
                            Text(
                                text = stringResource(R.string.settings_force_unpair),
                                style = MoMoType.menu,
                                color = palette.failure,
                            )
                        }
                    }
                }
            }
            Spacer(Modifier.padding(top = 20.dp))
        }
    }

    if (manual) {
        ManualConnectionDialog(viewModel = viewModel, onClose = { manual = false })
    }

    if (confirmUnpair) {
        GlassDialog(
            onDismiss = { confirmUnpair = false },
            title = stringResource(R.string.settings_unpair_title),
            confirmLabel = stringResource(R.string.settings_unpair),
            dismissLabel = stringResource(R.string.settings_cancel),
            onConfirm = {
                confirmUnpair = false
                viewModel.unpair()
            },
        ) {
            Text(stringResource(R.string.settings_unpair_body), color = palette.muted)
        }
    }

    if (confirmForceUnpair) {
        GlassDialog(
            onDismiss = { confirmForceUnpair = false },
            title = stringResource(R.string.settings_force_unpair),
            confirmLabel = stringResource(R.string.settings_force_unpair),
            dismissLabel = stringResource(R.string.settings_cancel),
            onConfirm = {
                confirmForceUnpair = false
                viewModel.forceUnpair()
            },
        ) {
            Text(stringResource(R.string.settings_force_unpair_body), color = palette.muted)
        }
    }

    if (showDayStartDialog) {
        GlassDialog(
            onDismiss = { showDayStartDialog = false },
            title = stringResource(R.string.settings_day_start_hour),
            confirmLabel = stringResource(R.string.chat_dismiss),
        ) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                listOf(0, 5, 6, 7, 8, 9, 10, 12).forEach { h ->
                    val label = if (h == 0) stringResource(R.string.settings_day_start_all) else String.format(Locale.US, "%02d:00", h)
                    FilterChip(
                        selected = viewModel.dayStartHour == h,
                        onClick = {
                            viewModel.updateDayStartHour(h)
                            showDayStartDialog = false
                        },
                        label = { Text(label, style = MoMoType.caption) },
                    )
                }
            }
        }
    }
}

@Composable
private fun SettingsSection(title: String, content: @Composable () -> Unit) {
    val palette = LocalMoMoPalette.current
    Column(modifier = Modifier.padding(top = 20.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(title, style = MoMoType.section, color = palette.muted, modifier = Modifier.padding(start = 4.dp))
        content()
    }
}

@Composable
private fun SettingsSurface(content: @Composable () -> Unit) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        color = LocalMoMoPalette.current.surface,
        shape = RoundedCornerShape(14.dp),
    ) {
        Column(modifier = Modifier.fillMaxWidth()) { content() }
    }
}

@Composable
private fun SettingsValue(title: String, value: String) {
    val palette = LocalMoMoPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(title, style = MoMoType.menu, color = palette.ink)
        Spacer(Modifier.weight(1f))
        Text(value, style = MoMoType.metadata, color = palette.muted)
    }
}

@Composable
private fun SettingsAction(title: String, value: String? = null, onClick: () -> Unit) {
    val palette = LocalMoMoPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(title, style = MoMoType.menu, color = palette.ink)
        Spacer(Modifier.weight(1f))
        if (value != null) {
            Text(value, style = MoMoType.metadata, color = palette.muted, modifier = Modifier.padding(end = 6.dp))
        }
        Icon(Icons.Filled.ChevronRight, contentDescription = null, tint = palette.muted)
    }
}

@Composable
private fun Divider() {
    HorizontalDivider(Modifier.padding(start = 16.dp), color = LocalMoMoPalette.current.line, thickness = 0.75.dp)
}
