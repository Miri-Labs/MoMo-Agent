package com.momoagent.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Article
import androidx.compose.material.icons.filled.ChatBubbleOutline
import androidx.compose.material.icons.filled.Psychology
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.outlined.WbSunny
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.hideFromAccessibility
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.momoagent.android.R
import com.momoagent.android.capture.CaptureLiveState
import com.momoagent.android.remote.AudioUploadState
import com.momoagent.android.remote.ConnectionState
import com.momoagent.android.remote.TodayStore
import com.momoagent.android.remote.toAttachment

@Composable
fun MainScreen(
    viewModel: AppViewModel,
    pendingLink: String? = null,
    onLinkConsumed: (String) -> Unit = {},
) {
    var tab by rememberSaveable { mutableIntStateOf(0) }
    var settings by rememberSaveable { mutableStateOf(false) }
    var discussFailure by rememberSaveable { mutableStateOf<String?>(null) }
    var notebookTarget by rememberSaveable { mutableStateOf<String?>(null) }

    val focusManager = LocalFocusManager.current
    val requiresMac = stringResource(R.string.link_requires_mac)
    var linkUnavailable by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(tab) {
        if (tab != 0) focusManager.clearFocus(force = true)
    }
    LaunchedEffect(pendingLink) {
        if (pendingLink != null) {
            settings = false
            tab = 0
            linkUnavailable = viewModel.conversationStore == null
            if (linkUnavailable) onLinkConsumed(pendingLink)
        }
    }
    if (linkUnavailable) {
        GlassDialog(
            onDismiss = { linkUnavailable = false },
            title = stringResource(R.string.link_unavailable_title),
        ) { Text(requiresMac) }
    }

    if (settings) {
        androidx.activity.compose.BackHandler { settings = false }
        SettingsScreen(
            viewModel = viewModel,
            onClose = { settings = false },
            onRepair = {
                settings = false
                viewModel.advance(SetupStep.Connect)
            },
        )
        return
    }

    val palette = LocalMoMoPalette.current
    val appContext = LocalContext.current
    val conversation = viewModel.conversationStore
    val today = viewModel.todayStore
    val context = viewModel.contextStore
    val audioPlayback = viewModel.audioPlayback
    val captureState by viewModel.captureState.collectAsStateWithLifecycle()
    val uploadState = viewModel.audioUploadCoordinator?.state?.collectAsStateWithLifecycle()?.value
        ?: AudioUploadState()
    val discussUnavailable = stringResource(R.string.transcripts_discuss_unavailable)
    val discussLimit = stringResource(R.string.transcripts_reference_limit)
    val density = LocalDensity.current
    val imeVisible = WindowInsets.ime.getBottom(density) > 0
    val tabs = listOf(
        Icons.Filled.ChatBubbleOutline to stringResource(R.string.chat_tab),
        Icons.Outlined.WbSunny to stringResource(R.string.today_tab),
        Icons.AutoMirrored.Filled.Article to stringResource(R.string.transcripts_tab),
        Icons.Filled.Psychology to stringResource(R.string.memory_tab),
    )

    androidx.activity.compose.BackHandler(enabled = tab != 0) {
        tab = 0
    }

    Scaffold(
        containerColor = Color.Transparent,
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        bottomBar = {
            if (!imeVisible) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .navigationBarsPadding()
                        .padding(horizontal = 12.dp, vertical = 6.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    GlassTabBar(
                        items = tabs,
                        selected = tab,
                        onSelect = { tab = it },
                        modifier = Modifier.fillMaxWidth().widthIn(max = 400.dp),
                    )
                }
            }
        },
    ) { padding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding),
        ) {
            // Keep ChatScreen (and its WebView) mounted across tab switches to avoid cold-reloading WebView.
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .zIndex(if (tab == 0) 1f else 0f)
                    .then(
                        if (tab == 0) Modifier else Modifier
                            .focusProperties { canFocus = false }
                            .clearAndSetSemantics { hideFromAccessibility() }
                            // An unplaced subtree remains composed but cannot receive pointer hits.
                            .layout { measurable, constraints ->
                                val child = measurable.measure(constraints)
                                layout(child.width, child.height) { }
                            },
                    ),
            ) {
                if (conversation != null) {
                    ChatScreen(
                        store = conversation,
                        contextStore = context,
                        isTabActive = tab == 0,
                        pendingLink = pendingLink,
                        onLinkConsumed = onLinkConsumed,
                        captureState = captureState,
                        uploadState = uploadState,
                        onStartCapture = viewModel::startCapture,
                        onStopCapture = viewModel::stopCapture,
                        onRetryUploads = viewModel::retryAudioUploads,
                        onSettings = { settings = true },
                        onOpenTranscripts = { tab = 2 },
                        onOpenMemory = { path ->
                            notebookTarget = path
                            tab = 3
                        },
                    )
                } else {
                    EmptyChat(
                        captureState = captureState,
                        uploadState = uploadState,
                        onStartCapture = viewModel::startCapture,
                        onStopCapture = viewModel::stopCapture,
                        onRetryUploads = viewModel::retryAudioUploads,
                        onStartPairing = { viewModel.advance(SetupStep.Connect) },
                        onSettings = { settings = true },
                        onOpenTranscripts = { tab = 2 },
                    )
                }
            }
            if (tab != 0) {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .zIndex(2f)
                        .background(palette.canvas),
                ) {
                    when (tab) {
                        1 -> TodayScreen(
                            todayStore = today,
                            onConnect = { viewModel.advance(SetupStep.Connect) },
                            onSettings = { settings = true },
                            onDispatchTodo = { item ->
                                conversation?.prefillDraft(
                                    TodayStore.buildDelegatePrompt(
                                        item = item,
                                        prefix = appContext.getString(R.string.today_delegate_prompt_prefix),
                                    ),
                                )
                                tab = 0
                            },
                            onOpenMemory = { path ->
                                notebookTarget = path
                                tab = 3
                            },
                            onOpenTranscripts = { tab = 2 },
                        )
                        2 -> TranscriptsScreen(
                            contextStore = context,
                            audioPlayback = audioPlayback,
                            dayStartHour = viewModel.dayStartHour,
                            captureState = captureState,
                            uploadState = uploadState,
                            onStartCapture = viewModel::startCapture,
                            onStopCapture = viewModel::stopCapture,
                            onRetryUploads = viewModel::retryAudioUploads,
                            onConnect = { viewModel.advance(SetupStep.Connect) },
                            onSettings = { settings = true },
                            onDiscuss = { selection ->
                                val store = conversation
                                if (store == null) {
                                    discussFailure = discussUnavailable
                                } else if (!store.setRecordingAttachment(selection.toAttachment())) {
                                    discussFailure = discussLimit
                                } else {
                                    tab = 0
                                }
                            },
                        )
                        else -> MemoryScreen(
                            contextStore = context,
                            audioPlayback = audioPlayback,
                            targetPath = notebookTarget,
                            onTargetConsumed = { notebookTarget = null },
                            onOpenTranscripts = { tab = 2 },
                            onInstructMemory = { memory ->
                                val target = memory.path?.takeIf { it.isNotBlank() } ?: memory.id
                                conversation?.prefillDraft(
                                    appContext.getString(R.string.memory_ask_momo_prompt, target),
                                )
                                tab = 0
                            },
                            onConnect = { viewModel.advance(SetupStep.Connect) },
                            onSettings = { settings = true },
                        )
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
}

@Composable
private fun EmptyChat(
    captureState: CaptureLiveState,
    uploadState: AudioUploadState,
    onStartCapture: () -> Unit,
    onStopCapture: () -> Unit,
    onRetryUploads: () -> Unit,
    onStartPairing: () -> Unit,
    onSettings: () -> Unit,
    onOpenTranscripts: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    var showingStatus by rememberSaveable { mutableStateOf(false) }
    Column(
        modifier = Modifier
            .fillMaxSize()
            .statusBarsPadding()
            .padding(horizontal = 24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(modifier = Modifier.fillMaxWidth()) {
            GlassIconButton(
                icon = Icons.Filled.Settings,
                label = stringResource(R.string.chat_settings),
                onClick = onSettings,
                modifier = Modifier.align(Alignment.CenterStart),
            )
        }
        Box(
            modifier = Modifier.fillMaxWidth().weight(1f),
            contentAlignment = Alignment.Center,
        ) {
            Column(
                modifier = Modifier.padding(top = 8.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Box {
                    AvatarView(
                        size = 120.dp,
                        expression = "present",
                        active = !showingStatus,
                    )
                    CaptureStatusBadge(
                        captureState = captureState,
                        uploadState = uploadState,
                        onClick = { showingStatus = true },
                        modifier = Modifier
                            .align(Alignment.BottomEnd)
                            .offset(x = 8.dp, y = 8.dp),
                    )
                }
                Spacer(Modifier.height(6.dp))
                BrandWordmark("MoMoWordmark", height = 26.dp)
                Spacer(Modifier.height(16.dp))
                Text(stringResource(R.string.brand_tagline), style = MoMoType.subheading, color = palette.muted)
            }
        }
        ClientPrimaryButton(stringResource(R.string.chat_start_pairing), onStartPairing)
        Spacer(Modifier.height(20.dp))
    }
    if (showingStatus) {
        CaptureStatusDialog(
            status = ConnectionState.Unavailable,
            captureState = captureState,
            uploadState = uploadState,
            onStartCapture = onStartCapture,
            onStopCapture = onStopCapture,
            onRetryUploads = onRetryUploads,
            onOpenTranscripts = {
                showingStatus = false
                onOpenTranscripts()
            },
            onSettings = {
                showingStatus = false
                onSettings()
            },
            onClose = { showingStatus = false },
        )
    }
}
